#!/usr/bin/env python3
import argparse
import os
import pathlib
import re
import sys
from dataclasses import dataclass

from lint_no_comments import SKIP_DIRS, swift_code


@dataclass(frozen=True)
class Rule:
    id: str
    pattern: re.Pattern[str]
    paths: tuple[str, ...]
    excludes: tuple[str, ...]
    message: str
    call_arg_index: int = 0
    call_arg_token: str | None = None
    required_chain_member: str | None = None


SWIFT_TEST_TARGETS = ("apple/*Tests/**", "apple/Packages/*/Tests/**")

IOS_LAYOUT = Rule(
    id="ios-layout-literal",
    pattern=re.compile(
        r"\s*(?:(\w+)\s*:\s*)?"
        r"((?:[+-]\s*)?(?:"
        r"0x[\da-fA-F_]+(?:\.[\da-fA-F_]+)?(?:[pP][+-]?[\d_]+)?"
        r"|0[bo][\d_]+"
        r"|(?:\d[\d_]*(?:\.[\d_]+)?|\.\d[\d_]*)(?:[eE][+-]?[\d_]+)?"
        r"))\s*"
    ),
    paths=("apple/RealCoffeeiOS/Views/**/*.swift",),
    excludes=("**/Tests/**", "**/*Tests.swift"),
    message="",
)

RULES: tuple[Rule, ...] = (
    IOS_LAYOUT,
    Rule(
        id="native-oneshot",
        pattern=re.compile(r"\bsendNativeMessage\b"),
        paths=("extension/src/**",),
        excludes=(),
        message="one-shot sendNativeMessage is banned; use the long-lived native port",
    ),
    Rule(
        id="tab-send-frame",
        pattern=re.compile(r"\btabs\.sendMessage\("),
        paths=("extension/src/**",),
        excludes=(),
        message="chrome.tabs.sendMessage must pass frameId in its options argument",
        call_arg_index=2,
        call_arg_token="frameId",
    ),
    Rule(
        id="secure-field-roman",
        pattern=re.compile(r"\bSecureField\("),
        paths=("apple/RealCoffeeApp/**/*.swift",),
        excludes=(),
        message="every SecureField in the macOS app must apply .romanOnlyInput()",
        required_chain_member="romanOnlyInput",
    ),
    Rule(
        id="honest-uv",
        pattern=re.compile(r"userVerified:\s*true"),
        paths=("apple/**/*.swift",),
        excludes=SWIFT_TEST_TARGETS,
        message="userVerified must come from a real verification, never a literal true",
    ),
    Rule(
        id="ext-console",
        pattern=re.compile(r"\bconsole\.\w+\s*\("),
        paths=("extension/src/**",),
        excludes=(),
        message="console output is banned in extension sources",
    ),
    Rule(
        id="swift-stdout",
        pattern=re.compile(r"(?<![\w.])(?:print|debugPrint|dump|NSLog|os_log)\s*\("),
        paths=("apple/**/*.swift",),
        excludes=SWIFT_TEST_TARGETS,
        message="stdout and system logging are banned in non-test Swift",
    ),
    Rule(
        id="rust-stdout",
        pattern=re.compile(r"\b(?:print|println|eprint|eprintln|dbg)!"),
        paths=("crates/rc-core/**", "crates/rc-ffi/**", "crates/rc-wasm/**"),
        excludes=("crates/*/tests/**",),
        message="stdout and stderr macros are banned in rc-core, rc-ffi and rc-wasm",
    ),
)


def glob_to_regex(glob: str) -> re.Pattern[str]:
    out: list[str] = []
    i = 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif glob.startswith("**", i):
            out.append(".*")
            i += 2
        elif glob[i] == "*":
            out.append("[^/]*")
            i += 1
        else:
            out.append(re.escape(glob[i]))
            i += 1
    return re.compile("".join(out) + r"\Z")


def matches(rel: str, globs: tuple[str, ...]) -> bool:
    return any(glob_to_regex(g).match(rel) for g in globs)


def skip_string(text: str, i: int) -> int:
    quote = text[i]
    i += 1
    while i < len(text):
        ch = text[i]
        if ch == "\\":
            i += 2
        elif ch == quote:
            return i + 1
        elif quote == "`" and text.startswith("${", i):
            i = skip_braces(text, i + 2)
        else:
            i += 1
    return i


def skip_braces(text: str, i: int) -> int:
    depth = 1
    while i < len(text):
        ch = text[i]
        if ch in "'\"`":
            i = skip_string(text, i)
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return i


def quoted_key(text: str, start: int, end: int, before: str) -> str | None:
    if text[start] == "`":
        return None
    name = text[start + 1 : end - 1]
    if not re.fullmatch(r"\w+", name):
        return None
    if not re.search(r"[{,]\s*\Z", before):
        return None
    if not re.match(r"\s*:", text[end:]):
        return None
    return name


