import io
import subprocess
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from linux.arch import verify as arch
    import verify_disposable


class ArchImageTests(unittest.TestCase):
    marker = "synthetic-marker"
    toolchain = "#7 [builder 1/4] RUN pacman -S synthetic-marker\n"
    failed = "#7 ERROR: process synthetic-marker failed\n"

    def test_failed_step_selects_only_its_own_diagnostics(self):
        cases = (
            ("#7 [internal] load metadata for synthetic-marker\n#7 ERROR: failed to authorize: synthetic-marker",
             "registry", "authorization"),
            ("#7 [desktop 1/3] FROM synthetic-marker\n#7 ERROR: failed to do request: synthetic-marker",
             "registry", "request"),
            ("#7 [desktop 2/3] RUN printf synthetic-marker\n#7 1.2 sha256sum: WARNING: synthetic-marker\n" + self.failed,
             "desktop-packages", "integrity"),
            (self.toolchain + "#7 1.23 error: target not found: synthetic-marker\n" + self.failed,
             "toolchain", "unavailable"),
            ("#7 [builder 4/4] RUN mkdir fetch && tar -xf synthetic-marker\n"
             "#7 1.234 error: failed to download synthetic-marker\n" + self.failed,
             "dependency-fetch", "download"),
        )
        unrelated = "#70 [builder 1/4] RUN pacman -S other\n#70 1.2 error: failed retrieving file other\n"
        for progress, phase, reason in cases:
            with self.subTest(phase=phase, reason=reason):
                error = subprocess.CalledProcessError(1, self.marker, output=unrelated + progress)
                self.assertEqual(arch.image_failure(error), (phase, reason))

    def test_missing_conflicting_and_oversized_evidence_stays_unknown(self):
        for progress in (
            None,
            "",
            self.toolchain,
            self.failed,
            self.failed + self.toolchain,
            self.toolchain + "#7 DONE 3.1s\n" + self.failed,
            self.toolchain + "#70 ERROR: synthetic-marker\n",
            self.toolchain + self.failed + "#8 ERROR: synthetic-marker\n",
            self.toolchain + "#7 [internal] load metadata for synthetic-marker\n" + self.failed,
            "#7 [builder 2/4] COPY synthetic-marker\n" + self.failed,
            self.toolchain + self.failed + "x" * (2 * 1024 * 1024),
        ):
            error = subprocess.CalledProcessError(1, self.marker, stderr=progress)
            self.assertEqual(arch.image_failure(error), ("unknown", "unknown"))
        mixed = subprocess.CalledProcessError(1, self.marker, output=self.toolchain + self.failed, stderr=self.failed)
        self.assertEqual(arch.image_failure(mixed), ("unknown", "unknown"))

    def test_unrecognized_or_conflicting_reasons_preserve_only_the_phase(self):
        for messages in (
            "#7 1.2 synthetic-marker\n",
            "#7 1.2 warning: error: target not found: synthetic-marker\n",
            "#7 1.2 error: target not found: synthetic-marker\n#7 2.1 error: failed retrieving file synthetic-marker\n",
        ):
            error = subprocess.CalledProcessError(1, self.marker, stderr=self.toolchain + messages + self.failed)
            self.assertEqual(arch.image_failure(error), ("toolchain", "unknown"))

    def assert_image_failure(self, failure, expected):
        context = Path(self.marker) / "context"
        identifier = "sha256:" + "a" * 64
        with (
            patch.object(arch, "docker", side_effect=failure) as build,
            patch.object(verify_disposable, "docker", side_effect=["", identifier, "", ""]) as cleanup,
            patch.object(verify_disposable.signal, "pthread_sigmask"),
            redirect_stdout(io.StringIO()) as stdout,
            redirect_stderr(io.StringIO()) as stderr,
            self.assertRaises(type(failure)) as raised,
            arch.Resource("image") as resource,
        ):
            arch.image(context, resource, "builder")
        self.assertIs(raised.exception, failure)
        self.assertNotIn(self.marker, str(failure))
        self.assertNotIn(self.marker, repr(failure))
        self.assertEqual(stdout.getvalue(), "Preparing pinned Arch builder userspace\n")
        self.assertEqual(stderr.getvalue(), f"Arch image build failed ({expected})\n")
        build.assert_called_once_with("build", "--pull", "--target", "builder", "--label", resource.label,
                                      "--iidfile", str(context.parent / "builder"), str(context), timeout=900)
        self.assertEqual(cleanup.call_count, 4)
        self.assertEqual(cleanup.call_args_list[2].args, ("image", "rm", "--no-prune", identifier))

    def test_exit_reports_only_fixed_labels_and_preserves_cleanup(self):
        progress = self.toolchain + "#7 1.2 error: failed retrieving file https://synthetic-marker\n" + self.failed
        failure = subprocess.CalledProcessError(17, [self.marker], output=self.marker, stderr=progress)
        self.assert_image_failure(failure, "exit=17 phase=toolchain reason=download")
        self.assertEqual(failure.returncode, 17)

    def test_timeout_preserves_cleanup_without_guessing_from_partial_bytes(self):
        progress = self.toolchain.encode() + b"#7 1.2 error: target not found: synthetic-marker\xff"
        failure = subprocess.TimeoutExpired([self.marker], 900, stderr=progress)
        self.assert_image_failure(failure, "timeout phase=unknown reason=unknown")
        self.assertEqual(failure.timeout, 900)
