#!/usr/bin/env python3
import io
import os
import pathlib
import re
import sys
import tokenize

SKIP_DIRS = {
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
}
VENDORED_SKILLS = pathlib.Path(".agents", "skills")

EXTENSION_KIND = {
    ".py": "python",
    ".sh": "shell",
    ".rs": "rust",
    ".swift": "swift",
    ".ts": "js_ts",
    ".tsx": "js_ts",
    ".js": "js_ts",
    ".mjs": "js_ts",
    ".kt": "kotlin",
    ".kts": "kotlin",
    ".css": "css",
}

REGEX_PREFIX_KEYWORDS = {
    "await",
    "case",
    "default",
    "delete",
    "do",
    "else",
    "in",
    "instanceof",
    "new",
    "of",
    "return",
    "throw",
    "typeof",
    "void",
    "yield",
}

SWIFT_TOOLS_VERSION_RE = re.compile(r"^// swift-tools-version:\s*\d+\.\d+(?:\.\d+)?$")


def scan_python(text: str) -> list[int]:
    violations: list[int] = []
    try:
        tokens = tokenize.generate_tokens(io.StringIO(text).readline)
        for tok in tokens:
            if tok.type == tokenize.COMMENT:
                if tok.start == (1, 0) and tok.string.startswith("#!"):
                    continue
                violations.append(tok.start[0])
    except (tokenize.TokenError, IndentationError):
        pass
    return violations


def scan_shell(text: str) -> list[int]:
    violations: list[int] = []
    n = len(text)
    i = 0
    line = 1

    if text.startswith("#!/"):
        while i < n and text[i] != "\n":
            i += 1

    stack: list[list[object]] = [["code", 0, True]]

    while i < n:
        mode = stack[-1][0]
        ch = text[i]

        if mode == "dquote":
            if ch == '"':
                stack.pop()
                if stack[-1][0] == "code":
                    stack[-1][2] = False
                i += 1
            elif ch == "\\":
                if i + 1 < n:
                    if text[i + 1] == "\n":
                        line += 1
                    i += 2
                else:
                    i += 1
            elif text[i : i + 2] == "$(":
                stack.append(["code", 1, True])
                i += 2
            elif text[i : i + 2] == "${":
                stack.append(["brace", 0, False])
                i += 2
            else:
                if ch == "\n":
                    line += 1
                i += 1
            continue

        if mode == "brace":
            if ch == "}":
                stack.pop()
                if stack[-1][0] == "code":
                    stack[-1][2] = False
                i += 1
            elif ch == "{":
                stack.append(["brace", 0, False])
                i += 1
            elif ch == '"':
                stack.append(["dquote", 0, False])
                i += 1
            elif ch == "'":
                i += 1
                while i < n and text[i] != "'":
                    if text[i] == "\n":
                        line += 1
                    i += 1
                if i < n:
                    i += 1
            elif ch == "\\":
                if i + 1 < n:
                    if text[i + 1] == "\n":
                        line += 1
                    i += 2
                else:
                    i += 1
            elif text[i : i + 2] == "$(":
                stack.append(["code", 1, True])
                i += 2
            else:
                if ch == "\n":
                    line += 1
                i += 1
            continue

        word_start = bool(stack[-1][2])

        if ch == "\n":
            line += 1
            stack[-1][2] = True
            i += 1
        elif ch in (" ", "\t"):
            stack[-1][2] = True
            i += 1
        elif ch in (";", "&", "|", "<", ">"):
            stack[-1][2] = True
            i += 1
        elif ch == "(":
            if len(stack) > 1:
                stack[-1][1] = int(stack[-1][1]) + 1
            stack[-1][2] = True
            i += 1
        elif ch == ")":
            if len(stack) > 1:
                depth = int(stack[-1][1]) - 1
                if depth <= 0:
                    stack.pop()
                    if stack[-1][0] == "code":
                        stack[-1][2] = False
                else:
                    stack[-1][1] = depth
                    stack[-1][2] = True
            else:
                stack[-1][2] = True
            i += 1
        elif ch == "\\":
            if i + 1 < n:
                if text[i + 1] == "\n":
                    line += 1
                else:
                    stack[-1][2] = False
                i += 2
            else:
                i += 1
        elif text[i : i + 2] == "$'":
            i += 2
            while i < n:
                if text[i] == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                elif text[i] == "'":
                    i += 1
                    break
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            stack[-1][2] = False
        elif ch == "'":
            i += 1
            while i < n and text[i] != "'":
                if text[i] == "\n":
                    line += 1
                i += 1
            if i < n:
                i += 1
            stack[-1][2] = False
        elif ch == '"':
            stack.append(["dquote", 0, False])
            i += 1
        elif text[i : i + 2] == "${":
            stack.append(["brace", 0, False])
            i += 2
        elif text[i : i + 2] == "$(":
            stack.append(["code", 1, True])
            i += 2
        elif text[i : i + 2] == "$#":
            stack[-1][2] = False
            i += 2
        elif ch == "#":
            if word_start:
                violations.append(line)
                while i < n and text[i] != "\n":
                    i += 1
                stack[-1][2] = True
            else:
                stack[-1][2] = False
                i += 1
        else:
            stack[-1][2] = False
            i += 1

    return violations


