# Antigravity (`agy`) Adapter

Use this reference when running `orchestrate` inside Antigravity (App, IDE, or `agy` CLI).

## Setup checks

1. Verify `gh auth status`.
2. Verify Antigravity `/settings` permission grants and command/network allowlists for `git` and `gh` (standard terminal sandbox has no network access, and an unapproved `BypassSandbox` prompt blocks background subagents).

## Model mapping

The main conversation's UI model picker is separate from `invoke_subagent`'s `Model` parameter. Always inspect `invoke_subagent`'s live `Model` enum before calling.

When `invoke_subagent` exposes the standard tier enum (`inherit`, `flash_lite`, `flash`, `pro`):

| Tier | `TypeName` | `Model` | `Workspace` | Use for |
|---|---|---|---|---|
| Fast (default) | `self` | `flash` | `share` | Well-specified work, single-subsystem features, tests, docs, moderate desktop work (`flash_lite` is too small for PR delivery — never use it) |
| Strong | `self` | `pro` (or `inherit`) | `share` | Cross-subsystem work, heavy desktop driving, tricky concurrency, or ambiguous specs. Use `inherit` when the parent session is already on the desired strong model (including partner models that `flash`/`pro` cannot select directly). |
| Top | `self` | `inherit` | `share` | Specs with Invariants whose failure leaks secrets, fails open or loses data ([../SKILL.md](../SKILL.md), Model tiering). Keep the orchestrator on the strongest model available so `inherit` selects it; use `pro` only if that is the strongest. |
| Read-only second opinion | `research` | `flash` or `pro` | `inherit` | High-risk PR review or codebase survey (sandboxed with no network access; pass local files or a saved diff, not `gh` commands) |
| Image / asset generation | `image-generator` | `inherit` | `inherit` | Image or asset generation from a brief (saves files and replies with their paths) |

If a future Antigravity release exposes explicit model IDs in `invoke_subagent`'s `Model` enum, map the Fast, Strong and Top tiers from the live enum according to [../SKILL.md](../SKILL.md) (or the project's `AGENTS.md`).

## Dispatch

- Fill [../templates/brief.md](../templates/brief.md) and pass it as `Prompt` to `invoke_subagent` with `Role: "Issue #<N> implementer"`, `TypeName: "self"`, `Model`, and `Workspace: "share"` (`"share"` creates a separate working copy sharing the parent's `.git` store like a git worktree; use `"branch"` only when `.git` storage itself must be cloned separately).
- `invoke_subagent` runs in the background and returns `conversationId`. Record `conversationId` and end the turn (or continue independent work) without polling — Antigravity resumes the orchestrator automatically when the subagent replies.
- Split network commands (`git fetch`, `git push`, `gh`) from sandboxed local build/test commands (`BypassSandbox: false`) with literal prefix-matchable arguments.
- `python3 <skill-dir>/scripts/orch.py` calls `git` and `gh` itself, so it needs the network: add that literal prefix to the command allowlist and run it outside the sandbox. Use it for review comments, gates, the delivery record, merges and cleanup instead of composing `gh` commands with multi-line `--body` arguments, which can lose their line breaks on the way through the harness.
- Dispatch separate `invoke_subagent` calls rather than `run_workflow(parallel(...))`, which cancels every sibling agent if one fails and closes agents on exit so they cannot be resumed for rework.

## Review, rework, merge, and cleanup

- **Leftover tasks**: check both `ps -axo pid,ppid,etime,command` and `manage_task(Action="list")`; stop anything left running.
- **Usage & context check**: run `python3 <skill-dir>/scripts/usage.py <conversationId> [...]`. It searches every app data dir under `~/.gemini` that has a `brain/` folder (`~/.gemini/antigravity` for the IDE, `~/.gemini/antigravity-cli` for `agy`); add `--app-data-dir <appDataDir>` for one elsewhere. Record the actual resolved model ID(s) from the transcript in the PR delivery record, never `flash`/`pro` tier aliases.
- **Rework**:
  - Small `last_context_tokens`: `send_message(Recipient="<conversationId>", Message="<defect brief>")`.
  - Large context: dispatch a fresh `invoke_subagent` on the PR branch; once the superseded subagent's commits are confirmed on `origin`, run `manage_subagents(Action="kill", ConversationIds=["<oldConversationId>"])` to delete its `share`/`branch` workspace (`transcript.jsonl` is preserved).
- **Merge and cleanup**: `orch.py merge --pr N --sha <accepted head>` (it also removes a local git worktree and branch of the head once merged); then, never before commits are pushed or merged, `manage_subagents(Action="kill", ConversationIds=[...])`.
