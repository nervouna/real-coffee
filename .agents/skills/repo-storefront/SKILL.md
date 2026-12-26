---
name: repo-storefront
description: Make public GitHub repositories presentable to strangers ("storefront"). Audit each repo's community files and settings, propose a per-repo plan, then on approval rewrite the README top (badges, banner, screenshots, Status), add SECURITY.md, CONTRIBUTING.md and issue forms, take screenshots without taking over the screen and frame window shots on a soft background, generate social preview banners on request, set topics, homepage and private vulnerability reporting, and deliver one PR per repo, then merges and releases once approved. Use when the user says 装修门面、仓库门面、外貌焦虑、让仓库好看点、README 门面、社交预览图, "polish the repo", "make the repo presentable", "storefront", or asks to tidy several public repos for visitors. Not for code changes or for writing a single README section on request.
---

# repo-storefront: make public repos presentable

A stranger landing on a repo should learn in one screen what it is, whether it is for them, what it takes to run, how to report a bug or a vulnerability, and whether it is maintained. This skill does that for one repo or many, in a fixed order: **audit → propose → act on approval → deliver**. Nothing outward-facing happens before the user approves it (Consent points).

Scripts are in the `bin/` folder next to this file; `$SF` below stands for that folder's path, quoted, since it may contain spaces. Templates are in `templates/` next to it.

## 1. Audit

List the candidates, then audit each with `gh api` (`R=<owner>/<repo>`):

```bash
gh repo list <owner> --visibility public --no-archived --source --limit 100 \
  --json name,description,homepageUrl,repositoryTopics,primaryLanguage,pushedAt
gh api repos/$R --jq '{description, homepage, topics, default_branch, has_issues, has_pull_requests,
  allow_merge_commit, allow_squash_merge, allow_rebase_merge}'
gh api repos/$R/community/profile --jq '{health_percentage, files: (.files|map_values(. != null))}'
gh api repos/$R/private-vulnerability-reporting --jq .enabled
gh api repos/$R/license --jq .license.spdx_id                         # 404: no license
gh api repos/$R/releases --jq '.[] | [.tag_name, .prerelease, .draft] | @tsv'
gh api repos/$R/actions/workflows --jq '.workflows[] | [.name, .path, .state] | @tsv'
gh api repos/$R/readme -H "Accept: application/vnd.github.raw" | grep -nE '!\[|<img|shields.io' # images, badges
gh api repos/$R/contents/.github --jq '.[].name'                      # ISSUE_TEMPLATE, PR template, workflows
gh api repos/$R/contents/.github/ISSUE_TEMPLATE --jq '.[].name'
gh api repos/$R/contents/SECURITY.md --jq .name                        # also CONTRIBUTING.md, CLAUDE.md, AGENTS.md
```

- The community profile does not count issue *forms* (`.yml`) as issue templates; check the directory itself.
- Also note per repo: the README's language, the minimum OS and the app's own version (from the project file or manifest, read later in the clone), and where the app icon lives.

Present one table, one row per repo, columns: SECURITY, vuln reporting, CONTRIBUTING, issue forms, PR template, topics, homepage, license, releases, CI workflows, README images, README language. Then list the decisions that are the user's, per repo where they differ:

- [ ] Social preview / banner images: generate or not (costs image-generation quota)
- [ ] README language: keep, or English README.md plus the original as `README.<lang>.md`
- [ ] Missing LICENSE: which license, or leave it (never pick one silently)
- [ ] Releases: none, or a source-only first release after merge, and its tag
- [ ] Screenshots: which repos, and any that need the user's screen (Screenshots)
- [ ] Topics and homepage: proposed values
- [ ] Repos to skip

Wait for answers. Write each repo's decisions into `<scratchpad>/notes/<repo>.md`; they feed the subagents and the release notes.

## 2. Clone

Clone into the scratchpad over HTTPS with `gh` as the credential helper, so pushes work without SSH keys or a working SSH route:

```bash
git clone -c credential.helper= -c credential.helper='!gh auth git-credential' https://github.com/$R.git <scratchpad>/repos/<repo>
```

`clone -c` writes the helper into the clone's config, so later pushes use it too.