def call_arguments(text: str, open_paren: int) -> list[str]:
    args: list[str] = [""]
    depth = 0
    i = open_paren
    while i < len(text):
        ch = text[i]
        if ch in "'\"`":
            end = skip_string(text, i)
            args[-1] += quoted_key(text, i, end, args[-1]) or '""'
            i = end
            continue
        if ch in "([{":
            depth += 1
            if depth > 1:
                args[-1] += ch
        elif ch in ")]}":
            depth -= 1
            if depth == 0:
                break
            args[-1] += ch
        elif ch == "," and depth == 1:
            args.append("")
        else:
            args[-1] += ch
        i += 1
    if not args[-1].strip():
        args.pop()
    return args


def call_end(text: str, open_paren: int) -> int:
    depth = 0
    i = open_paren
    while i < len(text):
        ch = text[i]
        if ch == '"':
            i = skip_string(text, i)
            continue
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return i


CHAIN_MEMBER = re.compile(r"\s*\.(\w+)")
TRAILING_CLOSURE = re.compile(r"[ \t]*\{")


def chain_members(text: str, open_paren: int) -> list[str]:
    members: list[str] = []
    i = call_end(text, open_paren)
    while True:
        m = CHAIN_MEMBER.match(text, i)
        if m is None:
            return members
        members.append(m.group(1))
        i = m.end()
        if i < len(text) and text[i] == "(":
            i = call_end(text, i)
        trailing = TRAILING_CLOSURE.match(text, i)
        if trailing is not None:
            i = call_end(text, trailing.end() - 1)


SWIFT_DELIMITERS = re.compile(
    r"(?:\b(padding|cornerRadius|EdgeInsets|init)"
    r"|(?:\b(?:Font|return)|(?<![\w)\]\s]))\s*\.\s*(system))\s*\("
    r"|[()\[\]{},]"
)


def is_layout_argument(callee: str | None, label: str | None) -> bool:
    if label in ("spacing", "cornerRadius"):
        return True
    if callee in ("padding", "cornerRadius"):
        return label is None
    if callee == "system":
        return label == "size"
    return callee == "paddingInsets" and label in ("top", "leading", "bottom", "trailing")


def ios_layout_lines(text: str) -> list[int]:
    code = swift_code(text)
    lines: set[int] = set()
    stack: list[tuple[str, str | None, int]] = []
    for token in SWIFT_DELIMITERS.finditer(code):
        delimiter = token[0][-1]
        if delimiter in "([{":
            callee = token[1] or token[2]
            if callee in ("EdgeInsets", "init") and stack and stack[-1][1] == "padding":
                callee = "paddingInsets"
            stack.append((delimiter, callee, token.end()))
            continue
        if not stack:
            continue
        opening, callee, start = stack.pop()
        if delimiter == ",":
            stack.append((opening, callee, token.end()))
        if opening != "(":
            continue
        literal = IOS_LAYOUT.pattern.fullmatch(code, start, token.start())
        if literal and is_layout_argument(callee, literal[1]):
            lines.add(code.count("\n", 0, literal.start(2)) + 1)
    return sorted(lines)


def scan_text(rule: Rule, text: str) -> list[int]:
    if rule is IOS_LAYOUT:
        return ios_layout_lines(text)
    lines: list[int] = []
    for match in rule.pattern.finditer(text):
        if rule.required_chain_member is not None:
            if rule.required_chain_member in chain_members(text, match.end() - 1):
                continue
        if rule.call_arg_token is not None:
            args = call_arguments(text, match.end() - 1)
            if len(args) > rule.call_arg_index and re.search(
                rf"\b{re.escape(rule.call_arg_token)}\b", args[rule.call_arg_index]
            ):
                continue
        lines.append(text.count("\n", 0, match.start()) + 1)
    return lines


def iter_files(root: pathlib.Path):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            path = pathlib.Path(dirpath) / name
            yield path.relative_to(root).as_posix(), path


def lint_root(root: pathlib.Path) -> list[tuple[str, int, str]]:
    violations: list[tuple[str, int, str]] = []
    for rel, path in iter_files(root):
        applicable = [
            rule
            for rule in RULES
            if matches(rel, rule.paths) and not matches(rel, rule.excludes)
        ]
        if not applicable:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for rule in applicable:
            for line in scan_text(rule, text):
                violations.append((rel, line, rule.id))
    return sorted(violations)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=".")
    args = parser.parse_args(sys.argv[1:] if argv is None else argv)
    messages = {rule.id: rule.message for rule in RULES}
    violations = lint_root(pathlib.Path(args.root))
    for rel, line, rule_id in violations:
        print(f"{rel}:{line}: {rule_id} {messages[rule_id]}".rstrip())
    return 1 if violations else 0


if __name__ == "__main__":
    raise SystemExit(main())
