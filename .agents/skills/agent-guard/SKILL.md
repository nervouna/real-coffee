---
name: agent-guard
description: One pre-command guard that Claude Code, Codex and Antigravity run from their PreToolUse hooks (Pi through an extension), so agents cannot leave disk clutter behind whatever rules they were given. It refuses xcodebuild in a git worktree without -derivedDataPath, `simctl create`/`clone`, backup copies of config files (.bak, .orig, .backup, before-*, pre-*), and simulator test runs outside `simq run`, and each refusal says what to run instead. Starts in observe mode (log, block nothing). Use when the agent-guard hook refuses a command, when installing or switching its hooks or modes, when reading what it logged, or when the user asks 磁盘卫生、拦截 agent 乱建模拟器/DerivedData/备份文件、agent-guard 观察模式/强制模式. Not a cleanup tool; it deletes nothing.
---

# agent-guard: refuse disk clutter before it is made

Agents running in parallel leave things behind: a DerivedData folder per worktree that outlives the worktree, simulators made for one session, `settings.json.bak` next to every config they touched. Written rules do not stop them, so agent-guard checks each shell command in the agents' PreToolUse hooks (for Pi, in an extension) and refuses these before they run. It only prevents; reclaiming what is already on disk is a separate job.

Command: `bin/agent-guard` in the folder of this file, called by its full path (written `agent-guard` below). It needs only Python 3.9 or later (macOS's `/usr/bin/python3` will do) and `git`.

## When a command is refused

The refusal names the rule and gives the command to run instead. Run that; do not rephrase the command to slip past the check.

| Rule | Refuses | Instead |
| --- | --- | --- |
| `derived-data` | `xcodebuild` (build, test, archive, package resolution) inside a linked git worktree without `-derivedDataPath` | the same command with `-derivedDataPath build/DerivedData`, so the build output goes away with the worktree; when `build/` is not git-ignored, a line for the repository's `info/exclude` |
| `simctl-create` | `simctl create` and `simctl clone` | one of the simulators listed in the `simulators` file, reused for the whole session |
| `config-backup` | `cp`, `mv`, `rsync` or `ditto` whose destination is a backup copy (`*.bak`, `*.orig`, `*.backup`, with suffixes such as `.bak-20261127`, or `before-*` / `pre-*`) of a config file: dotfiles and anything under a dot folder in the home folder, `~/Library/Application Support`, `~/Library/Preferences`, and files such as `*.json`, `*.toml`, `*.yml`, `*.plist`, `.env` in a repository | for a file git tracks, edit it in place and use `git diff` / `git restore`; otherwise put the old version in the Trash (`trash`) |
| `simq` | simulator boots and `xcodebuild test` / `test-without-building` outside `simq run` | the command wrapped in `simq run --device <udid> --` (see the simq skill) |

Restoring a backup (`mv x.bak x`), copies of other files and text that only mentions these commands (commit messages, heredoc bodies, `grep` patterns) pass. The guard reads each simple command in the line, including `cd` before it, `bash -c` strings and `$(...)`, but it cannot see inside scripts.

The `simq` rule is simq's own check, loaded from the simq skill installed next to this one (or from the script `$AGENT_GUARD_SIMQ` names); without simq it is skipped.

## Modes

Each rule is `observe` (log the finding, let the command run), `enforce` (refuse it) or `off`. A new install starts in observe mode for everything: leave it there for a week, read the log, then switch.

```
agent-guard mode                              # each rule's mode
agent-guard mode enforce                      # the default for every rule
agent-guard mode observe --rule config-backup # one rule
agent-guard log -n 100                        # recent findings: time, agent, observed/refused, rule
agent-guard check --cwd <dir> '<command>'     # what the guard finds in a command, without an agent
```

Files (`AGENT_GUARD_CONFIG_DIR` and `AGENT_GUARD_STATE_DIR` move the folders):

- `${XDG_CONFIG_HOME:-~/.config}/agent-guard/config`: `mode=observe`, `mode.<rule>=enforce`, `#` comments.
- `${XDG_CONFIG_HOME:-~/.config}/agent-guard/simulators`: the simulators agents may use, one `<UDID> <name>` per line, `#` comments. Other tools may read it too, for example to know which simulators to keep.
- `${XDG_STATE_HOME:-~/.local/state}/agent-guard/log.jsonl`: one JSON object per finding (`time`, `agent`, `rule`, `mode`, `decision`, `summary`, `cwd`, `command`), values of `*KEY*`/`*TOKEN*`/`*SECRET*`/`*PASSWORD*` assignments masked.

A bug in the guard never blocks a command: on any error it lets the command through and logs the error.

## Install

1. Install the skill for the agents, with simq next to it for the `simq` rule:

   ```
   npx skills add nervouna/agent-workflows --skill agent-guard --skill simq -g -a claude-code -a codex
   ```

2. Register the hooks. `agent-guard install` shows what it would write to each agent's global config, as new files or diffs; nothing is written until you add `--apply`. Limit it with `--agent claude,codex,agy,pi`. Run it from the installed copy, not a git checkout.

   | Agent | Where | Hook |
   | --- | --- | --- |
   | Claude Code | `$CLAUDE_CONFIG_DIR/settings.json` (default `~/.claude`) | `PreToolUse`, matcher `Bash`: `agent-guard hook --agent claude`; refuses with exit 2 and the reason on stderr |
   | Codex | `$CODEX_HOME/hooks.json` (default `~/.codex`) | `PreToolUse`, matcher `^Bash$`: `agent-guard hook --agent codex`; same payload and refusal as Claude Code |
   | Antigravity (app and `agy` CLI) | plugin `~/.gemini/config/plugins/agent-guard/` (`plugin.json`, `hooks.json`) | `PreToolUse`, matcher `run_command`: `agent-guard hook --agent agy`; refuses with `{"decision": "deny", "reason": …}` on stdout, and prints nothing for commands it lets through |
   | Pi | `packages` in `$PI_CODING_AGENT_DIR/settings.json` (default `~/.pi/agent`): the skill's `pi-extension` folder | Pi has no command hooks: the extension's `tool_call` handler sends each `bash` call to `agent-guard hook --agent pi` in Claude Code's shape and blocks it when the guard exits 2 |

   Codex runs a new or changed hook only after the user trusts it: `/hooks` in the CLI, or Review hooks in the app.

   simq's own Claude Code hook (`bin/simq-guard` in the simq skill) runs the same check as the `simq` rule. Keep it while that rule observes, and remove it once the rule is enforced, or Claude Code gets two refusals for one command.

3. Fill in the `simulators` file, then try one harmless command per agent (for example `xcrun simctl create probe X Y`, which fails on its own) and check that `agent-guard log` shows it. To see a refusal, switch that rule to `enforce` for the try and back afterwards.

To remove it, delete the hook entries from Claude Code's `settings.json` and Codex's `hooks.json`, the Antigravity plugin folder, and the `packages` entry in Pi's `settings.json`.