Read each repo's CLAUDE.md / AGENTS.md and recent `git log --oneline -20` for its commit convention (some require lowercase Conventional Commits, e.g. `docs: add security policy`) and branch rules, and note it for that repo.

## 3. Text: README, SECURITY, CONTRIBUTING, issue forms

Text work for several repos can go to general-purpose subagents in parallel: copy `templates/brief.md` to `<scratchpad>/brief.md`, fill its header, and give each subagent the brief, its repo list and its notes files. They commit locally on a `storefront` branch and never push. One subagent per 2–4 repos works well. Review every diff yourself afterwards; check the claims they flag as unsure.

### README top, in this order

- [ ] `# Name`, then for non-English originals the switch line: `English | [简体中文](README.zh-CN.md)` (and `[English](README.md) | 简体中文` in the other file)
- [ ] Badges, one per line:
  - CI: only for workflows that exist, `[![CI](https://github.com/$R/actions/workflows/<file>.yml/badge.svg)](https://github.com/$R/actions/workflows/<file>.yml)`
  - Release: `[![Release](https://img.shields.io/github/v/release/$R)](https://github.com/$R/releases/latest)`; when only prereleases exist, `https://img.shields.io/github/v/release/$R?include_prereleases` linking to `https://github.com/$R/releases` (`/latest` skips prereleases and 404s). No release badge when none is planned.
  - Platform with the real minimum: `![macOS 15+](https://img.shields.io/badge/macOS-15%2B-lightgrey)`
  - License, the real one: `[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)`
- [ ] Banner `![Name](docs/images/banner.jpg)` if one was agreed
- [ ] One or two factual sentences: what it is, on what platform, what it touches
- [ ] Screenshots (a table for several phone shots, one wide image for a desktop app or terminal; framed window shots as `<img src="docs/images/<name>.png" width="<README width>" alt="…">`, Framing window captures)
- [ ] `## Status`: who it is for; maturity (alpha / in progress / used daily by its author); what it takes to run (hardware, OS, keys, accounts, signing); interface language if not English; how releases work (source only, prebuilt, none yet). Links to CONTRIBUTING.md and SECURITY.md.
- [ ] `## How it is built` only when CLAUDE.md / AGENTS.md exists, saying only what that file says
- [ ] Then the user sections (what it does, install, permissions, privacy, uninstall), then developer sections

Rules:

- Every claim checked in the code: minimum OS from the project file, what goes online from the network calls, UI names from the string catalogs. Name UI elements as the app shows them; for a non-English UI, the original followed by a translation in parentheses.
- Both language versions state the same facts.
- No slogans, no "simply / seamlessly / powerful", no exclamation marks, no emoji.

### SECURITY.md

- [ ] Why security matters for this project: privileges, data it reads, network, keys it holds
- [ ] Private report via **Security → Report a vulnerability**, direct link `https://github.com/$R/security/advisories/new`, and what to include (steps, OS, release or commit)
- [ ] Response time ("an answer within a week") and where fixes land (default branch, no maintained release branches)
- [ ] In scope / Out of scope lists specific to the project
- [ ] Never describe a known weakness or a boundary detail that helps an attacker

### CONTRIBUTING.md

- [ ] Personal project; bug reports and fixes welcome; ideas discussed first
- [ ] How it is developed and which checks must pass, taken from the repo's own CLAUDE.md / AGENTS.md and CI
- [ ] Commit convention, if the repo has one
- [ ] Pull requests, or how to send a fix when PRs are turned off (Delivery)

### Issue forms and PR template

- [ ] `.github/ISSUE_TEMPLATE/bug_report.yml`: What happens, How to reproduce, What you expected, Version (release or commit), OS version where relevant, a dropdown for distinct parts, Suggested fix (optional)
- [ ] `.github/ISSUE_TEMPLATE/config.yml`: `blank_issues_enabled: true` and a contact link "Report a security problem" to the advisories URL
- [ ] Validate: `uv run --with pyyaml python3 -c 'import yaml,sys;[yaml.safe_load(open(f)) for f in sys.argv[1:]]' .github/ISSUE_TEMPLATE/*.yml`
- [ ] An existing PR template with maintainer-only fields gets one line saying external contributors can skip them

## 4. Screenshots

