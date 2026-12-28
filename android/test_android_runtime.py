import hashlib
import io
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import Mock, patch

import emulator
from test_verify_ffi import ELF
from verify_apk import check_contents, check_manifest
from verify_ffi import MACHINES


class ApkTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.bindings = Path(directory.name)
        self.entries = {}
        for abi, machine in MACHINES.items():
            library = f"lib/{abi}/librc_ffi.so"
            source = self.bindings / "jniLibs" / abi / "librc_ffi.so"
            source.parent.mkdir(parents=True)
            self.entries[library] = ELF.replace("AArch64", machine)
            source.write_text(self.entries[library])
            jna = self.entries[library].replace("uniffi_rc_ffi_fn_func_core_version", "JNI_OnLoad")
            jna = jna.replace("uniffi_rc_ffi_fn_func_new_engine_with_device_type", "Java_com_sun_jna_Native_initIDs")
            jna = jna.replace("ffi_rc_ffi_uniffi_contract_version", "Java_com_sun_jna_Native_registerMethod")
            self.entries[f"lib/{abi}/libjnidispatch.so"] = jna

    def check(self, entries, compression=zipfile.ZIP_STORED, *, jna_source=None):
        source = self.entries if jna_source is None else jna_source
        expected = {}
        for abi in MACHINES:
            library = source[f"lib/{abi}/libjnidispatch.so"]
            expected[abi] = hashlib.sha256(library.encode()).hexdigest()
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w", compression=compression) as archive:
            for path, report in entries.items():
                archive.writestr(path, report)
        with (
            zipfile.ZipFile(data) as archive,
            patch("verify_apk.elf_report", side_effect=lambda data: data.decode()),
            patch("verify_apk.JNA_5_18_1_SHA256", expected),
        ):
            check_contents(archive, self.bindings, application=True)

    def test_verified_core_and_jna_are_required_for_both_abis(self):
        self.check(self.entries)
        for path in self.entries:
            missing = self.entries.copy()
            del missing[path]
            with self.subTest(missing=path), self.assertRaises(ValueError):
                self.check(missing)

    def test_replaced_core_compressed_jni_and_unexpected_abis_are_rejected(self):
        substituted = self.entries.copy()
        substituted["lib/arm64-v8a/librc_ffi.so"] += "changed"
        with self.assertRaises(ValueError):
            self.check(substituted)
        with self.assertRaises(ValueError):
            self.check(self.entries, zipfile.ZIP_DEFLATED)
        with self.assertRaises(ValueError):
            self.check({**self.entries, "lib/x86/librc_ffi.so": ELF})

    def test_every_jna_library_needs_the_right_architecture_exports_and_page_size(self):
        for abi, machine in MACHINES.items():
            path = f"lib/{abi}/libjnidispatch.so"
            for value in (machine, "0x4000", "JNI_OnLoad", "Java_com_sun_jna_Native_registerMethod"):
                altered = self.entries.copy()
                altered[path] = altered[path].replace(value, "0x1000")
                with self.subTest(abi=abi, field=value), self.assertRaises(ValueError):
                    self.check(altered, jna_source=altered)

    def test_different_jna_build_with_the_same_exports_is_rejected(self):
        for abi in MACHINES:
            altered = self.entries.copy()
            altered[f"lib/{abi}/libjnidispatch.so"] += "different build"
            with self.subTest(abi=abi), self.assertRaisesRegex(ValueError, "JNA digest mismatch"):
                self.check(altered)

    def test_application_identity_and_permissions(self):
        manifest = "package: name='io.damao.realcoffee' versionCode='1'\n"
        check_manifest(manifest, application=True)
        with self.assertRaises(ValueError):
            check_manifest(manifest.replace("realcoffee", "wrong"), application=True)
        runner = manifest.replace("realcoffee", "realcoffee.test")
        check_manifest(runner + "uses-permission: name='android.permission.REORDER_TASKS'", application=False)
        with self.assertRaises(ValueError):
            check_manifest(runner + "uses-permission: name='android.permission.INTERNET'", application=False)
        for name in ("INTERNET", "POST_NOTIFICATIONS", "USE_BIOMETRIC", "REORDER_TASKS"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                check_manifest(manifest + f"uses-permission: name='android.permission.{name}'", application=True)


CASE = "searchesLoginSummaries"
STATUS = f"""INSTRUMENTATION_STATUS: class=io.damao.realcoffee.AndroidSmokeTest
INSTRUMENTATION_STATUS: current=1
INSTRUMENTATION_STATUS: numtests=1
INSTRUMENTATION_STATUS: test={CASE}
"""
PASSED = f"""{STATUS}INSTRUMENTATION_STATUS_CODE: 1
INSTRUMENTATION_STATUS: completed_pid=619
INSTRUMENTATION_STATUS_CODE: 42
{STATUS}INSTRUMENTATION_STATUS_CODE: 0
INSTRUMENTATION_RESULT: stream=
OK (1 test)

INSTRUMENTATION_CODE: -1
"""
EMPTY = "List of devices attached"
READY = EMPTY + "\nemulator-5554\tdevice"


class EmulatorTests(unittest.TestCase):
    def test_only_complete_named_passes_in_distinct_processes_count(self):
        self.assertEqual(emulator.verify_case(CASE, PASSED, set()), 619)
        with self.assertRaises(ValueError):
            emulator.verify_case(CASE, PASSED, {619})
        for source, bad in (
            (CASE, "otherTest"),
            ("AndroidSmokeTest", "OtherTest"),
            ("completed_pid=619", "other=619"),
            ("numtests=1", "numtests=0"),
            ("OK (1 test)", "FAILURES!!!"),
            ("STATUS_CODE: 1", "STATUS_CODE: 2"),
            ("STATUS_CODE: 0", "STATUS_CODE: -2"),
            ("STATUS_CODE: 0", "STATUS_CODE: -3"),
            ("STATUS_CODE: 0", "STATUS_CODE: -4"),
            ("INSTRUMENTATION_CODE: -1", "INSTRUMENTATION_CODE: 0"),
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                emulator.verify_case(CASE, PASSED.replace(source, bad), set())
        for report in ("", PASSED + PASSED, "INSTRUMENTATION_FAILED: crash\n" + PASSED):
            with self.assertRaises(ValueError):
                emulator.verify_case(CASE, report, set())

    def test_missing_offline_unexpected_or_shared_emulator_cannot_pass(self):
        self.assertTrue(emulator.ready(READY))
        self.assertFalse(emulator.ready(EMPTY))
        self.assertFalse(emulator.ready(READY.replace("\tdevice", "\toffline")))
        for listing in ("", READY + "\nother\tdevice", READY.replace("emulator-5554", "other")):
            with self.subTest(listing=listing), self.assertRaises(RuntimeError):
                emulator.ready(listing)

    def test_only_the_booting_emulator_can_connect_and_authorize(self):
        process = Mock()
        process.poll.return_value = None
        connecting = EMPTY + "\nemulator-5554\tconnecting"
        authorizing = EMPTY + "\nemulator-5554\tauthorizing"
        replies = [connecting, authorizing, READY, "1", "owned\nOK", "x86_64", "35"]
        with patch("emulator.adb", side_effect=replies), patch("emulator.time.sleep") as pause:
            emulator.wait_for_boot(process, "owned")
        self.assertEqual(pause.call_count, 2)
        for listing in (connecting, authorizing):
            with self.subTest(listing=listing), self.assertRaises(RuntimeError):
                emulator.ready(listing)

    def test_stalled_authorization_cannot_extend_the_boot_deadline(self):
        process = Mock()
        process.poll.return_value = None
        with (
            patch("emulator.adb", return_value=EMPTY + "\nemulator-5554\tauthorizing") as adb,
            patch("emulator.time.monotonic", side_effect=[0, 299, 301]),
            patch("emulator.time.sleep"),
            self.assertRaises(TimeoutError),
        ):
            emulator.wait_for_boot(process, "owned")
        adb.assert_called_once_with("devices")

    def test_boot_rejects_unauthorized_unknown_foreign_and_shared_targets(self):
        for devices in (
            "emulator-5554\tunauthorized",
            "emulator-5554\tunknown",
            "other\tconnecting",
            "other\tauthorizing",
            "emulator-5554\tconnecting\nother\tdevice",
            "other\tdevice\nemulator-5554\tauthorizing",
        ):
            with self.subTest(devices=devices), self.assertRaises(RuntimeError):
                emulator.ready(EMPTY + "\n" + devices, booting=True)

    def test_failed_start_and_boot_timeout_never_install(self):
        process = Mock()
        process.poll.return_value = 1
        with patch("emulator.adb") as adb, self.assertRaises(RuntimeError):
            emulator.wait_for_boot(process, "owned")
        adb.assert_not_called()
        process.poll.return_value = None
        with patch("emulator.adb", return_value=EMPTY), patch("emulator.time.monotonic", side_effect=[0, 999]):
            with self.assertRaises(TimeoutError):
                emulator.wait_for_boot(process, "owned")

    def test_wrong_avd_name_fails_before_installation(self):
        process = Mock()
        process.poll.return_value = None
        with patch("emulator.adb", side_effect=[READY, "1", "foreign\nOK"]) as adb:
            with self.assertRaises(RuntimeError):
                emulator.wait_for_boot(process, "owned")
        self.assertEqual(adb.call_args_list[-1].args, ("-s", "emulator-5554", "emu", "avd", "name"))

    def test_host_adb_is_never_selected(self):
        with patch("emulator.os.getpid", return_value=1234), patch("emulator.adb") as adb:
            with self.assertRaises(RuntimeError):
                emulator.run("owned")
        adb.assert_not_called()

    def test_every_device_operation_targets_only_the_owned_serial(self):
        process = Mock()
        process.poll.return_value = None
        completed = []
        stops = []

        def respond(*args, timeout=15):
            if args == ("devices",):
                return READY
            self.assertEqual(args[:2], ("-s", "emulator-5554"))
            if args[2] == "install":
                return "Success"
            if args[2:5] == ("shell", "am", "force-stop"):
                stops.append(args[5])
            if args[2:5] == ("shell", "am", "instrument"):
                self.assertEqual(len(stops), len(completed) + 1)
                case = args[-2].split("#")[-1]
                completed.append(case)
                return PASSED.replace(CASE, case).replace("619", str(100 + len(completed)))
            return ""

        with patch("emulator.adb", side_effect=respond):
            emulator.exercise(process)
        self.assertEqual(completed, ["loadsAndroidCore", CASE, "freshProcessStartsSignedOut"])
        self.assertEqual(stops, ["io.damao.realcoffee"] * 3)

    def test_teardown_preserves_the_original_failure(self):
        with patch("emulator.subprocess.Popen") as start:
            process = start.return_value
            with self.assertRaisesRegex(RuntimeError, "instrumentation failed"):
                with emulator.running(["emulator"]):
                    raise RuntimeError("instrumentation failed")
            process.terminate.assert_called_once()
            process.wait.assert_called_once()