def scan_rust(text: str) -> list[int]:
    violations: list[int] = []
    n = len(text)
    i = 0
    line = 1

    while i < n:
        ch = text[i]

        if ch == "\n":
            line += 1
            i += 1
            continue

        if text[i : i + 2] == "//":
            violations.append(line)
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue

        if text[i : i + 2] == "/*":
            violations.append(line)
            i += 2
            depth = 1
            while i < n and depth > 0:
                if text[i : i + 2] == "/*":
                    depth += 1
                    i += 2
                elif text[i : i + 2] == "*/":
                    depth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            continue

        at_ident_start = i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")

        if at_ident_start:
            prefix_len = 0
            if text[i : i + 2] in ("br", "cr"):
                prefix_len = 2
            elif ch == "r":
                prefix_len = 1

            if prefix_len > 0:
                k = i + prefix_len
                hashes = 0
                while k < n and text[k] == "#":
                    hashes += 1
                    k += 1
                if k < n and text[k] == '"':
                    i = k + 1
                    closing = '"' + "#" * hashes
                    while i < n:
                        if text[i : i + len(closing)] == closing:
                            i += len(closing)
                            break
                        if text[i] == "\n":
                            line += 1
                        i += 1
                    continue

            if text[i : i + 2] in ('b"', 'c"'):
                i += 1
                ch = '"'
            elif text[i : i + 2] == "b'":
                i += 2
                if i < n and text[i] == "\\":
                    i += 2
                while i < n and text[i] not in ("'", "\n"):
                    i += 1
                if i < n and text[i] == "'":
                    i += 1
                continue

        if ch == '"':
            i += 1
            while i < n:
                if text[i] == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                elif text[i] == '"':
                    i += 1
                    break
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            continue

        if ch == "'":
            if i + 1 < n and text[i + 1] == "\\":
                i += 2
                if i < n and text[i] != "\n":
                    i += 1
                while i < n and text[i] not in ("'", "\n"):
                    i += 1
                if i < n and text[i] == "'":
                    i += 1
                continue
            if i + 2 < n and text[i + 1] not in ("'", "\n") and text[i + 2] == "'":
                i += 3
                continue
            i += 1
            continue

        i += 1

    return violations


def swift_code(text: str) -> str:
    code = list(re.sub(r"[^\n]", " ", text))
    scan_swift(text, code=code)
    return "".join(code)