Taken in the main session, never by subagents. Never take over the user's screen without asking. Save raw shots under `<scratchpad>/shots/<repo>/`, then resize into `docs/images/` (phone shots ~600 px wide as JPEG; desktop and terminal PNG up to ~1600–2000 px). Window captures are framed instead of resized (Framing window captures).

### iOS apps (simulator)

If the machine queues simulator runs with the `simq` skill, run the whole sequence inside one `simq run`, in the background; otherwise boot the device yourself and run the same steps against its UDID:

```bash
simq run --device "$UDID" -- bash -c '
  xcrun simctl status_bar "$SIMQ_DEVICE" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3
  xcrun simctl install "$SIMQ_DEVICE" <path/to/App.app>
  xcrun simctl privacy "$SIMQ_DEVICE" grant calendar <bundle-id>      # whatever the app needs
  xcrun simctl launch "$SIMQ_DEVICE" <bundle-id> <demo-data launch arg>
  sleep 6; xcrun simctl io "$SIMQ_DEVICE" screenshot <shots>/<name>.png
  touch <shots>/READY
  while [ ! -f <shots>/DONE ]; do sleep 5; done                      # hold the device for interactive shots
'
```

- Look for a demo-data launch argument or seed in the code first; never show the user's real data. Deep links (`xcrun simctl openurl`) reach screens without taps.
- For taps, use an iOS Simulator control tool (`tap`, `swipe`, `screenshot`) on the held device, if the agent has one. Its screenshots can lag one action behind: re-screenshot before acting on what you see. Take the final shot with `simctl io … screenshot`, then `touch DONE`.
- Build with `xcodebuild build -derivedDataPath <scratchpad>/dd-<repo>` for the simulator; no signing needed.

### macOS windows (background capture)

```bash
open -g -a <App>                       # or open -g <App.app> <file>; -g keeps it in the background
"$SF/winlist" <OwnerName>              # id, owner, layer, onscreen, WxH, title
screencapture -x -o -l <id> <shots>/<name>.png    # -x silent, -o no shadow
```

- Pick the layer-0 window of the app you launched, with the right size and title; always pass its owner to `winlist` and never capture another app's window (the user's other apps hold private data). Background and covered windows capture fine. Titles are empty when the calling process lacks Screen Recording permission; match by size then.
- For a document viewer, open a purpose-written sample document that shows its features (headings, a table, code, a quote). Raw HTML in a Markdown sample shows as text in most viewers; leave it out.
- Menu bar popovers and status items need the user's screen: ask, and accept "skip".
- Quit only apps you launched, by their PID or `osascript -e 'quit app "<App>"'` for an app the user did not have open.
- `winlist` matches the owner name the system shows, which is localised (Calculator is `计算器` on a Chinese system); run it without an argument to see the names.

### Framing window captures

A bare window capture looks unfinished on a white README. Put each one on a soft background with a shadow:

```bash
"$SF/frame-shot" <shots>/<name>.png docs/images/<name>.png --bg '<spec>'   # prints WxH and the README width
```

