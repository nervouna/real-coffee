import hashlib
import os
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from verify_ffi import MACHINES, check_elf, read_report


PACKAGE = "io.damao.realcoffee"
OUTPUTS = Path("android/app/build/outputs/apk")
APP = OUTPUTS / "debug/app-debug.apk"
TEST = OUTPUTS / "androidTest/debug/app-debug-androidTest.apk"
JNA_5_18_1_SHA256 = {
    "arm64-v8a": "abc26e994517bcaa3309acdb0a27373864086c7569c89d3087b8626fada9ef06",
    "x86_64": "3809247e9b804a05ed8377b87d545cf5b5e97f960f75e725bc8497b40260e417",
}
JNA_EXPORTS = {
    "JNI_OnLoad",
    "Java_com_sun_jna_Native_initIDs",
    "Java_com_sun_jna_Native_registerMethod",
}


def check_manifest(badging, application):
    package = PACKAGE if application else PACKAGE + ".test"
    if re.findall(r"^package: name='([^']+)'", badging, re.M) != [package]:
        raise ValueError("Incorrect Android package")
    permissions = re.findall(r"^uses-permission[^:]*: name='([^']+)'", badging, re.M)
    allowed = {package + ".DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION"}
    if not application:
        allowed.add("android.permission.REORDER_TASKS")
    if set(permissions) - allowed:
        raise ValueError("Unexpected Android permission")


def elf_report(data):
    ndk = Path(os.environ["ANDROID_HOME"]) / "ndk/27.2.12479018"
    readelf = ndk / "toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf"
    with tempfile.NamedTemporaryFile() as library:
        library.write(data)
        library.flush()
        return read_report(readelf, library.name)


def check_contents(archive, bindings, application):
    required = {"librc_ffi.so", "libjnidispatch.so"}
    pending = {(abi, name) for abi in MACHINES for name in required}
    if len(set(archive.namelist())) != len(archive.namelist()):
        raise ValueError("Duplicate APK entries")
    for entry in archive.infolist():
        if not entry.filename.endswith(".so"):
            continue
        parts = entry.filename.split("/")
        if len(parts) != 3 or parts[0] != "lib" or parts[1] not in MACHINES:
            raise ValueError("Unexpected native library path or ABI")
        _, abi, name = parts
        if entry.compress_type != zipfile.ZIP_STORED:
            raise ValueError("Compressed native library")
        if not application and name in required:
            raise ValueError("Test APK must not supply the application's native libraries")
        data = archive.read(entry)
        if name == "librc_ffi.so" and data != (bindings / "jniLibs" / abi / name).read_bytes():
            raise ValueError(f"Packaged {abi} library differs from the verified build")
        symbols = JNA_EXPORTS if name == "libjnidispatch.so" else set()
        alignments = check_elf(abi, elf_report(data), symbols)
        if name == "libjnidispatch.so":
            digest = hashlib.sha256(data).hexdigest()
            if digest != JNA_5_18_1_SHA256[abi]:
                raise ValueError(f"JNA digest mismatch for {abi}")
            print(f"{abi} JNA 5.18.1 SHA-256 {digest}")
        pending.discard((abi, name))
        print(f"{abi} {name} LOAD {alignments}")
    if application and pending:
        raise ValueError(f"Missing APK libraries: {sorted(pending)}")


def verify(bindings):
    tools = Path(os.environ["ANDROID_HOME"]) / "build-tools/36.0.0"
    for apk in (APP, TEST):
        subprocess.run([tools / "zipalign", "-c", "-P", "16", "4", apk], check=True, timeout=30)
        badging = subprocess.check_output([tools / "aapt2", "dump", "badging", apk], text=True, timeout=30)
        check_manifest(badging, application=apk == APP)
        with zipfile.ZipFile(apk) as archive:
            check_contents(archive, bindings, application=apk == APP)
        print(f"{apk.name} package, contents and 16 KB alignment verified")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