def scan_swift(
    text: str, *, allow_package_tools_version: bool = False, code: list[str] | None = None
) -> list[int]:
    violations: list[int] = []
    n = len(text)
    i = 0
    line = 1
    stack: list[tuple[str, int, bool, int]] = [("code", 0, False, 0)]

    if allow_package_tools_version:
        first_line, _, _ = text.partition("\n")
        if SWIFT_TOOLS_VERSION_RE.match(first_line.rstrip(" \t")):
            i = len(first_line)

    while i < n:
        kind, hashes, multiline, depth = stack[-1]

        if kind == "string":
            if multiline:
                close_len = 3 + hashes
                if text[i : i + 3] == '"""' and text[i + 3 : i + close_len] == "#" * hashes:
                    i += close_len
                    stack.pop()
                    continue
            else:
                close_len = 1 + hashes
                if text[i] == '"' and text[i + 1 : i + close_len] == "#" * hashes:
                    i += close_len
                    stack.pop()
                    continue

            if text[i] == "\\" and text[i + 1 : i + 1 + hashes] == "#" * hashes:
                after = i + 1 + hashes
                if after < n and text[after] == "(":
                    if code is not None:
                        code[after] = "("
                    i = after + 1
                    stack.append(("code", 0, False, 1))
                    continue
                if after < n:
                    if text[after] == "\n":
                        line += 1
                    i = after + 1
                    continue
                i = after
                continue

            if text[i] == "\n":
                line += 1
                i += 1
                if not multiline:
                    stack.pop()
                continue

            i += 1
            continue

        ch = text[i]

        if ch == "\n":
            line += 1
            i += 1
            continue

        if text[i : i + 2] == "//":
            violations.append(line)
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue

        if text[i : i + 2] == "/*":
            violations.append(line)
            i += 2
            cdepth = 1
            while i < n and cdepth > 0:
                if text[i : i + 2] == "/*":
                    cdepth += 1
                    i += 2
                elif text[i : i + 2] == "*/":
                    cdepth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            continue

        if code is not None:
            code[i] = ch

        if ch == "(":
            if len(stack) > 1:
                stack[-1] = ("code", 0, False, depth + 1)
            i += 1
            continue

        if ch == ")":
            if len(stack) > 1:
                if depth <= 1:
                    stack.pop()
                else:
                    stack[-1] = ("code", 0, False, depth - 1)
            i += 1
            continue

        if ch == "#":
            k = i
            hcount = 0
            while k < n and text[k] == "#":
                hcount += 1
                k += 1
            if text[k : k + 3] == '"""':
                i = k + 3
                stack.append(("string", hcount, True, 0))
                continue
            if k < n and text[k] == '"':
                i = k + 1
                stack.append(("string", hcount, False, 0))
                continue
            if k < n and text[k] == "/":
                i = k + 1
                closing = "/" + "#" * hcount
                while i < n:
                    if text[i] == "\\":
                        if i + 1 < n:
                            if text[i + 1] == "\n":
                                line += 1
                            i += 2
                        else:
                            i += 1
                    elif text[i : i + len(closing)] == closing:
                        i += len(closing)
                        break
                    else:
                        if text[i] == "\n":
                            line += 1
                        i += 1
                continue
            i = k
            continue

        if text[i : i + 3] == '"""':
            i += 3
            stack.append(("string", 0, True, 0))
            continue

        if ch == '"':
            i += 1
            stack.append(("string", 0, False, 0))
            continue

        i += 1

    return violations


