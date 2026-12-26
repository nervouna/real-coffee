# Pi Agent (`pi`) Adapter

Use this reference when running `orchestrate` inside Pi Agent (`pi`).

## First-use extension setup

This skill bundles a companion Pi extension in [../pi-extension](../pi-extension) providing non-blocking worktree workers (`dispatch_worker`, `resume_worker`, `list_workers`, `kill_worker`, `cleanup_worktree`) and PR delivery helpers (`sync_pr_branch`, `watch_pr`, `finalize_pr`).

Before dispatching in Pi, check whether `dispatch_worker` is available in this session's tool list. If it is missing:

1. Ask the user how they want to proceed, recommending global installation:
   - **Install globally (Recommended)**: `pi install "<skill-dir>/pi-extension"` (registers the local path in Pi's global `settings.json` without copying, so `npx skills update` keeps the extension updated too).
   - **Install for this project only**: `pi install -l "<skill-dir>/pi-extension"` (writes to `.pi/settings.json` so non-orchestrate Pi sessions stay untouched).
   - **Skip for now**: continue this session with the zero-extension `git worktree` + `pi -p` fallback below.
2. Run the user's chosen `pi install` command.
3. Ask the user to run `/reload` once in this Pi session (Pi does not hot-reload newly installed extensions mid-turn; `/reload` keeps the current conversation intact).

## Setup checks and model tiering

1. Verify `gh auth status`.
2. Inspect the user's available models with `pi --list-models` (and their configured `enabledModels` in `$PI_CODING_AGENT_DIR/settings.json`, default `~/.pi/agent/settings.json`).
3. Pi is multi-provider: do not assume a fixed provider or hardcoded model ID. Pick one **Fast (default)**, one **Strong** and one **Top** model from the providers enabled on this machine and record them in the project's `AGENTS.md`:
   - **Fast (default) examples**: Gemini Flash / Hydrogen, Claude Haiku, GPT mini.
   - **Strong examples**: GPT Codex / Sol, Claude Sonnet, Gemini Pro / Neon.
   - **Top examples**: Claude Opus, the strongest GPT or Gemini model with `thinking` at its highest level.
   - **Read-only second opinion**: pass `tools: "read,grep,find,ls"` (or `--tools read,grep,find,ls --no-session`).
   - **Image / asset generation**: `codemode` `models.generateImages()` when configured.
4. Check that each model can authenticate: `pi auth check --model <fast-model>`, and the same for the strong and top models (prints `ready`, `not_ready` or `invalid` and exits 0, 1 or 2; `pi auth check` needs `--model` or `--provider`).
5. Always pass `model` explicitly to `dispatch_worker` according to the task tier (if omitted, the extension checks `PI_ORCHESTRATE_DEFAULT_MODEL` and otherwise falls back to Pi's configured default model).
6. Pick a worktree parent directory outside the repo (default `../<repo>-worktrees`) so workers never pollute the main checkout.
7. **Project trust in worker worktrees.** Each worktree is a new directory without a saved trust decision, and `pi -p` cannot show the trust prompt. With `defaultProjectTrust` `"ask"` (the default) or `"never"`, workers silently skip the worktree's trust-gated resources: `.pi/settings.json`, `.pi/mcp.json`, `.pi` extensions, skills and prompts, and project `.agents/skills` (`AGENTS.md` and `CLAUDE.md` still load). If the project relies on them, ask the user whether to trust the repo's project resources, then pass `approveProject: true` to `dispatch_worker` (adds `--approve`). It is allowed only when the call creates the worktree on a new branch from the default branch: with project trust Pi runs code that can reach any file in the worktree (extensions import repository modules, `.pi/mcp.json` starts repository scripts, settings name local packages), so `--approve` vouches only for a checkout nobody has written to. Rework, through `resume_worker` or a dispatch on an existing branch or worktree, runs without the project resources; when a round needs them, tell the user, who can review that worktree and trust it in Pi. Do not save a trust decision for the worktree parent directory: it covers every worktree below it, files a worker wrote included.

## Primary async path (`orchestrate-worker` extension)

- Run `git fetch origin` first so `origin/main` is current, then call `dispatch_worker` with `issue`, `branch` (`<N>-<slug>`), `model`, optional `thinking` / `baseRef` / `sessionId` / `approveProject`, and the filled [../templates/brief.md](../templates/brief.md) as `prompt`.
- `dispatch_worker` creates or reuses the isolated worktree (default `../<repo>-worktrees/<branch>`; a reused path must be the top level of a linked worktree of this repo, not the main checkout and not a worktree left locked by an interrupted `git worktree add`), starts `pi -p [--model <model>] --session-id <sessionId>` in the background, and returns immediately with `jobId`, `sessionId`, `worktreePath`, `pid`, and `logFile`.
- Record `jobId`, `sessionId`, and `worktreePath`, then end the turn (or dispatch another worker on disjoint files, or review another PR) without polling. When a worker exits, `worker-result` wakes up the conversation with available usage metrics, its open PR number, and whether it is behind local `origin/main`.
- Use `list_workers` to inspect active or finished workers and `kill_worker` to terminate a stuck worker (the worktree is preserved until `cleanup_worktree` is called explicitly).
- **Workers and watches belong to the Pi process, not the conversation.** They keep running across `/reload`, `/new`, `/resume` and `/fork`; the next session picks them up (a notice says how many) and their `worker-result` / `pr-gate-result` arrives in whichever session is active when they finish. Quitting Pi stops them (workers get SIGTERM). Start the next milestone's conversation with `/new` rather than by restarting Pi while workers run.

### Review, PR gates, rework, and merge with the extension

- **Branch sync**: if `main` moved, use `sync_pr_branch(jobId=...)` (or pass `worktreePath` or `branch`) to fetch, merge `origin/main` without rebasing, and push. It reports the resulting SHA or aborts and lists conflicting files.
- **PR gates**: start `watch_pr(prNumber=..., commitSha=...)` on the reviewed head. It returns a watch ID and wakes the session with `pr-gate-result`. Follow the PR gates in SKILL.md. Pass `requestCodexReview=true` to start a missing first review at round zero or when the gate reports `second review required` after fixes. Both the watcher and `finalize_pr` run the bundled Python gate checks against GitHub. A saved SHA never bypasses live checks.
- **Rework**: check `last_context_tokens` from `worker-result` or [../scripts/usage.py](../scripts/usage.py):
  - Small context: `resume_worker(jobId="<jobId>", message="<defect brief>")` (or pass `sessionId` and `worktreePath` directly). It resumes only a session recorded for that worktree, opening the session file directly; a session from another directory is refused (Pi would otherwise ask on stdin whether to fork it, and the brief would answer).
  - Large context: `dispatch_worker` targeting the existing PR `worktreePath` and `branch` with a fresh `sessionId` (for example `<repo>-issue-<N>-r2`) after `git fetch origin`.
- **Merge & cleanup**: once acceptance and required PR gates pass on the current head, call `finalize_pr(prNumber=..., expectedHeadSha=..., jobIds=[...])` (or pass `sessionIds`).
  - `expectedHeadSha` is the commit you reviewed and accepted, checked against the live PR head. It may be omitted only when a `watch_pr` in this conversation reported `gates passed` on the current head.
  - Before writing anything it picks the merge method: `mergeMethod` (the project's named method) if the repository allows it, otherwise squash if allowed, otherwise a merge commit.
  - It fills empty Delivery record cells when usage is found for every session (otherwise it says which sessions are missing and merges anyway), merges, confirms the merge, moves PRs stacked on the branch to its base, deletes the remote branch, pulls `main`, removes the local worktree and branch when their tip is in the merged head, and runs the project's `postMergeCleanup` command if it declares one (see SKILL.md). `cleanup=false` skips both.
  - Post the review with `orch.py review` before calling it, and fill the defect cells with `orch.py delivery-record --defects-review … --defects-acceptance …`, rather than writing tables by hand into `reviewBody` or the PR body. `orch.py review` uses the same once-per-head marker as `reviewBody`, so the review is not posted twice.
  - `cleanup_worktree(jobId="<jobId>", deleteBranch=true)` is the manual cleanup. It deletes the branch only when its tip is on a remote or in a merged PR (`discardUnpushed=true` overrides that, only with the user's agreement), and `force=true` only discards uncommitted changes.

## Zero-extension fallback (`git worktree` + `pi -p`)

If the extension is not loaded, `scripts/orch.py` covers the same steps (`worktree`, `sync`, `gates`, `review`, `delivery-record`, `merge`, `cleanup`); see the Scripts section of SKILL.md.

```sh
git fetch origin
git worktree add -b <N>-<slug> "../<repo>-worktrees/<N>-<slug>" origin/main
(cd "../<repo>-worktrees/<N>-<slug>" && pi -p --model "<selected-model>" --session-id "issue-<N>-r1" < /tmp/brief-<N>.md)
```

- Write the filled brief outside the git tree (for example `/tmp/brief-<N>.md`). Pass `--thinking` when a task needs a non-default reasoning level, and `--approve` when the worktree's project resources must load (see Project trust above).
- For parallel workers without the extension, run independent `tools.bash(...)` calls concurrently via `codemode` (`Promise.allSettled`), each in its own worktree and with its own `--session-id`; never let two workers share a worktree.
- Rework: `(cd "<worktree>" && pi --session "<session-id>" -p "<defect brief>")` when context is small, only in the worktree the session was started in (Pi asks before forking a session from another directory, which a non-interactive run cannot answer), or `pi -p --session-id "issue-<N>-r2"` in the PR worktree when context is large.
- Usage: `python3 <skill-dir>/scripts/usage.py <session-id> [...]`. It looks where Pi stores sessions (`$PI_CODING_AGENT_SESSION_DIR`, the `sessionDir` setting, or `<agent dir>/sessions` with the agent dir from `$PI_CODING_AGENT_DIR`, default `~/.pi/agent`). Add `--cwd <worktree>` when the same session ID exists for two directories, and `--pi-session-dir` / `--pi-agent-dir` only if Pi was started with `--session-dir` / `--agent-dir`. For the orchestrator's own session pass `$PI_SESSION_FILE` or `$PI_SESSION_ID`, also as `orch.py delivery-record --orchestrator-usage "$PI_SESSION_FILE" --dispatched-at <ISO time>` for the Orchestrator tokens cell.
- Cleanup after merge: `orch.py merge` removes the worker worktree and branch (by hand: `git worktree remove "<worktree>"`); delete the temp brief file.
