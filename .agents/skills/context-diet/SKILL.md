---
name: context-diet
description: Audit the agent-facing text in a repository (CLAUDE.md, AGENTS.md, skills, rules, architecture and convention docs), turn every requirement a machine can check into lint rules, types, tests or CI and delete the text that restates code, then run a pre-registered blind ablation of what is left (full set vs domain-only vs minimal root instructions, three fresh isolated agent runs each, blinded judging) and delete whatever fails the rule. Use when the user asks to slim, prune or audit agent instructions, skills or docs, to check which instructions earn their context, or to run an instruction ablation; also for 精简/审计 CLAUDE.md、AGENTS.md、技能和文档，上下文瘦身，指令消融实验. Not for writing new instructions or polishing one skill's wording.
---

# context-diet: make agent-facing text earn its context

Text an agent loads costs context on every task, and text it never opens costs maintenance for nothing. This skill moves what a machine can check into checks, then keeps the remaining text only if a blind experiment shows it helps.

Command: `bin/context-diet` in the folder of this file, called by its full path in double quotes (written as `context-diet` below). It needs Python 3.9+ and Git; `context-diet <command> --help` lists the options. Work folders live under `${XDG_STATE_HOME:-~/.local/state}/context-diet/`. They hold transcripts with session content and local paths: never commit them or copy them into the repository.

Work on a branch. Deletions land as commits there; pushing and merging stay with the user.

## 1. Inventory and ledger

```
context-diet inventory --ledger <work>/ledger.tsv
```

This prints every agent-facing file with its size and writes one ledger row per line that could carry a requirement. Fill in each row's `class`:

- `restates`: says what code, types, config or the file layout already say. Delete the text.
- `enforce`: a machine can check it. Add the check (lint rule, compiler or type setting, typed API, test, CI step), name it in `mechanism` (`path`, `path:line` or `path::test_name`, several separated by `;`), then delete the text.
- `judgment`: a decision no check can make, such as a trade-off, when to ask the user, or taste. Kept only if it is short, and it goes into the ablation.
- `human`: written for people, such as README or CONTRIBUTING. Out of scope unless agents are told to read it.

## 2. Enforce and trim

1. Add each `enforce` mechanism and make it fail once on a violating example before it passes, so you know it catches what the text said.
2. Delete the `restates` and `enforce` text. Cut the root instruction files down to `judgment` rows.
3. `context-diet ledger-check <work>/ledger.tsv` passes only when every row is classified, every mechanism exists, and no `restates` or `enforce` text is left. Then run the repository's own checks and commit.

## 3. Blind ablation of what is left

1. `context-diet init` creates a work folder with a `plan.json` template. Fill it in; the `_help` keys explain the fields:
   - `tasks`: real, representative tasks from this repository, such as a closed issue, or a past commit's parent with the commit's purpose as the prompt. Cover every role that reads the text under test: if an orchestrator reads the root file and implementers do the work, give the orchestrator a task of its own (a review, a spec), and give each task the prompt that role really gets. Each task gets hidden probes, tests and stress tests kept in the work folder and copied into the repository only after the agent exits, and a rubric with objective criteria whose points sum to `judge.max`. Probe points are added to the judge's score, so the rubric covers only what the probes cannot check.
   - `conditions`: A is the current full set. B keeps only the instructions for the tasks' domain. C keeps minimal root instructions and no skills or extra docs (`replace` the root file with a minimal version under `texts/`). Conditions may differ only in the text under test; `prepare` refuses anything else.
   - `rule`: set it now, before any run. The default starts from the smallest set and adopts a larger one only if its median total (judge score plus probe points) beats the adopted one by at least 2. With tasks for several roles, use `"aggregate": "any_task"`, so that a text one role needs is kept even when the others do not use it.
   - `runner`: a command that starts one fresh, isolated, headless agent session, on the model and effort the role really runs on. When roles run on different models, make it a map of named commands and give each task a `runner`. See `references/runners.md`.
   - `canaries`: questions only an auto-loaded text can answer (the root instruction file, or skill descriptions in the agent's skill folder), with an answer phrase from that file. Add at least one with `"path": null` that only the user-level instructions answer, to prove they are absent.
2. Tell the user the run count (tasks × conditions × reps, plus one preflight run per condition and the judge), the runner and the permission mode it runs with, and wait for a go-ahead. Each run is a full, unattended agent session.
3. `context-diet prepare <work>` validates the plan and locks it with every file it names. Later commands refuse to work if any of them changes; to change the plan, start a new work folder.
4. `context-diet preflight <work>` runs the canaries once per condition and runner. Fix the runner until every condition passes; `run` refuses to start before that.
5. `context-diet run <work> [--jobs N]` runs every task × condition × rep in random order, each in a fresh single-commit copy with no history to recover removed text from, then runs the probes. It resumes where it stopped. Start it in the background and wait for it to finish. A time-out counts as an attempt; a runner that exits non-zero (auth, rate limit, crash) does not: fix the cause and use `--retry-failed`.
6. `context-diet blind <work>` writes a folder away from the work folder, with per attempt the task, rubric, diff (text under test, hashes and paths removed) and probe results, under random IDs. The key stays in the work folder.
7. Judge in a fresh session of another model than the runner where one is available, started in the blind folder with `judge-prompt.md` as its prompt. It writes `scores.json` there. Do not judge in this session, which knows the key, and do not use a subagent of this session as runner or judge, since it inherits this context.
8. `context-diet score <work>` checks the lock, unblinds the scores, applies the rule and writes `scorecard.md`.

## 4. Act on the scorecard

- Show the user `scorecard.md`: the verdict, per-task medians, texts never opened, leaks and recurring probe failures. Say where the extra text helped or hurt, from the per-task medians and the table of opened texts.
- A scorecard marked not valid (a leak, meaning an instruction file read from outside the run's copy, or a preflight that did not pass) is not acted on: fix the isolation and rerun in a new work folder.
- Otherwise apply the adopted condition on the branch: the scorecard lists the removals and replacements.
- Turn each recurring failure into a test, lint rule or probe in the repository, never into new instruction text.

Tests: `python3 -m unittest discover -s tests` in this folder.