- Don't resize the output: the README shows it at the printed `README width`, so the window keeps its on-screen size and stays sharp. Set `--scale` from the capture (2 on Retina; compare the PNG's width with `winlist`'s WxH). `frame-shot` without arguments prints its options and the background specs.
- Pick the background once per repo, with the user, on the real capture. Get the brand colours from the banner, else the app icon: `"$SF/frame-shot" --palette docs/images/banner.jpg` (main colours by share, and the banner's border colour). Render three or four variants of the same capture, each to `<shots>/mock-<variant>.png`, and show them at README size (`"$SF/contact-sheet" <shots>/mocks.jpg <shots>/mock-*.png --cols 2 --width <README width>`, or send each file). The user picks from images, not from descriptions; wait for the pick, write it into `notes/<repo>.md`, and use it for every window shot in that repo.
- Variants to derive from the palette (the example column comes from a cream banner with brown, caramel and blue):

  | Variant | Derived from | Example |
  |---|---|---|
  | soft | the banner's background, light at the centre, a step deeper at the edges; matches the banner | `radial:FCF5EC,EFDDC6` (picked) |
  | gradient | light, mid and deep tones of the main brand hue | `linear:F6E8D6,E2C3A2,B98660` |
  | brand | two or three brand colours on a light base | `blobs:F7EBDC,C48A60,5B9BF5,F2D2B0` |
  | dark | a very dark brand tone with deep blobs | `blobs:2E201A,8A5A3C,2F5FA8` |

  With no banner or icon colours, offer light neutral greys and one dark variant. Check each mock: the window's edge must stay visible (a dark window loses its shadow on a dark background), and the colours must not fight the UI's accent colour.
- Phone shots and terminal renders are not framed unless the user asks.

### Terminal apps (PTY capture, rendered)

```bash
"$SF/ptycap" '{"cmd":["<tool>","<args>"],"cwd":"<dir>","out":"<shots>/raw.bin","cols":110,"rows":34,
  "steps":[{"marker":"<prompt text>","wait":20},{"send":"<input>\r","marker":"<done text>","wait":60,"quiet":2}]}'
"$SF/render-term" <shots>/raw.bin <shots>/session.png --cols 110 --rows 34
```

- `render-term` uses xterm.js from jsdelivr in headless Chrome, so it needs the network. cols/rows must match the capture.
- Fixture output looks like a test; a short real session reads better. A real session that calls a model costs cents: ask first, and use a throwaway directory with no private data.
- Read the PNG before using it: check wrapping, colours and that no private paths, keys or usernames show.

## 5. Banner and social preview (only when the user asks)

Needs an image-generation tool or skill. Follow its workflow: show the user the spec, generate in the background, review the results.

- [ ] One spec per repo from `templates/banner-task.md`, in `<scratchpad>/og/<repo>/task.md`, with a one-line factual description and a visual motif
- [ ] The app icon copied to `<scratchpad>/og/<repo>/refs/icon.png`. Open it first: check it really is the icon (not a template, a mask layer or a placeholder). For Icon Composer documents, render it (the `app-icon-design` skill's Icon Composer reference) rather than taking a layer.
- [ ] 1280×640; variant A with the wordmark and a short line, variant B textless
- [ ] Review all results on one contact sheet: spelling of every word, icon fidelity (shape, colours), nothing near the edges. Regenerate the failures.
- [ ] Save A as `docs/images/banner.jpg` (JPEG ~86 quality, well under 1 MB)
- [ ] Tell the user: GitHub has no API for the social preview; upload it in **Settings → General → Social preview** (A or B, their choice). List the file paths.

## 6. Repo settings (after approval)

```bash
gh api -X PUT repos/$R/topics -f 'names[]=swift' -f 'names[]=macos'      # replaces all topics
gh api -X PATCH repos/$R -f homepage='https://example.com'
gh api -X PUT repos/$R/private-vulnerability-reporting                   # enable; GET to verify
```

Turn on private vulnerability reporting before merging the SECURITY.md that links to it.

## 7. Delivery

- [ ] One branch and one PR per repo; the clone's credential helper handles the push. PR body: what changed, the claims worth checking, anything the user must do by hand (social preview upload).
- [ ] If `has_pull_requests` is false: ask whether to merge directly to the default branch, and make CONTRIBUTING.md say how to send a fix (an issue with a patch or a link to a fork branch).
- [ ] Merge only after the user approves, with a method the repo allows (`allow_*_merge`), e.g. `gh pr merge <n> -R $R --squash --delete-branch`.
- [ ] Releases where agreed, after merge:
  - The tag matches the app's own version (`MARKETING_VERSION`, `CFBundleShortVersionString`, `package.json` …), e.g. `v1.0.0` for 1.0; if the version is wrong, raise it rather than tagging something else.
  - Source only unless the project already ships binaries: `gh release create v<x.y.z> -R $R --target <default> --title "<Name> <x.y.z>" --notes-file notes.md`
  - Release notes from verified README facts: what it does, requirements, interface language, "source only, build it as the README describes".
  - Update README sentences that promised a release ("a first release will follow"), and the release badge if it pointed at prereleases.
- [ ] Final report: a table of repos with PR links, merged or not, release links, and manual steps left (social preview uploads, skipped screenshots).

## Consent points

Ask before each; one approval covers what it names, not later steps:

- Generating images (image-generation quota), per batch
- Screenshots that make real model calls, or that need the user's screen
- Pushing branches and opening PRs
- Changing repo settings (topics, homepage, vulnerability reporting)
- Merging, and merging directly when PRs are off
- Creating tags and releases
