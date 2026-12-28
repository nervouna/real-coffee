import tempfile
import unittest
from pathlib import Path

from verify_ffi import check_bindings, check_library


ELF = """
  Class: ELF64
  Data: 2's complement, little endian
  Type: DYN (Shared object file)
  Machine: AArch64
  LOAD 0x000000 0x000000 0x000000 0x5000 0x5000 R E 0x4000
  LOAD 0x006020 0x00a020 0x00a020 0x0100 0x0120 RW 0x4000
  01 .note.android.ident .text
  0x0000000e (SONAME) Library soname: [librc_ffi.so]
  1: 00012220 32 FUNC GLOBAL DEFAULT 4 uniffi_rc_ffi_fn_func_core_version
  2: 00014440 64 FUNC GLOBAL DEFAULT 4 uniffi_rc_ffi_fn_func_new_engine_with_device_type
  3: 00018880 16 FUNC GLOBAL DEFAULT 4 ffi_rc_ffi_uniffi_contract_version
"""

KOTLIN = """
package uniffi.rc_ffi
private fun findLibraryName(componentName: String): String {
    return "rc_ffi"
}
Native.register(UniffiLib::class.java, findLibraryName(componentName = "rc_ffi"))
external fun uniffi_rc_ffi_fn_func_core_version()
external fun uniffi_rc_ffi_fn_func_new_engine_with_device_type()
external fun ffi_rc_ffi_uniffi_contract_version()
fun `coreVersion`() = UniffiLib.uniffi_rc_ffi_fn_func_core_version()
fun `newEngineWithDeviceType`() = UniffiLib.uniffi_rc_ffi_fn_func_new_engine_with_device_type()
"""


class AndroidBindingsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.arm = Path(temporary.name) / "arm.kt"
        self.x86 = Path(temporary.name) / "x86.kt"
        self.arm.write_text(KOTLIN)
        self.x86.write_text(KOTLIN)
        self.symbols = check_bindings(self.arm, self.x86)

    def test_both_64_bit_abis_and_all_generated_exports(self):
        self.assertEqual(len(self.symbols), 3)
        check_library("arm64-v8a", ELF, self.symbols)
        x86 = ELF.replace("AArch64", "Advanced Micro Devices X86-64")
        check_library("x86_64", x86, self.symbols)

    def test_wrong_machine_or_non_android_binary_is_rejected(self):
        with self.assertRaises(ValueError):
            check_library("x86_64", ELF, self.symbols)
        for field in ("ELF64", "little endian", "DYN", ".note.android.ident", "librc_ffi.so"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                check_library("arm64-v8a", ELF.replace(field, "unknown"), self.symbols)

    def test_load_segments_must_all_support_16k_pages(self):
        for report in (
            ELF.replace("LOAD", "NOTE"),
            ELF.replace("RW 0x4000", "RW 0x1000"),
            ELF.replace("RW 0x4000", "RW 0x6000"),
            ELF.replace("0x00a020", "0x00b020"),
        ):
            with self.subTest(report=report), self.assertRaises(ValueError):
                check_library("arm64-v8a", report, self.symbols)

    def test_undefined_or_missing_external_function_is_rejected(self):
        for report in (
            ELF.replace("DEFAULT 4", "DEFAULT UND"),
            ELF.replace("GLOBAL DEFAULT", "GLOBAL HIDDEN"),
            ELF.replace("FUNC GLOBAL", "OBJECT GLOBAL"),
            ELF.replace("core_version", "other_version"),
            ELF.replace("new_engine_with_device_type", "new_engine"),
            ELF.replace("uniffi_contract_version", "other_contract"),
        ):
            with self.subTest(report=report), self.assertRaises(ValueError):
                check_library("arm64-v8a", report, self.symbols)

    def test_binding_must_be_present_and_identical_for_each_abi(self):
        self.x86.unlink()
        with self.assertRaises(FileNotFoundError):
            check_bindings(self.arm, self.x86)
        self.x86.write_text(KOTLIN + "different")
        with self.assertRaises(ValueError):
            check_bindings(self.arm, self.x86)

    def test_matching_bindings_must_load_and_expose_the_expected_api(self):
        swapped = KOTLIN.replace("coreVersion", "swap").replace("newEngineWithDeviceType", "coreVersion")
        for text in (
            KOTLIN.replace('return "rc_ffi"', 'return "other"'),
            KOTLIN.replace("Native.register", "other"),
            KOTLIN.replace("coreVersion", "oldVersion"),
            KOTLIN.replace("newEngineWithDeviceType", "newEngine"),
            KOTLIN.replace("external fun", "fun"),
            KOTLIN.replace("UniffiLib.uniffi_rc_ffi_fn_func_core_version", "other"),
            swapped.replace("swap", "newEngineWithDeviceType"),
        ):
            self.arm.write_text(text)
            self.x86.write_text(text)
            with self.subTest(text=text), self.assertRaises(ValueError):
                check_bindings(self.arm, self.x86)
