import hashlib
import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
SCRIPT = SCRIPTS_DIR / "verify-release.sh"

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
        self.write_release(DMG, ZIP)
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.tmp),
            "TMPDIR": str(self.tmp),
            "FAKE_LOG": str(self.log),
            "FAKE_ASSETS": str(self.assets),
            "FAKE_RELEASE": str(self.release),
            "FAKE_REMOTE": str(self.remote),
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
