# Codex Adapter

Use this reference when running `orchestrate` inside Codex (desktop app or CLI).

## Setup checks

1. Verify `gh auth status` and `codex --version`.
2. Inspect `$CODEX_HOME/config.toml` (or `~/.codex/config.toml`) to check the active model, reasoning effort, `sandbox_mode`, `approval_policy`, and whether `sandbox_workspace_write.network_access` is enabled.
3. Choose a worktree parent directory outside the repository (such as `../<repo>-worktrees`) so workers never pollute the main checkout.
4. Decide with the user how workers get permission to commit and push (see Worker permissions below); this is a standing grant, record it with the others.

## Model and reasoning tiering

Do not hardcode dated model versions. Pair the model available in your Codex configuration with `model_reasoning_effort` (`-c model_reasoning_effort=...`), unless the project's `AGENTS.md` pins exact model IDs:

| Tier | Model & reasoning guidance | Use for |
|---|---|---|
| Fast (default) | Lighter/mini coding model if enabled on the account, or the configured Codex model with `low`–`medium` reasoning effort | Well-specified work, single-subsystem features, tests, docs |
| Strong | Flagship coding model (configured default or strong tier) with `high` reasoning effort | Cross-subsystem work, heavy desktop/UI work, tricky concurrency, or ambiguous specs |
| Top | The strongest model the account offers with `xhigh` reasoning effort | Specs with Invariants whose failure leaks secrets, fails open or loses data (SKILL.md, Model tiering) |
| Read-only second opinion | `codex review` or a read-only subagent (`spawn_agent`) | High-risk PR review or codebase survey |

## Worker permissions

Under `sandbox_mode = "workspace-write"` Codex keeps every `.git` directory read-only, in a plain clone and in a linked worktree alike, so a worker's `git add` and `git commit` fail with `Unable to create '.../index.lock': Operation not permitted`. Adding the git directory to `sandbox_workspace_write.writable_roots` does not lift this. `git push` and `gh` also need the network: `sandbox_workspace_write.network_access = true`, or an escalated command.

Pick one of these for `codex exec` workers and pass it explicitly, so the result does not depend on the machine's config:

| Flag | Effect | Trade-off |
|---|---|---|
| `--approve-for-me` | Commands run in the workspace-write sandbox. When one is blocked, the worker requests escalation and Codex's automatic reviewer approves or denies it; approved commands run without the sandbox. The brief must tell the worker to request escalation for exactly the blocked `git` and `gh` commands and to try nothing else (Environment facts). | Only reviewed commands leave the sandbox, but a model approves them, not you. |
| `-s danger-full-access` | No sandbox: edit, commit, push and `gh pr create` all work. | The worker can write anywhere your account can and has the network. Use it only where you would let the worker run unsandboxed anyway, such as a disposable machine or an external sandbox. |

These flags only set the worker's own sandbox. A process inherits the sandbox of the shell that starts it, so when the orchestrator's own shell is sandboxed, even a `-s danger-full-access` worker cannot write `.git`. The command that starts `codex exec` must itself run outside the orchestrator's sandbox: request escalation for it (the user or the reviewer approves), or run the orchestrator session with `danger-full-access`.

## Dispatch

Prefer explicit git worktree isolation for every implementer PR:

1. Create the worktree outside the repo: `python3 <skill-dir>/scripts/orch.py worktree --issue <N>` fetches `origin`, creates `<N>-<slug>` from `origin/main` under `../<repo>-worktrees/`, and prints its `branch` and `path`.
2. Write the brief with `orch.py brief --issue <N> --branch <N>-<slug> --out /tmp/brief-<N>.md` (it fills the fixed fields and lists the placeholders left), fill in the rest, and run `codex exec` in that worktree with the permission flag you chose:
   ```sh
   codex exec -C "../<repo>-worktrees/<N>-<slug>" --approve-for-me \
     -c model_reasoning_effort=medium --json -o /tmp/report-<N>.md \
     - < /tmp/brief-<N>.md > /tmp/codex-<N>.jsonl
   ```
   Pass `-m <model>` when overriding the configured model for the selected tier. `-o` writes the worker's final report; `--json` writes events, including the session (`thread.started`) and token usage (`turn.completed`). Record the worktree path and session ID.
3. **One worker blocks the turn.** `codex exec` returns only when the worker finishes, and Codex has no notification for a finished background process: a job backgrounded with `&` inside one shell call is killed when that call returns. For parallel workers on disjoint files, start them in one shell call and wait for all of them, each with its own worktree and output files:
   ```sh
   codex exec -C "../<repo>-worktrees/12-a" --approve-for-me --json -o /tmp/report-12.md - < /tmp/brief-12.md > /tmp/codex-12.jsonl 2>&1 &
   codex exec -C "../<repo>-worktrees/13-b" --approve-for-me --json -o /tmp/report-13.md - < /tmp/brief-13.md > /tmp/codex-13.jsonl 2>&1 &
   wait
   ```
   Give that shell call a timeout longer than the slowest worker. The orchestrator can do nothing else until it returns.
4. **Native subagents (`spawn_agent` / `send_input` / `wait` / `close_agent`)** run in parallel without blocking, but share the parent's working tree, sandbox and approval policy. Use them for read-only research/review, or for implementers only when each is told to work inside its own pre-created git worktree (and never on overlapping files); their `git` and `gh` commands need the same escalation as above.

## Rework, merge, and cleanup

- **Rework**: if the worker's prior context is still small, resume it with `codex exec resume <session-id>` inside the PR worktree, with the same permission flag (or `send_input` if using a native subagent). If its context is large, run a fresh `codex exec` in the existing PR worktree with the defect brief.
- **PR gates**: `orch.py gates --pr N` reports CI and Codex review status for the head; `--wait 900` blocks until they settle.
- **Metrics**: `orch.py delivery-record --pr N --usage <session-id> …` reads the worker's Codex session (model, tokens, tool calls, duration) through `scripts/usage.py`, which looks in `$CODEX_HOME/sessions` (default `~/.codex`) and also accepts the `--json` output file. For the Orchestrator tokens cell add `--orchestrator-usage <your own session ID or rollout file> --dispatched-at <ISO time>`; a `--json` output file has no timestamps and cannot be counted over a stretch.
- **Merge and cleanup**: `orch.py merge --pr N --sha <accepted head>` (it then removes the `<N>-<slug>` worktree and local branch, and leaves work that is neither pushed nor merged), then `rm -f /tmp/brief-<N>.md /tmp/report-<N>.md /tmp/codex-<N>.jsonl`.
