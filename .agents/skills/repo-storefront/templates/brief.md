# Storefront brief (shared by all repos in this run)

Goal: make each GitHub repository readable to a stranger who lands on it.
<!-- If a repo already set the standard, name it here: "Read <owner>/<repo>'s README top, SECURITY.md, CONTRIBUTING.md and .github/ISSUE_TEMPLATE/ with `gh api` as the model; do not edit that repo." -->

Clones are in `<scratchpad>/repos/<repo>`. Your per-repo notes (decisions, owner, minimum OS, badges, Chinese or not) are in `<scratchpad>/notes/<repo>.md`. For each repo you are given:

1. `git switch -c storefront` from an up-to-date default branch.
2. Read the README, CLAUDE.md / AGENTS.md if present, the project file or package manifest, and enough source to state facts correctly: minimum OS, what it reads and writes, what goes online, what privileges or keys it needs. Every claim you write must be checked in the repo. Do not invent features.
3. README.md, top of file, in this order:
   - `# Name`
   - Badges, one per line: CI only for workflows that exist in `.github/workflows/`; release (see the notes for the exact badge); platform with the real minimum from the project, like `![macOS 15+](https://img.shields.io/badge/macOS-15%2B-lightgrey)`; license with the repo's real license, like `[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)`.
   - A line containing exactly `<!-- banner -->` (the maintainer inserts the banner later). Omit it if the notes say there is no banner.
   - One or two sentences saying what it is, in concrete facts.
   - A line containing exactly `<!-- screenshots -->` where screenshots go, unless the notes say none. Keep existing images where they are.
   - `## Status`: who it is for, maturity (alpha / in progress / used daily by its author), what someone needs to run it (hardware, OS, keys, accounts, signing), interface language if not English, and how releases work (if the repo has no releases, say builds come from source; follow the notes on whether a release is planned).
   - `## How it is built` only if CLAUDE.md or AGENTS.md exists: describe briefly what that file really says about how the code is written (agents, issues as specs, PRs, reviews, checks). Say nothing it does not say. Link CONTRIBUTING.md and SECURITY.md here, or in a short line under Status if there is no such section.
   - Then the existing content, tightened where it is thin. If the README lacks what a user needs (what it does, install, permissions it asks for, privacy, uninstall), add those sections from facts in the code. Keep developer sections, below the user sections.
4. SECURITY.md: why security matters for this project (privileges, data it touches, network, keys); how to report privately via **Security → Report a vulnerability** with the direct link `https://github.com/<owner>/<repo>/security/advisories/new` and what to include; "You will get an answer within a week. Fixes land on `main`; there are no maintained release branches." (adjust to the default branch); short In scope / Out of scope lists specific to the project. Never describe a known weakness or a boundary detail that would help an attacker.
5. CONTRIBUTING.md: personal project, bug reports and fixes welcome; Issues (bugs → the form, security → SECURITY.md, ideas → discuss first, the project stays small); how the project is developed, from CLAUDE.md / AGENTS.md if present, including the checks and commands that must pass as stated there; Pull requests (or, if the notes say the repo has pull requests turned off, how to send a fix instead).
6. `.github/ISSUE_TEMPLATE/bug_report.yml` (What happens, How to reproduce, What you expected, Version (the release or commit), OS version where relevant, a dropdown for the part of the project if it has distinct parts, Suggested fix optional) and `.github/ISSUE_TEMPLATE/config.yml` with `blank_issues_enabled: true` and a contact link "Report a security problem" to the advisories URL. Validate: `uv run --with pyyaml python3 -c 'import yaml,sys;[yaml.safe_load(open(f)) for f in sys.argv[1:]]' .github/ISSUE_TEMPLATE/*.yml`.
7. If a PR template exists with maintainer-only fields, add one line saying external contributors can skip them.
8. Commit on `storefront` following the repo's own commit convention (check CLAUDE.md / AGENTS.md / recent `git log`; some require lowercase Conventional Commits). Where there is none, plain imperative messages ("Add security policy and contribution guide", "Rewrite the README for new visitors"). No attribution trailers. Use the repo's existing git identity; do not change git config. Do NOT push, open PRs or change GitHub settings.

Copy rules: English, concrete facts, no slogans, no "simply", "seamlessly", "powerful", "blazing", no exclamation marks, no emoji. Short sentences. Name settings and UI elements exactly as the app shows them (check the source and string catalogs); if the UI is not in English, give the original name followed by an English translation in parentheses.

Non-English READMEs (the notes say which): `git mv README.md README.<lang>.md` (e.g. `README.zh-CN.md`), then write a new English README.md that covers the same facts plus the sections above. Under the title line add `English | [简体中文](README.zh-CN.md)` in README.md and `[English](README.md) | 简体中文` in README.zh-CN.md. In the translated file, add the equivalents of the new Status / How it is built paragraphs so both say the same things; keep the original wording otherwise and its typographic style.

Do not build or launch GUI apps, do not run simulators, and do not stop any process you did not start. Fast unit tests or linters that need no simulator are fine.

Report back per repo: the commits (`git log --oneline <default>..storefront`), the factual claims you were unsure about, the minimum OS / requirements you found, and 4–6 suggested GitHub topics.
