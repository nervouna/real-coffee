import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import lint_forbidden
import lint_no_comments


class LintForbiddenTest(unittest.TestCase):
    def run_rules(self, files: dict[str, str]) -> list[tuple[str, int, str]]:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for rel, content in files.items():
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content, encoding="utf-8")
            return lint_forbidden.lint_root(root)

    def ids(self, files: dict[str, str]) -> list[str]:
        return [rule_id for _, _, rule_id in self.run_rules(files)]

    def test_shares_skip_dirs_with_comment_lint(self) -> None:
        self.assertIs(lint_forbidden.SKIP_DIRS, lint_no_comments.SKIP_DIRS)

    def test_native_oneshot(self) -> None:
        bad = {"extension/src/a.ts": "chrome.runtime.sendNativeMessage(h, m);\n"}
        self.assertEqual(self.run_rules(bad), [("extension/src/a.ts", 1, "native-oneshot")])
        good = {"extension/src/a.ts": "chrome.runtime.connectNative(h);\nsendNativeMessageLater();\n"}
        self.assertEqual(self.ids(good), [])
        outside = {"extension/test/a.ts": "sendNativeMessage(h);\n"}
        self.assertEqual(self.ids(outside), [])

    def test_tab_send_frame_single_line(self) -> None:
        bad = {"extension/src/a.ts": "\n\nchrome.tabs.sendMessage(id, msg);\n"}
        self.assertEqual(self.run_rules(bad), [("extension/src/a.ts", 3, "tab-send-frame")])
        good = {"extension/src/a.ts": "chrome.tabs.sendMessage(id, msg, { frameId });\n"}
        self.assertEqual(self.ids(good), [])

    def test_tab_send_frame_multi_line(self) -> None:
        good = {
            "extension/src/a.ts": (
                "await chrome.tabs.sendMessage(\n"
                "  tabId,\n"
                "  { type: 'fill', items: [1, 2] },\n"
                "  { frameId: target.frameId },\n"
                ");\n"
            )
        }
        self.assertEqual(self.ids(good), [])
        bad = {
            "extension/src/a.ts": (
                "const x = 1;\n"
                "await chrome.tabs.sendMessage(\n"
                "  tabId,\n"
                "  { type: 'fill', items: [1, 2] },\n"
                ");\n"
                "chrome.tabs.sendMessage(id, m, { frameId: 0 });\n"
            )
        }
        self.assertEqual(self.run_rules(bad), [("extension/src/a.ts", 2, "tab-send-frame")])

    def test_tab_send_frame_payload_key_is_not_options(self) -> None:
        bad = {"extension/src/a.ts": 'chrome.tabs.sendMessage(tabId, { frameId: 1, type: "x" });\n'}
        self.assertEqual(self.ids(bad), ["tab-send-frame"])
        two_args = {"extension/src/a.ts": "chrome.tabs.sendMessage(tabId, frameId);\n"}
        self.assertEqual(self.ids(two_args), ["tab-send-frame"])

    def test_tab_send_frame_options_variable_is_flagged(self) -> None:
        files = {"extension/src/a.ts": "chrome.tabs.sendMessage(tabId, msg, options);\n"}
        self.assertEqual(self.ids(files), ["tab-send-frame"])

    def test_tab_send_frame_ignores_string_contents(self) -> None:
        good = {
            "extension/src/a.ts": (
                'chrome.tabs.sendMessage(tabId, "a), b", { frameId });\n'
                'chrome.tabs.sendMessage(tabId, `x ${f("),")} ),`, { frameId });\n'
                "chrome.tabs.sendMessage(tabId, 'it\\'s ,', { frameId: 0 });\n"
            )
        }
        self.assertEqual(self.ids(good), [])
        bad = {"extension/src/a.ts": 'chrome.tabs.sendMessage(tabId, "frameId, frameId)");\n'}
        self.assertEqual(self.ids(bad), ["tab-send-frame"])

    def test_tab_send_frame_quoted_option_keys(self) -> None:
        good = {
            "extension/src/a.ts": (
                'chrome.tabs.sendMessage(tabId, msg, {"frameId": 0});\n'
                "chrome.tabs.sendMessage(tabId, msg, { 'frameId' : 0, other: 1 });\n"
                'chrome.tabs.sendMessage(tabId, msg, { other: 1, "frameId": 0 });\n'
            )
        }
        self.assertEqual(self.ids(good), [])

    def test_tab_send_frame_string_value_is_not_a_key(self) -> None:
        for options in ('{ note: "frameId" }', "{ note: 'frameId' }", '{ "frameId" }', 'c ? "frameId" : 0'):
            files = {"extension/src/a.ts": f"chrome.tabs.sendMessage(tabId, msg, {options});\n"}
            self.assertEqual(self.ids(files), ["tab-send-frame"], options)

    def test_honest_uv(self) -> None:
        bad = {"apple/RealCoffeeAutoFill/A.swift": "let r = f(userVerified: true)\n"}
        self.assertEqual(
            self.run_rules(bad), [("apple/RealCoffeeAutoFill/A.swift", 1, "honest-uv")]
        )
        good = {"apple/RealCoffeeAutoFill/A.swift": "let r = f(userVerified: verified)\n"}
        self.assertEqual(self.ids(good), [])
        for rel in (
            "apple/RealCoffeeAutoFillTests/A.swift",
            "apple/Packages/RealCoffeeKit/Tests/RealCoffeeKitTests/A.swift",
        ):
            self.assertEqual(self.ids({rel: "f(userVerified: true)\n"}), [])

    def test_ext_console(self) -> None:
        for call in ("console.log(x)", "console.error(x)", "console.debug (x)"):
            self.assertEqual(self.ids({"extension/src/a.ts": call + "\n"}), ["ext-console"])
        good = {"extension/src/a.ts": "const consoleLike = 1;\nlogger.log(x);\n"}
        self.assertEqual(self.ids(good), [])
        self.assertEqual(self.ids({"extension/test/a.ts": "console.log(x)\n"}), [])

    def test_swift_stdout(self) -> None:
        for call in ("print(x)", "debugPrint(x)", "dump(x)", 'NSLog("a")', "os_log(.error)"):
            files = {"apple/RealCoffeeApp/A.swift": f"    {call}\n"}
            self.assertEqual(self.ids(files), ["swift-stdout"], call)
        good = {
            "apple/RealCoffeeApp/A.swift": (
                "let s = printer(x)\nlet t = formatter.print(x)\nlet u = fingerprint(x)\n"
            )
        }
        self.assertEqual(self.ids(good), [])
        for rel in (
            "apple/RealCoffeeiOSTests/A.swift",
            "apple/Packages/RealCoffeeKit/Tests/RealCoffeeKitTests/A.swift",
        ):
            self.assertEqual(self.ids({rel: "print(x)\n"}), [])

    def test_rust_stdout(self) -> None:
        for crate in ("rc-core", "rc-ffi", "rc-wasm"):
            for mac in ("print!", "println!", "eprint!", "eprintln!", "dbg!"):
                files = {f"crates/{crate}/src/lib.rs": f'    {mac}("x");\n'}
                self.assertEqual(self.ids(files), ["rust-stdout"], (crate, mac))
        good = {"crates/rc-core/src/lib.rs": 'let s = format!("x");\nwrite!(f, "x")?;\n'}
        self.assertEqual(self.ids(good), [])
        self.assertEqual(self.ids({"crates/rc-core/tests/a.rs": 'println!("x");\n'}), [])
        self.assertEqual(self.ids({"crates/rc-cli/src/main.rs": 'println!("x");\n'}), [])

    def test_secure_field_roman(self) -> None:
        path = "apple/RealCoffeeApp/Views/A.swift"
        bad_cases = (
            'SecureField("P", text: $p)\n',
            'SecureField("P", text: $p)\n    .textFieldStyle(.roundedBorder)\n',
            'SecureField("P", text: $p)\n    .onSubmit { go() }\n',
            'if a {\n    SecureField("P", text: $p)\n} else {\n    X().romanOnlyInput()\n}\n',
            'SecureField("romanOnlyInput()", text: $p)\nText("x").romanOnlyInput()\n',
        )
        for source in bad_cases:
            self.assertEqual(self.ids({path: source}), ["secure-field-roman"], source)
        good_cases = (
            'SecureField("P", text: $p).romanOnlyInput()\n',
            'SecureField("P", text: $p)\n    .textFieldStyle(.roundedBorder)\n    .romanOnlyInput()\n    .focused($f)\n',
            'SecureField("P", text: $p)\n    .onSubmit {\n        run { x() }\n    }\n    .romanOnlyInput()\n',
            'MySecureField("P")\n',
        )
        for source in good_cases:
            self.assertEqual(self.ids({path: source}), [], source)
        for rel in (
            "apple/RealCoffeeiOS/A.swift",
            "apple/RealCoffeeAutoFill/A.swift",
            "apple/RealCoffeeAppTests/A.swift",
        ):
            self.assertEqual(self.ids({rel: 'SecureField("P", text: $p)\n'}), [], rel)

    def test_skipped_directories(self) -> None:
        files = {
            "extension/src/node_modules/a.ts": "console.log(1)\n",
            "crates/rc-core/target/x.rs": 'println!("x");\n',
        }
        self.assertEqual(self.ids(files), [])

    def test_cli_output_and_exit_code(self) -> None:
        script = SCRIPTS_DIR / "lint_forbidden.py"
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "extension/src").mkdir(parents=True)
            source = root / "extension/src/a.ts"
            source.write_text("ok\nconsole.log(1)\n", encoding="utf-8")
            bad = subprocess.run(
                [sys.executable, str(script), "--root", str(root)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(bad.returncode, 1)
            message = next(r.message for r in lint_forbidden.RULES if r.id == "ext-console")
            self.assertEqual(bad.stdout.strip(), f"extension/src/a.ts:2: ext-console {message}")
            source.write_text("ok\n", encoding="utf-8")
            good = subprocess.run(
                [sys.executable, str(script), "--root", str(root)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(good.returncode, 0)
            self.assertEqual(good.stdout, "")


if __name__ == "__main__":
    unittest.main()