def scan_ts_js_or_kotlin(text: str, is_kotlin: bool) -> list[int]:
    violations: list[int] = []
    n = len(text)
    i = 0
    line = 1
    stack: list[list[object]] = [["code", 0, True]]

    while i < n:
        mode = stack[-1][0]

        if mode in ("template", "kstring", "kraw"):
            ch = text[i]
            if mode == "template":
                if ch == "`":
                    stack.pop()
                    stack[-1][2] = False
                    i += 1
                    continue
                if ch == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                    continue
                if text[i : i + 2] == "${":
                    stack.append(["code", 1, True])
                    i += 2
                    continue
            elif mode == "kstring":
                if ch == '"':
                    stack.pop()
                    stack[-1][2] = False
                    i += 1
                    continue
                if ch == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                    continue
                if text[i : i + 2] == "${":
                    stack.append(["code", 1, True])
                    i += 2
                    continue
                if ch == "\n":
                    line += 1
                    stack.pop()
                    stack[-1][2] = False
                    i += 1
                    continue
            else:
                if text[i : i + 3] == '"""':
                    i += 3
                    while i < n and text[i] == '"':
                        i += 1
                    stack.pop()
                    stack[-1][2] = False
                    continue
                if text[i : i + 2] == "${":
                    stack.append(["code", 1, True])
                    i += 2
                    continue

            if ch == "\n":
                line += 1
            i += 1
            continue

        ch = text[i]

        if ch == "\n":
            line += 1
            i += 1
            continue

        if ch in (" ", "\t"):
            i += 1
            continue

        if text[i : i + 2] == "//":
            violations.append(line)
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue

        if text[i : i + 2] == "/*":
            violations.append(line)
            i += 2
            cdepth = 1
            while i < n and cdepth > 0:
                if is_kotlin and text[i : i + 2] == "/*":
                    cdepth += 1
                    i += 2
                elif text[i : i + 2] == "*/":
                    cdepth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            continue

        if ch == "{":
            if len(stack) > 1:
                stack[-1][1] = int(stack[-1][1]) + 1
            stack[-1][2] = True
            i += 1
            continue

        if ch == "}":
            if len(stack) > 1:
                depth = int(stack[-1][1]) - 1
                if depth <= 0:
                    stack.pop()
                    i += 1
                    continue
                stack[-1][1] = depth
            stack[-1][2] = True
            i += 1
            continue

        if ch == "/":
            can_regex = not is_kotlin and bool(stack[-1][2])
            if can_regex:
                j = i + 1
                in_class = False
                closed = False
                while j < n:
                    rc = text[j]
                    if rc == "\n":
                        break
                    if rc == "\\":
                        j += 2
                        continue
                    if rc == "[":
                        in_class = True
                        j += 1
                        continue
                    if rc == "]":
                        in_class = False
                        j += 1
                        continue
                    if rc == "/" and not in_class:
                        j += 1
                        closed = True
                        break
                    j += 1
                if closed:
                    while j < n and text[j].isalpha():
                        j += 1
                    i = j
                    stack[-1][2] = False
                    continue
            stack[-1][2] = True
            i += 1
            continue

        if is_kotlin and text[i : i + 3] == '"""':
            i += 3
            stack.append(["kraw", 0, False])
            continue

        if ch == '"':
            if is_kotlin:
                i += 1
                stack.append(["kstring", 0, False])
                continue
            i += 1
            while i < n:
                if text[i] == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                elif text[i] == '"':
                    i += 1
                    break
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            stack[-1][2] = False
            continue

        if ch == "'":
            i += 1
            while i < n:
                if text[i] == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                elif text[i] == "'":
                    i += 1
                    break
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            stack[-1][2] = False
            continue

        if ch == "`":
            if is_kotlin:
                i += 1
                while i < n and text[i] not in ("`", "\n"):
                    i += 1
                if i < n and text[i] == "`":
                    i += 1
                stack[-1][2] = False
                continue
            i += 1
            stack.append(["template", 0, False])
            continue

        if ch.isalpha() or ch in ("_", "$"):
            j = i + 1
            while j < n and (text[j].isalnum() or text[j] in ("_", "$")):
                j += 1
            word = text[i:j]
            stack[-1][2] = word in REGEX_PREFIX_KEYWORDS
            i = j
            continue

        if ch.isdigit():
            j = i + 1
            while j < n and (text[j].isalnum() or text[j] in ("_", ".")):
                j += 1
            stack[-1][2] = False
            i = j
            continue

        if text[i : i + 2] in ("++", "--"):
            stack[-1][2] = False
            i += 2
            continue

        if ch in (")", "]", "."):
            stack[-1][2] = False
            i += 1
            continue

        stack[-1][2] = True
        i += 1

    return violations


def scan_css(text: str) -> list[int]:
    violations: list[int] = []
    n = len(text)
    i = 0
    line = 1

    while i < n:
        ch = text[i]

        if ch == "\n":
            line += 1
            i += 1
            continue

        if text[i : i + 2] == "/*":
            violations.append(line)
            i += 2
            while i < n:
                if text[i : i + 2] == "*/":
                    i += 2
                    break
                if text[i] == "\n":
                    line += 1
                i += 1
            continue

        if ch in ('"', "'"):
            quote = ch
            i += 1
            while i < n:
                if text[i] == "\\":
                    if i + 1 < n:
                        if text[i + 1] == "\n":
                            line += 1
                        i += 2
                    else:
                        i += 1
                elif text[i] == quote:
                    i += 1
                    break
                else:
                    if text[i] == "\n":
                        line += 1
                    i += 1
            continue

        i += 1

    return violations


