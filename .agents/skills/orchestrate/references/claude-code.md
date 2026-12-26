# Claude Code Adapter

Use this reference when running `orchestrate` inside Claude Code.

## Project conventions

- Project documentation and standing grants live in `CLAUDE.md` (or `AGENTS.md` when the repo uses it) and project memory.
- If the repository also uses `delegate` for external workers (Codex, Gemini, GLM, image generation, cross-family second opinions), route external workers through `delegate` rather than improvising raw CLI calls here.

## Model mapping

Claude Code's `Agent` tool accepts stable family aliases rather than dated snapshot IDs:

| Tier | `Agent` `model` | Use for |
|---|---|---|
| Fast (default) | `haiku` | Well-specified work, single-subsystem features, tests, docs, moderate desktop work |
| Strong | `sonnet` | Cross-subsystem work, heavy live desktop driving, tricky concurrency, or ambiguous specs |
| Top | `opus` | Specs with Invariants whose failure leaks secrets, fails open or loses data (SKILL.md, Model tiering) |
| External workers | Via a worker-dispatch skill such as `delegate`, if installed | Image generation or a cross-family read-only second opinion on a high-risk PR |

The orchestrator session typically runs on `opus`.

## Dispatch

- Fill [../templates/brief.md](../templates/brief.md) and pass it as the `Agent` prompt with `model` and `isolation: "worktree"`.
- Run implementers in the background. Pass `run_in_background: true` only if the `Agent` tool's parameter list has it: the desktop app's `Agent` tool has no such parameter, rejects unknown ones, and already runs subagents in the background. Either way, end the turn or continue independent work; the result arrives as a notification.
- **PR gates**: run `python3 <skill-dir>/scripts/orch.py gates --pr N --wait 900` with the Bash tool's `run_in_background` and end the turn; its completion notice arrives when the gates settle or the wait ends.
- If the project uses a machine-wide queue (such as `simq` for iOS simulators), include the exact queue wrapper command under `Environment facts` in the brief.
- Never perform an action an implementer was refused by a safety or permission check (screenshots, input events, permission changes); surface it to the user.

## Rework, merge, and metrics

- **Rework**: resume with `SendMessage` to the subagent's agent ID if its context is still small; otherwise dispatch a fresh `Agent` with the defect brief and the PR branch.
- **Metrics**: the token count in the `Agent` result is the subagent's final context, not what it used (a two-call run reported 71k; its transcript adds up to 138k). Pass each subagent's `agentId` from the `Agent` result instead: `orch.py delivery-record --usage <agentId> [<agentId> …]`, one per dispatch (a subagent resumed with `SendMessage` keeps its ID and transcript). `scripts/usage.py` reads `projects/<project>/<session>/subagents/agent-<agentId>.jsonl` under `$CLAUDE_CONFIG_DIR` (default `~/.claude`), counting once the copies that sessions forked from yours keep. For the Orchestrator tokens cell add `--orchestrator-usage "$CLAUDE_CODE_SESSION_ID" --dispatched-at <ISO time>`; where that variable is not set, your session is the newest `.jsonl` directly in the same project folder that is not a side session forked from yours (a fork's file starts with a copy of your records, and its ID counts them).
- **Merge and cleanup**: `orch.py merge --pr N --sha <accepted head>`. Claude Code locks each `isolation: "worktree"` worktree to your session's process (`git worktree list` shows `locked claude agent …`), so while you run the merge keeps that worktree and its branch and deletes only their git-ignored build output. Deleting gigabytes of build output can take minutes; run the merge again on the merged PR to finish an interrupted cleanup. Once your session has ended the lock is stale: `orch.py cleanup --branch <N>-<slug>` then removes worktree and branch. Check for stray processes with `orch.py leftovers --path <worktree>`.
