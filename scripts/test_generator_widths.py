import io
import json
import subprocess
import unittest
from concurrent.futures import wait
from contextlib import ExitStack, contextmanager, redirect_stdout
from threading import Event, current_thread
from unittest.mock import patch

import generator_widths as widths


PRIMARY = "11111111-1111-1111-1111-111111111111"
SECONDARY = "22222222-2222-2222-2222-222222222222"


class SimulatorStartupTests(unittest.TestCase):
    def setUp(self):
        self.now = 1000
        self.calls = []
        self.sleeps = []
        self.elapsed = {}
        self.responses = {"getenv": PRIMARY.encode() + b"\n", "bootstatus": b"private output"}
        self.log = io.StringIO()
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(redirect_stdout(self.log))
        stack.enter_context(patch.object(widths.time, "monotonic", lambda: self.now))
        stack.enter_context(patch.object(widths.time, "sleep", self.sleep))
        stack.enter_context(patch.object(widths.subprocess, "run", self.simulate))
        stack.enter_context(patch.object(widths, "wait", lambda futures, timeout: wait(futures)))

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds + self.elapsed.get("oversleep", 0)

    def simulate(self, command, *, check, stdout, stderr, timeout):
        self.assertEqual(command[:2], ["xcrun", "simctl"])
        self.assertTrue(check)
        self.assertIn(stdout, (subprocess.PIPE, subprocess.DEVNULL))
        self.assertIn(stderr, (subprocess.STDOUT, subprocess.DEVNULL))
        stage = command[2]
        self.calls.append((command[2:], timeout))
        self.now += self.elapsed.get(stage, 0)
        response = self.responses.get(stage)
        if isinstance(response, list):
            response = response.pop(0)
        if callable(response):
            response = response()
        if isinstance(response, Exception):
            raise response
        return subprocess.CompletedProcess(command, 0, stdout=response)

    def tearDown(self):
        for value in (PRIMARY, SECONDARY, "private output"):
            self.assertNotIn(value, self.log.getvalue())

    def test_shutdown_primary_boots_once_and_spends_one_budget(self):
        self.elapsed = {"boot": 155, "getenv": 10, "bootstatus": 12}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 25),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 13),
        ])
        for stage in ("boot", "getenv", "bootstatus"):
            self.assertIn(f"simctl {stage} completed", self.log.getvalue())
        self.assertEqual(self.sleeps, [])
        self.assertIn("177.000s", self.log.getvalue())

    def test_cold_primary_waits_for_identity_window_after_early_readiness(self):
        self.elapsed = {"boot": 2, "bootstatus": 90, "getenv": 5}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [58])
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 178),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])
        self.assertIn("iPhone ready in 155.000s", self.log.getvalue())

    def test_cold_primary_late_wake_shortens_identity_timeout(self):
        self.elapsed = {"boot": 2, "bootstatus": 90, "oversleep": 4, "getenv": 26}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [58])
        self.assertEqual(self.calls[-1], (["getenv", PRIMARY, "SIMULATOR_UDID"], 26))
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_cold_primary_never_starts_identity_after_window_expires(self):
        self.elapsed = {"boot": 2, "bootstatus": 90, "oversleep": 31}
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [58])
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_cold_primary_stops_immediately_on_early_readiness_failure(self):
        self.elapsed = {"boot": 2, "bootstatus": 90}
        self.responses["bootstatus"] = subprocess.CalledProcessError(1, "private output")
        with self.assertRaises(subprocess.CalledProcessError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [])
        self.assertEqual(self.now, 1092)
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_booted_primary_checks_identity_and_readiness_without_booting(self):
        self.elapsed = {"bootstatus": 8}
        widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assertEqual(self.calls, [
            (["bootstatus", PRIMARY], 180),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])
        self.assertEqual(self.sleeps, [])
        self.assertIn("iPhone ready in 8.000s", self.log.getvalue())

    @contextmanager
    def overlapping_primary(self, *, identity=PRIMARY.encode(), status=b"private output", duration=30):
        started = Event()
        release = Event()
        self.elapsed = {"boot": 3, "getenv": duration}

        def observe():
            self.observer = current_thread()
            started.set()
            self.assertTrue(release.wait(5))
            return status

        def reach_window(futures, timeout):
            self.assertTrue(started.wait(5))
            self.assertEqual(timeout, 147)
            self.now += timeout
            return wait(futures, timeout=0)

        def identify():
            self.assertTrue(started.is_set())
            release.set()
            return identity

        self.responses.update(bootstatus=observe, getenv=identify)
        with patch.object(widths, "wait", reach_window):
            yield
        self.assertFalse(self.observer.is_alive())
        self.assertEqual(self.sleeps, [])
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 177),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])

    def test_slow_primary_readiness_overlaps_identity_until_the_deadline(self):
        with self.overlapping_primary():
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_primary_rejects_migration_failure_after_identity_started(self):
        with self.overlapping_primary(status=b"Data Migration Failed"):
            with self.assertRaisesRegex(ValueError, "Incomplete simulator boot"):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_primary_joins_readiness_even_if_overlapping_identity_fails(self):
        with self.overlapping_primary(identity=SECONDARY.encode()):
            with self.assertRaisesRegex(ValueError, "Unexpected simulator"):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_overlapping_primary_checks_reject_late_success(self):
        with self.overlapping_primary(duration=31):
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_unexpected_state_or_invalid_target_stops_before_any_command(self):
        for phone, state in [(PRIMARY, "private output"), (PRIMARY, None), ("booted", "Shutdown")]:
            with self.subTest(state=state), self.assertRaises(ValueError):
                widths.boot_phone(phone, state, primary=True)
        self.assertEqual(self.calls, [])

    def test_primary_identity_failure_rejects_a_ready_phone(self):
        for identity in (b"", SECONDARY.encode(), PRIMARY.encode() + b"\nprivate output"):
            self.responses["getenv"] = identity
            self.calls.clear()
            with self.assertRaises(ValueError):
                widths.boot_phone(PRIMARY, "Booted", primary=True)
            self.assertEqual(self.calls, [
                (["bootstatus", PRIMARY], 180),
                (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
            ])

    def test_secondary_identity_failure_stops_before_bootstatus(self):
        with self.assertRaises(ValueError):
            widths.boot_phone(SECONDARY, "Shutdown", primary=False)
        self.assertEqual(self.calls, [
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
        ])

    def test_migration_failure_rejects_successful_bootstatus(self):
        self.responses["bootstatus"] = b"private output\n  Data Migration Failed\r\n"
        with self.assertRaises(ValueError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_bootstatus_timeout_reports_only_the_last_phase(self):
        first = b"Status=2, isTerminal=NO, Elapsed=00:12.\nWaiting on Data Migration\n"
        last = b"Status=4, isTerminal=NO, Elapsed=02:54.\nWaiting on System App\n"
        output = first + last + PRIMARY.encode() + b" private output"
        self.responses["bootstatus"] = subprocess.TimeoutExpired("bootstatus", 180, output=output)
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        log = self.log.getvalue()
        self.assertIn("Last reported boot phase: system app", log)
        self.assertNotIn("migration", log.lower())
        self.assertNotIn("Status=", log)
        self.assertNotIn("Waiting on", log)

    def test_bootstatus_timeout_with_unknown_or_missing_progress(self):
        unknown = b"Status=2, isTerminal=NO\nStatus=97, isTerminal=NO\nprivate output"
        for output, phase in [(unknown, "unknown"), (None, "unavailable"), (b"", "unavailable")]:
            with self.subTest(phase=phase):
                start = self.log.tell()
                self.responses["bootstatus"] = subprocess.TimeoutExpired("bootstatus", 180, output=output)
                with self.assertRaises(subprocess.TimeoutExpired):
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                log = self.log.getvalue()[start:]
                self.assertIn(f"Last reported boot phase: {phase}", log)
                self.assertNotIn("97", log)

    def test_late_bootstatus_reports_progress_but_still_fails(self):
        self.elapsed["bootstatus"] = 181
        self.responses["bootstatus"] = b"Status=4294967295, isTerminal=YES\nFinished\nprivate output"
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assertIn("Last reported boot phase: finished", self.log.getvalue())
        self.assertEqual([args[0] for args, _ in self.calls], ["bootstatus"])

    def test_subprocess_failures_stop_at_failed_stage_without_retry(self):
        self.check_failures(PRIMARY, ["boot", "bootstatus", "getenv"])
        self.check_failures(SECONDARY, ["boot", "getenv", "bootstatus"])

    def check_failures(self, phone, stages):
        self.responses["getenv"] = phone.encode()
        for index, stage in enumerate(stages):
            errors = [
                OSError("private output"),
                subprocess.CalledProcessError(1, "private output"),
                subprocess.TimeoutExpired("private output", 1),
            ]
            for error in errors:
                self.calls.clear()
                with self.subTest(stage=stage, error=type(error)), patch.dict(self.responses, {stage: error}):
                    with self.assertRaises(type(error)):
                        widths.boot_phone(phone, "Shutdown", primary=phone == PRIMARY)
                    self.assertEqual([args[0] for args, _ in self.calls], stages[:index + 1])

    def test_primary_deadline_can_prevent_or_interrupt_identity(self):
        self.check_deadline(PRIMARY, [
            ({"boot": 180}, 1),
            ({"boot": 181}, 1),
            ({"getenv": 31}, 3),
            ({"boot": 160, "bootstatus": 20}, 2),
            ({"boot": 160, "bootstatus": 21}, 2),
            ({"boot": 140, "bootstatus": 30, "getenv": 11}, 3),
        ])

    def test_secondary_deadline_can_prevent_or_interrupt_readiness(self):
        self.check_deadline(SECONDARY, [
            ({"boot": 180}, 1),
            ({"boot": 181}, 1),
            ({"getenv": 31}, 2),
            ({"boot": 160, "getenv": 20}, 2),
            ({"boot": 160, "getenv": 21}, 2),
            ({"boot": 140, "getenv": 10, "bootstatus": 31}, 3),
        ])

    def check_deadline(self, phone, cases):
        self.responses["getenv"] = phone.encode()
        for elapsed, count in cases:
            self.elapsed = elapsed
            self.calls.clear()
            with self.subTest(elapsed=elapsed), self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(phone, "Shutdown", primary=phone == PRIMARY)
            self.assertEqual(len(self.calls), count)

    def devices(self, primary_state, secondary_state="Shutdown", runtime="ios"):
        devices = {"ios": [{"udid": PRIMARY, "isAvailable": True, "state": primary_state}]}
        devices.setdefault(runtime, []).append({"udid": SECONDARY, "isAvailable": True, "state": secondary_state})
        return json.dumps({"devices": devices})

    def test_secondary_requires_matching_runtime_and_confirmed_shutdown(self):
        booted = self.devices("Booted")
        for states, stages in [
            ([booted, booted], ["list", "shutdown", "list"]),
            ([self.devices("Shutdown", "Booted")], ["list"]),
            ([self.devices("Shutdown", runtime="other")], ["list"]),
            ([self.devices("Booting")], ["list"]),
        ]:
            self.calls.clear()
            self.responses["list"] = states
            with patch.object(widths, "start_secondary_fixture") as fixture:
                with self.assertRaises(ValueError):
                    widths.prepare_secondary(PRIMARY, SECONDARY)
                fixture.assert_not_called()
            self.assertEqual([args[0] for args, _ in self.calls], stages)

    def test_secondary_gets_its_own_budget_after_shutdown_and_recheck(self):
        self.responses["list"] = [self.devices("Booted"), self.devices("Shutdown")]
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"shutdown": 40, "boot": 130, "getenv": 20, "bootstatus": 25}
        with patch.object(widths, "start_secondary_fixture") as fixture:
            widths.prepare_secondary(PRIMARY, SECONDARY)
            fixture.assert_called_once_with(SECONDARY)
        self.assertEqual(self.calls, [
            (["list", "devices", "available", "-j"], 30),
            (["shutdown", PRIMARY], 60),
            (["list", "devices", "available", "-j"], 30),
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 30),
        ])

    def test_secondary_late_success_never_starts_fixture(self):
        self.responses["list"] = self.devices("Shutdown")
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"boot": 155, "getenv": 20, "bootstatus": 6}
        with patch.object(widths, "start_secondary_fixture") as fixture:
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.prepare_secondary(PRIMARY, SECONDARY)
            fixture.assert_not_called()