def scan_text(
    text: str, kind: str, *, allow_package_tools_version: bool = False
) -> list[int]:
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    if kind == "python":
        return scan_python(normalized)
    if kind == "shell":
        return scan_shell(normalized)
    if kind == "rust":
        return scan_rust(normalized)
    if kind == "swift":
        return scan_swift(
            normalized, allow_package_tools_version=allow_package_tools_version
        )
    if kind == "js_ts":
        return scan_ts_js_or_kotlin(normalized, is_kotlin=False)
    if kind == "kotlin":
        return scan_ts_js_or_kotlin(normalized, is_kotlin=True)
    if kind == "css":
        return scan_css(normalized)
    raise ValueError(f"unsupported language kind: {kind}")


def is_scripts_executable(path: pathlib.Path) -> bool:
    if path.suffix != "" or path.name.startswith("."):
        return False
    in_scripts = "scripts" in path.parts[:-1] or "scripts" in path.resolve().parts[:-1]
    if not in_scripts:
        return False
    return path.is_file() and os.access(path, os.X_OK)


def classify_path(path: pathlib.Path) -> str | None:
    kind = EXTENSION_KIND.get(path.suffix)
    if kind is not None:
        return kind
    if is_scripts_executable(path):
        return "shell"
    return None


def scan_file(path: pathlib.Path) -> list[int]:
    kind = classify_path(path)
    if kind is None:
        return []
    text = path.read_text(encoding="utf-8")
    return scan_text(
        text,
        kind,
        allow_package_tools_version=(path.name == "Package.swift"),
    )


def is_skipped_path(path: pathlib.Path, root: pathlib.Path | None) -> bool:
    if root is not None:
        try:
            rel = path.resolve().relative_to(root.resolve())
            return VENDORED_SKILLS in rel.parents or any(
                part in SKIP_DIRS for part in rel.parts[:-1]
            )
        except ValueError:
            pass
    if not path.is_absolute():
        return any(part in SKIP_DIRS for part in path.parts[:-1])
    return "generated" in path.parts[:-1]


def collect_targets(
    raw_args: list[str], repo_root: pathlib.Path
) -> list[tuple[pathlib.Path, str]]:
    targets: list[tuple[pathlib.Path, str]] = []
    vendored_skills = repo_root.resolve() / VENDORED_SKILLS
    if not raw_args:
        roots = [(repo_root, True)]
    else:
        roots = [(pathlib.Path(arg), False) for arg in raw_args]

    for entry, use_rel_display in roots:
        if entry.is_dir():
            resolved_entry = entry.resolve()
            if entry.name in SKIP_DIRS or resolved_entry.is_relative_to(vendored_skills):
                continue
            for dirpath, dirnames, filenames in os.walk(entry):
                base = pathlib.Path(dirpath)
                resolved_base = resolved_entry / base.relative_to(entry)
                dirnames[:] = sorted(
                    d for d in dirnames
                    if d not in SKIP_DIRS and resolved_base / d != vendored_skills
                )
                for fname in sorted(filenames):
                    fpath = base / fname
                    if classify_path(fpath) is None:
                        continue
                    if use_rel_display:
                        display = fpath.relative_to(repo_root).as_posix()
                    else:
                        display = str(fpath)
                    targets.append((fpath, display))
        elif entry.is_file():
            if is_skipped_path(entry, repo_root):
                continue
            if classify_path(entry) is not None:
                targets.append((entry, str(entry)))

    return targets


def lint_paths(
    raw_args: list[str], repo_root: pathlib.Path | None = None
) -> list[tuple[str, int]]:
    if repo_root is None:
        repo_root = pathlib.Path(__file__).resolve().parent.parent
    violations: list[tuple[str, int]] = []
    for fpath, display in collect_targets(raw_args, repo_root):
        for line in scan_file(fpath):
            violations.append((display, line))
    return violations


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    violations = lint_paths(args)
    for display, line in violations:
        print(f"{display}:{line}: comment forbidden")
    return 1 if violations else 0


if __name__ == "__main__":
    raise SystemExit(main())
