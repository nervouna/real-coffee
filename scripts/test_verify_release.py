import hashlib
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
SCRIPT = SCRIPTS_DIR / "verify-release.sh"
TEAM_ID = re.search(
    r'^team_id="\$\{DEVELOPMENT_TEAM:-([A-Z0-9]{10})\}"$',
    (SCRIPTS_DIR / "package-macos.sh").read_text(encoding="utf-8"),
    re.MULTILINE,
).group(1)
DEVELOPER_ID = (
    "anchor apple generic"
    " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
    " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    f' and certificate leaf[subject.OU] = "{TEAM_ID}"'
)
APP_REQUIREMENT = f'identifier "io.damao.realcoffee" and {DEVELOPER_ID}'

DMG = "RealCoffee-0.1.0-macos-arm64.dmg"
ZIP = "real-coffee-extension-0.1.0.zip"

FAKE_GH = """#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_LOG"
if [[ "$1 $2" == "release view" ]]; then
  cat "$FAKE_ASSETS"
  exit 0
fi
if [[ "$1 $2" == "release download" ]]; then
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--dir" ]]; then dest="$2"; fi
    shift
  done
  cp "$FAKE_RELEASE"/* "$dest"/
  exit 0
fi
exit 1
"""

FAKE_XCRUN = """#!/usr/bin/env bash
echo "xcrun $*" >> "$FAKE_LOG"
[[ -z "${FAKE_STAPLER_FAIL:-}" ]]
"""

FAKE_SPCTL = """#!/usr/bin/env bash
echo "spctl $*" >> "$FAKE_LOG"
[[ -z "${FAKE_SPCTL_FAIL:-}" ]]
"""

FAKE_CODESIGN = """#!/usr/bin/env bash
printf 'codesign' >> "$FAKE_LOG"
printf '\\x1f%s' "$@" >> "$FAKE_LOG"
printf '\\n' >> "$FAKE_LOG"
target="${@: -1}"
case "$target" in
  *.dmg) [[ -z "${FAKE_CODESIGN_DMG_FAIL:-}" ]] ;;
  *.app) [[ -z "${FAKE_CODESIGN_APP_FAIL:-}" && -d "$target" ]] ;;
  *) exit 1 ;;
esac
"""

FAKE_HDIUTIL = """#!/usr/bin/env bash
printf 'hdiutil' >> "$FAKE_LOG"
printf '\\x1f%s' "$@" >> "$FAKE_LOG"
printf '\\n' >> "$FAKE_LOG"
if [[ "$1" == attach ]]; then
  [[ -z "${FAKE_ATTACH_FAIL:-}" ]] || exit 1
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == -mountpoint ]]; then mountpoint="$2"; fi
    shift
  done
  [[ -d "$mountpoint" ]] || exit 1
  echo "$mountpoint" >> "$FAKE_MOUNTS"
  if [[ -z "${FAKE_NO_APP:-}" ]]; then
    mkdir -p "$mountpoint/RealCoffee.app/Contents"
    cat > "$mountpoint/RealCoffee.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleVersion</key><string>${FAKE_BUILD:-42}</string></dict></plist>
PLIST
  fi
  [[ -z "${FAKE_ATTACH_FAIL_MOUNTED:-}" ]] || exit 1
  exit 0
fi
if [[ "$1" == detach ]]; then
  [[ -z "${FAKE_DETACH_FAIL:-}" ]] || exit 1
  grep -qxF "$2" "$FAKE_MOUNTS" || exit 1
  grep -vxF "$2" "$FAKE_MOUNTS" > "$FAKE_MOUNTS.new" || true
  mv "$FAKE_MOUNTS.new" "$FAKE_MOUNTS"
  rm -rf "$2/RealCoffee.app"
  exit 0
fi
exit 1
"""

FAKE_STAT = """#!/usr/bin/env bash
printf 'stat' >> "$FAKE_LOG"
printf '\\x1f%s' "$@" >> "$FAKE_LOG"
printf '\\n' >> "$FAKE_LOG"
[[ -z "${FAKE_STAT_FAIL:-}" ]] || exit 1
[[ -z "${FAKE_STAT_EMPTY:-}" ]] || exit 0
[[ "$1 $2" == "-f %d" && $# -eq 3 && -e "$3" ]] || exit 1
if grep -qxF "$3" "$FAKE_MOUNTS"; then echo 2; else echo 1; fi
"""

