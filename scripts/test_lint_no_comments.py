import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import lint_no_comments


class LintNoCommentsUnitTest(unittest.TestCase):
    def scan(self, suffix: str, content: str) -> list[int]:
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / f"sample{suffix}"
            path.write_text(content, encoding="utf-8")
            return lint_no_comments.scan_file(path)

    def test_python_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                "#!/usr/bin/env python3",
                'url = "https://example.com/#anchor"',
                "single = '# not a comment'",
                'multi = """',
                "# inside triple double quote",
                '"""',
                "multi_single = '''",
                "# inside triple single quote",
                "'''",
                'raw = r"\\# still string"',
                'fstr = f"value: {1} # still string"',
                "",
            ]
        )
        self.assertEqual(self.scan(".py", clean), [])

        self.assertEqual(self.scan(".py", "# line 1 comment\nx = 1\n"), [1])
        self.assertEqual(self.scan(".py", "  #!/usr/bin/env python3\nx = 1\n"), [1])
        self.assertEqual(self.scan(".py", "x = 1\n#!/usr/bin/env python3\n"), [2])
        self.assertEqual(self.scan(".py", "x = 1\ny = 2 # inline\n"), [2])
        self.assertEqual(self.scan(".py", "# -*- coding: utf-8 -*-\nx = 1\n"), [1])

    def test_shell_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                "#!/usr/bin/env bash",
                "set -euo pipefail",
                "a='# not a comment'",
                "b='backslash \\ # still in single quote'",
                "b2='it'\\''s # still ok'",
                'c="# also not a comment"',
                'd="escaped \\" # still string"',
                'e="$(echo "nested # ok")"',
                "count=$#",
                'items=("a" "b")',
                'len="${#items[@]}"',
                "trimmed=${a#prefix}",
                "deep=${a##*/}",
                "echo \\#escaped",
                "echo foo#bar",
                "URL=https://example.com/#frag",
                "",
            ]
        )
        self.assertEqual(self.scan(".sh", clean), [])

        self.assertEqual(self.scan(".sh", "# bad line 1\necho ok\n"), [1])
        self.assertEqual(self.scan(".sh", "  #!/bin/sh\n"), [1])
        self.assertEqual(self.scan(".sh", "echo ok\n#!/bin/sh\n"), [2])
        self.assertEqual(self.scan(".sh", "echo ok # trailing\n"), [1])
        self.assertEqual(self.scan(".sh", "echo ok;#after semicolon\n"), [1])
        self.assertEqual(self.scan(".sh", 'echo "a\\"" # after escaped quote\n'), [1])
        self.assertEqual(self.scan(".sh", 'x="$(echo hi # inside subshell\n)"\n'), [1])

    def test_rust_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                "#[derive(Debug)]",
                "#![allow(dead_code)]",
                "pub fn demo<'a, 'b>(s: &'a str, t: &'b str) -> &'static str {",
                '    let u = "https://example.com/#path";',
                '    let esc = "quote \\" // not a comment";',
                '    let bstr = b"https://example.com/*not*/";',
                '    let cstr = c"https://example.com//c";',
                '    let raw1 = r"https://example.com // /* */";',
                '    let raw2 = r#"has " // not comment"#;',
                '    let raw3 = r##"has "# /* not comment */"##;',
                '    let braw = br#"// /*"#;',
                '    let craw = cr#"// /*"#;',
                "    let r#type = 42;",
                "    let ch1 = '/';",
                "    let ch2 = '*';",
                "    let ch3 = '\\'';",
                "    let bch = b'/';",
                "    'outer: loop { break 'outer; }",
                '    let _ = (s, t, u, esc, bstr, cstr, raw1, raw2, raw3, braw, craw, r#type, ch1, ch2, ch3, bch);',
                '    "https://ok.example"',
                "}",
                "",
            ]
        )
        self.assertEqual(self.scan(".rs", clean), [])

        bad = "\n".join(
            [
                "// line comment",
                "/// doc comment",
                "//! inner doc comment",
                "/* block comment */",
                "/* outer /* inner */ still comment",
                "*/",
                "fn f<'a>() -> &'a str {",
                "    let c = '/'; // trailing after char",
                '    let r = r"multiline',
                '    // inside raw string',
                '    ";',
                "    // line 12",
                "}",
                "",
            ]
        )
        self.assertEqual(self.scan(".rs", bad), [1, 2, 3, 4, 5, 8, 12])

        raw_backslash_close = 'let s = r"\\"; // after raw string\n'
        self.assertEqual(self.scan(".rs", raw_backslash_close), [1])

        lifetime_then_comment = "fn g<'a, 'b>() {\n    // bad\n}\n"
        self.assertEqual(self.scan(".rs", lifetime_then_comment), [2])

    def test_swift_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                "import SwiftUI",
                "@available(macOS 14, *)",
                "struct ContentView: View {",
                "    var body: some View {",
                '        let u = "https://example.com // /*"',
                '        let esc = "quote \\" // ok"',
                '        let multi = """',
                "            https://example.com",
                "            // inside multiline",
                "            /* inside multiline */",
                '            """',
                '        let ext1 = #"https://example.com " // ok"#',
                '        let ext2 = ##"has "# // ok"##',
                '        let ext_multi = #"""',
                "            // ok",
                '            """#',
                '        let interp = "val: \\(helper("https://a.b"))"',
                '        let ext_interp = #"val: \\#(helper("https://a.b"))"#',
                "        let re = #/https://example.com/#",
                "        return Text(u)",
                "    }",
                "    #Preview {",
                "        ContentView()",
                "    }",
                "    func sel() { _ = #selector(NSObject.description) }",
                "}",
                "",
            ]
        )
        self.assertEqual(self.scan(".swift", clean), [])

        bad = "\n".join(
            [
                "// line",
                "/* block",
                "/* nested */",
                "*/",
                'let a = "x \\(1 /* inside interp */)"',
                'let b = #"C:\\path\\"# // bare backslash does not escape quote',
                "",
            ]
        )
        self.assertEqual(self.scan(".swift", bad), [1, 2, 5, 6])

    def test_package_swift_tools_version_exemption(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            pkg = root / "Package.swift"

            pkg.write_text(
                "// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"Demo\")\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(pkg), [])

            pkg.write_text(
                "// swift-tools-version:6.2.1   \nimport PackageDescription\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(pkg), [])

            pkg.write_text(
                "// not a tools version\nimport PackageDescription\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(pkg), [1])

            pkg.write_text(
                "// swift-tools-version: 6.0 // extra\nimport PackageDescription\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(pkg), [1])

            pkg.write_text(
                "// swift-tools-version: 6.0\n// line 2 comment\nimport PackageDescription\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(pkg), [2])

            pkg.write_text(
                "\n// swift-tools-version: 6.0\nimport PackageDescription\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(pkg), [2])

            other = root / "Other.swift"
            other.write_text(
                "// swift-tools-version: 6.0\nimport Foundation\n",
                encoding="utf-8",
            )
            self.assertEqual(lint_no_comments.scan_file(other), [1])

    def test_ts_js_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                'const a = "https://example.com // /*";',
                "const b = 'https://example.com // /*';",
                "const c = `https://example.com",
                "// inside template",
                "/* inside template */`;",
                'const d = `url: ${fn("https://example.com")} // still template`;',
                "const r1 = /https?:\\/\\/example\\.com\\//g;",
                "const r2 = /[a/b]/;",
                "function f() { return /foo\\/bar/i; }",
                "const div = 10 / 2 / 5;",
                "",
            ]
        )
        for ext in (".ts", ".tsx", ".js", ".mjs"):
            with self.subTest(ext=ext):
                self.assertEqual(self.scan(ext, clean), [])

        bad = "\n".join(
            [
                "// single",
                "/* block */",
                "/* outer /* inner */ const ok = 1;",
                "const x = `a ${/* interp comment */ 1}`;",
                "const y = 10 / 2; // trailing",
                "",
            ]
        )
        for ext in (".ts", ".tsx", ".js", ".mjs"):
            with self.subTest(ext=ext):
                self.assertEqual(self.scan(ext, bad), [1, 2, 3, 4, 5])

    def test_kotlin_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                'val a = "https://example.com // /*"',
                "val esc = \"quote \\\" // ok\"",
                "val ch = '/'",
                "val ch2 = '\\''",
                'val raw = """',
                "    https://example.com",
                "    // inside raw",
                "    /* inside raw */",
                '    \\',
                '    """',
                'val interp = "x ${fn("https://example.com")}"',
                'val rawInterp = """${fn("https://a.b")}"""',
                "val div = 10 / 2 / 5",
                "",
            ]
        )
        for ext in (".kt", ".kts"):
            with self.subTest(ext=ext):
                self.assertEqual(self.scan(ext, clean), [])

        bad = "\n".join(
            [
                "// single",
                "/* outer /* inner */",
                'still comment "https://ignored"',
                "*/",
                'val x = "${/* bad */ 1}"',
                'val r = """trailing\\""" // after raw string',
                "",
            ]
        )
        for ext in (".kt", ".kts"):
            with self.subTest(ext=ext):
                self.assertEqual(self.scan(ext, bad), [1, 2, 5, 6])

    def test_css_detection_and_exemptions(self) -> None:
        clean = "\n".join(
            [
                ":root { --bg: #1a1a1a; --fg: #ffffff; }",
                "#header { background: url(https://example.com/a.png); }",
                '.a::before { content: "/* not a comment */"; }',
                ".b::before { content: '/* also not */'; }",
                '.c::before { content: "escaped \\" /* ok */"; }',
                "",
            ]
        )
        self.assertEqual(self.scan(".css", clean), [])

        bad = "\n".join(
            [
                "/* top comment */",
                "body { color: #1a1a1a; /* inline",
                "multiline */ }",
                "",
            ]
        )
        self.assertEqual(self.scan(".css", bad), [1, 2])

    def test_directory_filtering_and_extensionless_scripts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            scripts_dir = root / "scripts"
            scripts_dir.mkdir()
            exec_script = scripts_dir / "tool"
            exec_script.write_text("#!/usr/bin/env bash\necho ok # bad\n", encoding="utf-8")
            exec_script.chmod(exec_script.stat().st_mode | stat.S_IXUSR)

            non_exec_script = scripts_dir / "data"
            non_exec_script.write_text("# ignored because not executable\n", encoding="utf-8")

            other_bin = root / "bin"
            other_bin.mkdir()
            outside_exec = other_bin / "tool"
            outside_exec.write_text("#!/usr/bin/env bash\n# ignored outside scripts\n", encoding="utf-8")
            outside_exec.chmod(outside_exec.stat().st_mode | stat.S_IXUSR)

            for skipped in (
                ".git",
                "target",
                "node_modules",
                "dist",
                ".build",
                "DerivedData",
                ".gradle",
                "build",
                ".local-test",
                "generated",
                "crates/bindings/generated",
            ):
                d = root / skipped
                d.mkdir(parents=True, exist_ok=True)
                (d / "bad.rs").write_text("// skipped\n", encoding="utf-8")

            gen_file = root / "generated_helper.rs"
            gen_file.write_text("// not skipped\n", encoding="utf-8")

            (root / "README.md").write_text("<!-- ignored -->\n", encoding="utf-8")

            violations = lint_no_comments.lint_paths([str(root)], repo_root=root)
            reported = [(pathlib.Path(p).name, line) for p, line in violations]
            self.assertEqual(
                sorted(reported),
                sorted([("tool", 2), ("generated_helper.rs", 1)]),
            )

    def test_vendored_skills_exemption(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            upstream = root / ".agents/skills/upstream/tool.py"
            local = root / "scripts/skills/tool.py"
            for path in (upstream, local):
                path.parent.mkdir(parents=True)
                path.write_text("# sample\n", encoding="utf-8")

            self.assertEqual(
                lint_no_comments.lint_paths([], repo_root=root),
                [("scripts/skills/tool.py", 1)],
            )
            self.assertEqual(
                lint_no_comments.lint_paths(
                    [str(upstream.parent), str(upstream)], repo_root=root
                ),
                [],
            )

    def test_cli_exit_codes_and_output_format(self) -> None:
        script = SCRIPTS_DIR / "lint_no_comments.py"
        with tempfile.TemporaryDirectory() as tmp:
            bad_rs = pathlib.Path(tmp) / "bad.rs"
            bad_rs.write_text("fn main() {\n    // bad\n}\n", encoding="utf-8")
            good_rs = pathlib.Path(tmp) / "good.rs"
            good_rs.write_text(
                '#[derive(Debug)]\nstruct S;\nfn f() { let u = "https://example.com"; let _ = u; }\n',
                encoding="utf-8",
            )

            res_bad = subprocess.run(
                [sys.executable, str(script), str(bad_rs)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(res_bad.returncode, 0)
            self.assertEqual(res_bad.stdout.strip(), f"{bad_rs}:2: comment forbidden")

            res_good = subprocess.run(
                [sys.executable, str(script), str(good_rs)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res_good.returncode, 0)
            self.assertEqual(res_good.stdout, "")


if __name__ == "__main__":
    unittest.main()
