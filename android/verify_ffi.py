import hashlib
import re
import subprocess
import sys
from pathlib import Path

MACHINES = {
    "arm64-v8a": "AArch64",
    "x86_64": "Advanced Micro Devices X86-64",
}
FUNCTIONS = {
    "coreVersion": "uniffi_rc_ffi_fn_func_core_version",
    "newEngineWithDeviceType": "uniffi_rc_ffi_fn_func_new_engine_with_device_type",
}


def check_bindings(arm, x86):
    source = arm.read_bytes()
    if source != x86.read_bytes():
        raise ValueError("Kotlin bindings differ between Android targets")
    kotlin = source.decode("utf-8")
    loader = re.search(r"private fun findLibraryName\(.*?^\}", kotlin, re.M | re.S)
    if not loader or 'return "rc_ffi"' not in loader[0]:
        raise ValueError("Kotlin library name does not match librc_ffi.so")
    registration = 'Native.register(UniffiLib::class.java, findLibraryName(componentName = "rc_ffi"))'
    if "package uniffi.rc_ffi\n" not in kotlin or registration not in kotlin:
        raise ValueError("Unexpected Kotlin library registration")
    symbols = set(re.findall(r"\bexternal fun (\w+)\(", kotlin))
    for function, symbol in FUNCTIONS.items():
        _, signature, body = kotlin.partition(f"fun `{function}`(")
        if not signature or f"UniffiLib.{symbol}(" not in body.partition("fun ")[0]:
            raise ValueError(f"Missing Kotlin API {function}")
        if symbol not in symbols:
            raise ValueError(f"Missing native declaration for {function}")
    if "ffi_rc_ffi_uniffi_contract_version" not in symbols:
        raise ValueError("Missing UniFFI contract")
    return symbols


def check_elf(abi, report, symbols):
    headers = dict(re.findall(r"^ *(\w+): +(.+)$", report, re.M))
    if headers.get("Machine") != MACHINES[abi] or headers.get("Class") != "ELF64":
        raise ValueError(f"Wrong architecture for {abi}")
    if not headers.get("Data", "").endswith("little endian"):
        raise ValueError(f"Wrong byte order for {abi}")
    if not headers.get("Type", "").startswith("DYN "):
        raise ValueError(f"Expected a shared library for {abi}")

    alignments = []
    exports = set()
    for line in report.splitlines():
        fields = line.split()
        if not fields:
            continue
        if fields[0] == "LOAD":
            if len(fields) < 8:
                raise ValueError("Incomplete load segment")
            offset = int(fields[1], 16)
            address = int(fields[2], 16)
            alignment = int(fields[-1], 0)
            if alignment < 16384 or alignment & (alignment - 1) or (address - offset) % alignment:
                raise ValueError(f"{abi} load segment incompatible with 16 KB pages")
            alignments.append(alignment)
        if len(fields) == 8 and fields[3:6] == ["FUNC", "GLOBAL", "DEFAULT"] and fields[6].isdigit():
            exports.add(fields[7])
    if not alignments:
        raise ValueError(f"Missing load segments for {abi}")
    missing = symbols - exports
    if missing:
        raise ValueError(f"{abi} missing dynamic exports: {sorted(missing)}")
    return alignments


def check_library(abi, report, symbols):
    if ".note.android.ident" not in report:
        raise ValueError(f"Expected an Android shared library for {abi}")
    if re.findall(r"\(SONAME\)\s+Library soname: \[([^\]]+)\]", report) != ["librc_ffi.so"]:
        raise ValueError(f"Incorrect shared library name for {abi}")
    return check_elf(abi, report, symbols)


def read_report(readelf, library):
    return subprocess.check_output(
        [
            readelf, "--wide", "--file-header", "--program-headers", "--section-mapping",
            "--dynamic", "--dyn-syms", library,
        ],
        text=True,
        timeout=30,
    )


def verify(directory, readelf):
    binding = Path("uniffi/rc_ffi/rc_ffi.kt")
    arm = directory / "arm64-v8a" / binding
    x86 = directory / "x86_64" / binding
    symbols = check_bindings(arm, x86)
    for abi in MACHINES:
        library = directory / "jniLibs" / abi / "librc_ffi.so"
        report = read_report(readelf, library)
        alignments = check_library(abi, report, symbols)
        digest = hashlib.sha256(library.read_bytes()).hexdigest()
        print(f"{abi} {MACHINES[abi]} librc_ffi.so LOAD {alignments}, {len(symbols)} UniFFI exports, SHA-256 {digest}")
    print(f"Identical Kotlin bindings for rc_ffi, SHA-256 {hashlib.sha256(arm.read_bytes()).hexdigest()}")
    for name, symbol in FUNCTIONS.items():
        print(f"Verified {name} -> {symbol} on both ABIs")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), sys.argv[2])