FAKE_SSH = """#!/usr/bin/env bash
echo "ssh $*" >> "$FAKE_LOG"
while [[ "$1" == -* ]]; do shift 2; done
shift
HOME="$FAKE_REMOTE" bash -c "$1"
"""

FAKE_SCP = """#!/usr/bin/env bash
echo "scp $*" >> "$FAKE_LOG"
args=()
while [[ $# -gt 0 ]]; do
  if [[ "$1" == -o ]]; then shift 2; continue; fi
  args+=("$1")
  shift
done
dest="${args[${#args[@]}-1]}"
dest="$FAKE_REMOTE/${dest#*:}"
mkdir -p "$dest"
for src in "${args[@]:0:${#args[@]}-1}"; do cp "$src" "$dest"; done
if [[ -n "${FAKE_REMOTE_TAMPER:-}" ]]; then
  printf x >> "$dest"/*.dmg
fi
"""


def sha_line(name: str, data: bytes) -> str:
    return f"{hashlib.sha256(data).hexdigest()}  {name}\n"


class VerifyReleaseTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.tmp = pathlib.Path(self.tmp_obj.name).resolve()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, body in (
            ("gh", FAKE_GH),
            ("xcrun", FAKE_XCRUN),
            ("spctl", FAKE_SPCTL),
            ("codesign", FAKE_CODESIGN),
            ("hdiutil", FAKE_HDIUTIL),
            ("stat", FAKE_STAT),
            ("ssh", FAKE_SSH),
            ("scp", FAKE_SCP),
        ):
            path = self.bin / name
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)
        self.release = self.tmp / "release"
        self.release.mkdir()
        self.remote = self.tmp / "remote"
        self.remote.mkdir()
        self.log = self.tmp / "log"
        self.log.write_text("")
        self.assets = self.tmp / "assets"
        self.mounts = self.tmp / "mounts"
        self.mounts.write_text("")
        self.write_release(DMG, ZIP)
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.tmp),
            "TMPDIR": str(self.tmp),
            "FAKE_LOG": str(self.log),
            "FAKE_ASSETS": str(self.assets),
            "FAKE_RELEASE": str(self.release),
            "FAKE_REMOTE": str(self.remote),
            "FAKE_MOUNTS": str(self.mounts),
        }

    def write_release(self, dmg: str, zip_name: str, extra: tuple[str, ...] = ()) -> None:
        payloads = {dmg: b"dmg-bytes", zip_name: b"zip-bytes"}
        names = []
        for name, data in payloads.items():
            (self.release / name).write_bytes(data)
            (self.release / f"{name}.sha256").write_text(sha_line(name, data), encoding="utf-8")
            names += [name, f"{name}.sha256"]
        self.assets.write_text("\n".join(names + list(extra)) + "\n", encoding="utf-8")

    def run_script(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [str(SCRIPT), *args],
            capture_output=True,
            text=True,
            env={**self.env, **env},
            cwd=self.tmp,
        )

    def log_lines(self) -> list[str]:
        return self.log.read_text().splitlines()

    def calls(self, tool: str) -> list[list[str]]:
        return [
            line.split("\x1f")[1:]
            for line in self.log_lines()
            if line.split("\x1f")[0] == tool
        ]

    def assert_nothing_delivered(self, res: subprocess.CompletedProcess) -> None:
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse(any(line.startswith(("ssh", "scp")) for line in self.log_lines()))
        self.assertEqual(list(self.remote.iterdir()), [])

    def assert_detached(self) -> None:
        attaches = [call for call in self.calls("hdiutil") if call[0] == "attach"]
        self.assertEqual(len(attaches), 1)
        mountpoint = attaches[0][attaches[0].index("-mountpoint") + 1]
        self.assertIn(["detach", mountpoint], [call[:2] for call in self.calls("hdiutil")])
        self.assertEqual(self.mounts.read_text(), "")
        self.assertEqual(list(self.tmp.glob("verify-release.*")), [])

    def test_passes_every_check_and_prints_one_line_each(self) -> None:
        res = self.run_script("v0.1.0")
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = res.stdout.splitlines()
        self.assertEqual(len([line for line in lines if line.startswith("ok   checksum")]), 2)
        self.assertTrue(any("stapler validate" in line for line in lines))
        self.assertTrue(any("spctl" in line for line in lines))
        self.assertTrue(
            any(
                line.startswith("spctl -a -t open --context context:primary-signature")
                for line in self.log_lines()
            )
        )
        self.assertEqual(list(self.tmp.glob("verify-release.*")), [])

    def test_prints_the_verified_digest_of_each_asset(self) -> None:
        res = self.run_script("v0.1.0")
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = res.stdout.splitlines()
        self.assertIn(f"ok   checksum {DMG} {hashlib.sha256(b'dmg-bytes').hexdigest()}", lines)
        self.assertIn(f"ok   checksum {ZIP} {hashlib.sha256(b'zip-bytes').hexdigest()}", lines)

    def test_prints_the_build_number_of_the_app_in_the_image(self) -> None:
        res = self.run_script("v0.1.0")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("ok   build 42", res.stdout.splitlines())
        res = self.run_script("v0.1.0", FAKE_BUILD="317")
        self.assertIn("ok   build 317", res.stdout.splitlines())

    def test_app_without_a_numeric_build_number_is_refused_and_the_image_detached(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_BUILD="abc")
        self.assert_nothing_delivered(res)
        self.assertIn("FAIL build number", res.stderr)
        self.assert_detached()

    def test_dmg_and_app_are_pinned_to_the_project_team(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", DEVELOPMENT_TEAM="XXXXXXXXXX")
        self.assertEqual(res.returncode, 0, res.stderr)
        dmg_call, app_call = self.calls("codesign")
        self.assertEqual(dmg_call[:2], ["--verify", f"-R={DEVELOPER_ID}"])
        self.assertTrue(dmg_call[-1].endswith(f"/{DMG}"))
        self.assertEqual(app_call[:4], ["--verify", "--deep", "--strict", f"-R={APP_REQUIREMENT}"])
        self.assertTrue(app_call[-1].endswith("/RealCoffee.app"))
        attach = self.calls("hdiutil")[0]
        self.assertEqual(attach[:4], ["attach", "-nobrowse", "-readonly", "-mountpoint"])
        self.assertEqual(app_call[-1], f"{attach[4]}/RealCoffee.app")
        self.assertIn(f"ok   codesign team {TEAM_ID} {DMG}", res.stdout)
        self.assertIn(f"ok   codesign team {TEAM_ID} RealCoffee.app", res.stdout)
        tools = [re.split("[ \x1f]", line, maxsplit=1)[0] for line in self.log_lines()]
        first_remote = min(tools.index("ssh"), tools.index("scp"))
        self.assertTrue(all(i < first_remote for i, t in enumerate(tools) if t in ("codesign", "hdiutil")))
        self.assert_detached()

    def test_dmg_failing_the_team_requirement_is_refused(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_CODESIGN_DMG_FAIL="1")
        self.assert_nothing_delivered(res)
        self.assertIn(f"FAIL codesign team {TEAM_ID} {DMG}", res.stderr)
        self.assertEqual(self.calls("hdiutil"), [])

    def test_app_failing_the_team_requirement_is_refused_and_the_image_detached(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_CODESIGN_APP_FAIL="1")
        self.assert_nothing_delivered(res)
        self.assertIn(f"FAIL codesign team {TEAM_ID} RealCoffee.app", res.stderr)
        self.assert_detached()

    def attach_mountpoint(self) -> pathlib.Path:
        attaches = [call for call in self.calls("hdiutil") if call[0] == "attach"]
        self.assertEqual(len(attaches), 1)
        return pathlib.Path(attaches[0][attaches[0].index("-mountpoint") + 1])

    def detaches(self) -> list[list[str]]:
        return [call for call in self.calls("hdiutil") if call[0] == "detach"]

    def test_mount_failure_with_nothing_mounted_removes_the_work_directory(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_ATTACH_FAIL="1")
        self.assert_nothing_delivered(res)
        self.assertIn(f"FAIL mount {DMG}", res.stderr)
        self.assertEqual(len(self.calls("codesign")), 1)
        mountpoint = self.attach_mountpoint()
        self.assertEqual(
            self.calls("stat"),
            [["-f", "%d", str(mountpoint)], ["-f", "%d", str(mountpoint.parent)]],
        )
        self.assertEqual(self.detaches(), [])
        self.assertEqual(list(self.tmp.glob("verify-release.*")), [])

    def test_mount_failure_with_the_image_mounted_keeps_the_work_directory_when_detach_fails(self) -> None:
        res = self.run_script(
            "v0.1.0", "--deliver", "other-mac", FAKE_ATTACH_FAIL_MOUNTED="1", FAKE_DETACH_FAIL="1"
        )
        self.assert_nothing_delivered(res)
        self.assertIn(f"FAIL mount {DMG}", res.stderr)
        self.assertIn("FAIL detach", res.stderr)
        mountpoint = self.attach_mountpoint()
        self.assertEqual(len(self.calls("stat")), 2)
        self.assertEqual(
            [call[:3] for call in self.detaches()],
            [["detach", str(mountpoint), "-quiet"], ["detach", str(mountpoint), "-force"]],
        )
        self.assertEqual(self.mounts.read_text(), f"{mountpoint}\n")
        self.assertTrue((mountpoint / "RealCoffee.app").is_dir())
        self.assertEqual(list(self.tmp.glob("verify-release.*")), [mountpoint.parent])

    def test_mount_failure_with_an_unreadable_device_is_treated_as_mounted(self) -> None:
        for env in ({"FAKE_STAT_FAIL": "1"}, {"FAKE_STAT_EMPTY": "1"}):
            with self.subTest(**env):
                self.log.write_text("")
                res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_ATTACH_FAIL="1", **env)
                self.assert_nothing_delivered(res)
                self.assertIn(f"FAIL mount {DMG}", res.stderr)
                mountpoint = self.attach_mountpoint()
                self.assertTrue(self.calls("stat"))
                self.assertIn(["detach", str(mountpoint)], [call[:2] for call in self.detaches()])
                self.assertIn("FAIL detach", res.stderr)
                self.assertEqual(list(self.tmp.glob("verify-release.*")), [mountpoint.parent])
                shutil.rmtree(mountpoint.parent)

    def test_failed_detach_keeps_the_work_directory(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_DETACH_FAIL="1")
        self.assert_nothing_delivered(res)
        self.assertIn("FAIL detach", res.stderr)
        attaches = [call for call in self.calls("hdiutil") if call[0] == "attach"]
        self.assertEqual(len(attaches), 1)
        mountpoint = pathlib.Path(attaches[0][attaches[0].index("-mountpoint") + 1])
        self.assertEqual(self.mounts.read_text(), f"{mountpoint}\n")
        self.assertTrue((mountpoint / "RealCoffee.app").is_dir())
        self.assertEqual(list(self.tmp.glob("verify-release.*")), [mountpoint.parent])

    def test_image_without_the_app_is_refused_and_detached(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_NO_APP="1")
        self.assert_nothing_delivered(res)
        self.assertIn(f"FAIL RealCoffee.app missing from {DMG}", res.stderr)
        self.assertEqual(len(self.calls("codesign")), 1)
        self.assert_detached()

    def test_unreadable_team_id_is_refused_before_any_download(self) -> None:
        scripts = self.tmp / "scripts"
        scripts.mkdir()
        shutil.copy2(SCRIPT, scripts / "verify-release.sh")
        (scripts / "package-macos.sh").write_text('team_id="${DEVELOPMENT_TEAM:-}"\n', encoding="utf-8")
        res = subprocess.run(
            [str(scripts / "verify-release.sh"), "v0.1.0", "--deliver", "other-mac"],
            capture_output=True,
            text=True,
            env=self.env,
            cwd=self.tmp,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("FAIL team ID", res.stderr)
        self.assertEqual(self.log_lines(), [])

    def test_tampered_dmg_fails_checksum(self) -> None:
        (self.release / DMG).write_bytes(b"tampered")
        res = self.run_script("v0.1.0")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn(f"FAIL checksum of {DMG}", res.stderr)
        self.assertFalse(any(line.startswith(("xcrun", "spctl")) for line in self.log_lines()))

    def test_stapler_failure_exits_non_zero(self) -> None:
        res = self.run_script("v0.1.0", FAKE_STAPLER_FAIL="1")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("FAIL stapler validate", res.stderr)
        self.assertFalse(any(line.startswith("spctl") for line in self.log_lines()))

    def test_spctl_failure_exits_non_zero(self) -> None:
        res = self.run_script("v0.1.0", FAKE_SPCTL_FAIL="1")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("FAIL spctl", res.stderr)

    def test_ipa_asset_is_refused_before_download(self) -> None:
        self.write_release(DMG, ZIP, extra=("RealCoffee.ipa",))
        res = self.run_script("v0.1.0")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("IPA", res.stderr)
        self.assertFalse(any(line.startswith("gh release download") for line in self.log_lines()))

    def test_deliver_copies_after_every_check_passed(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac")
        self.assertEqual(res.returncode, 0, res.stderr)
        delivered = self.remote / "Downloads" / "RealCoffee-v0.1.0"
        self.assertEqual(
            sorted(p.name for p in delivered.iterdir()),
            sorted([DMG, f"{DMG}.sha256", ZIP, f"{ZIP}.sha256"]),
        )
        remote_calls = [line for line in self.log_lines() if line.startswith(("ssh", "scp"))]
        self.assertTrue(remote_calls)
        self.assertTrue(all("BatchMode=yes" in line for line in remote_calls))
        self.assertTrue(all("other-mac" in line for line in remote_calls))
        self.assertIn("ok   remote checksums on other-mac", res.stdout)

    def test_deliver_does_not_touch_the_host_when_a_check_fails(self) -> None:
        for env in ({"FAKE_STAPLER_FAIL": "1"}, {"FAKE_SPCTL_FAIL": "1"}):
            res = self.run_script("v0.1.0", "--deliver", "other-mac", **env)
            self.assertNotEqual(res.returncode, 0)
        (self.release / ZIP).write_bytes(b"tampered")
        res = self.run_script("v0.1.0", "--deliver", "other-mac")
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse(any(line.startswith(("ssh", "scp")) for line in self.log_lines()))
        self.assertEqual(list(self.remote.iterdir()), [])

    def test_deliver_fails_when_remote_checksum_fails(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "other-mac", FAKE_REMOTE_TAMPER="1")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("FAIL remote checksum on other-mac", res.stderr)

    def test_zip_sidecar_swapped_for_dmg_sidecar_is_refused_before_any_remote_call(self) -> None:
        (self.release / f"{ZIP}.sha256").write_text(sha_line(DMG, b"dmg-bytes"), encoding="utf-8")
        (self.release / ZIP).write_bytes(b"corrupt")
        res = self.run_script("v0.1.0", "--deliver", "other-mac")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn(f"FAIL checksum of {ZIP}", res.stderr)
        self.assertFalse(any(line.startswith(("ssh", "scp")) for line in self.log_lines()))

    def test_sidecar_naming_another_file_still_checks_its_own_asset(self) -> None:
        (self.release / f"{ZIP}.sha256").write_text(sha_line("other.bin", b"zip-bytes"), encoding="utf-8")
        res = self.run_script("v0.1.0")
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_sidecar_without_a_64_hex_digest_is_refused(self) -> None:
        digest = hashlib.sha256(b"zip-bytes").hexdigest()
        good = sha_line(ZIP, b"zip-bytes")
        for content in (
            "",
            f"{digest[:63]}  {ZIP}\n",
            f"{digest}0  {ZIP}\n",
            f"{'z' * 64}  {ZIP}\n",
            f"  {ZIP}\n",
            f"SHA256 ({ZIP}) = {digest}\n",
            f"not a digest\n{good}",
        ):
            (self.release / f"{ZIP}.sha256").write_text(content, encoding="utf-8")
            res = self.run_script("v0.1.0", "--deliver", "other-mac")
            self.assertNotEqual(res.returncode, 0, content)
        self.assertFalse(any(line.startswith(("ssh", "scp")) for line in self.log_lines()))

    def test_deliver_requires_a_host(self) -> None:
        res = self.run_script("v0.1.0", "--deliver")
        self.assertEqual(res.returncode, 2)
        self.assertEqual(self.log_lines(), [])

    def test_host_is_not_hard_coded_and_options_are_rejected_as_host(self) -> None:
        res = self.run_script("v0.1.0", "--deliver", "-oProxyCommand=evil")
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(self.log_lines(), [])

    def test_asset_name_with_a_quote_is_refused_before_any_remote_call(self) -> None:
        for path in self.release.iterdir():
            path.unlink()
        self.write_release(DMG, "ext'; touch pwned; '.zip")
        res = self.run_script("v0.1.0", "--deliver", "other-mac")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("FAIL asset name", res.stderr)
        self.assertFalse(any(line.startswith(("ssh", "scp")) for line in self.log_lines()))
        self.assertEqual(list(self.remote.iterdir()), [])

    def test_verification_alone_never_uses_ssh(self) -> None:
        res = self.run_script("v0.1.0")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse(any(line.startswith(("ssh", "scp")) for line in self.log_lines()))


if __name__ == "__main__":
    unittest.main()
