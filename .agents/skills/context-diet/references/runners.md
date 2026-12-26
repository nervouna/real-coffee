# Runners

`runner` in `plan.json` is a shell command template, run by `/bin/bash -c` in the run's repository copy:

- `{repo}`: the run's repository copy, also the working directory
- `{prompt}`: the prompt file, outside the repository
- `{transcript}`: where the command writes the session's JSONL transcript (required)
- `{run}`: the run's folder

Each call must start a new session that loads the repository's own instruction files the way real work does, and nothing from the user level: no user-level instructions, skills, memories or hooks. Pin the model and effort so the conditions differ only in text. `preflight` checks the isolation; the notes below were verified with Claude Code 2.1 and codex-cli 0.159.0 and may change.

## One runner per role

Run each task on the model and effort of the role that really does it: a text an orchestrator on a frontier model can do without may still carry an implementer on a small one. When the roles differ, `runner` is a map of named commands, and each task names its own:

```
"runner": {"implementer": "claude -p ... --model <implementer model> ...", "orchestrator": "claude -p ... --model <orchestrator model> ..."},
"tasks": [{"id": "fix-bug", "runner": "implementer", ...}, {"id": "review", "runner": "orchestrator", ...}]
```

`preflight` checks every runner in every condition, and the scorecard names each task's runner; the blind folder does not.

## Claude Code

```
claude -p --setting-sources project,local --model <model> --output-format stream-json --verbose --no-session-persistence --permission-mode bypassPermissions < {prompt} > {transcript}
```

- `--setting-sources project,local` leaves out the user-level CLAUDE.md, skills and hooks. The project's CLAUDE.md and `.claude/skills` still load.
- Do not use `--bare` or `--safe-mode`: both skip CLAUDE.md discovery, so every condition would look the same.
- Keep the work folder out of Claude Code's own temporary and scratch folders, where the project CLAUDE.md was not loaded. The default state folder works.
- `bypassPermissions` lets the run edit files and run commands unattended. The runs use throwaway copies, but the agent keeps the user's network access and credentials, so prefer a sandbox when the task allows it.

## Codex

```
codex exec --json --ephemeral -m <model> -s workspace-write -C {repo} - < {prompt} > {transcript}
```

- `--ignore-user-config`, `--enable skip_host_skill_discovery` and `--disable memories` still load `$CODEX_HOME/AGENTS.md`, memories and `~/.agents/skills`, so preflight fails on a configured machine.
- Isolation takes a separate `HOME` and `CODEX_HOME` that hold only the login. That copies a credential file, so ask the user first, or use another runner.

## Other agents

Any CLI works if it starts a fresh session per call and writes a transcript. A transcript that is neither Claude Code stream-json nor Codex `exec --json` counts as plain text: preflight looks for the JSON answer anywhere in the file, and the opened-files audit sees no tool calls, which the scorecard notes.

## Judge

The judge is not a runner and needs no isolation from user-level text, only from this session and the key. Start it in the folder `blind` prints, with a model other than the runner's where one is available, for example `codex exec --skip-git-repo-check -s workspace-write - < judge-prompt.md` after Claude Code ran the tasks, or `claude -p --model <other model> --permission-mode acceptEdits < judge-prompt.md`.
