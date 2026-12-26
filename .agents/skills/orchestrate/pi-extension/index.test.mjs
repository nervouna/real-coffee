import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import test from "node:test";
import {
	appendMarker,
	chooseMergeMethod,
	ciStatusFromChecks,
	createMutex,
	createProcessRegistry,
	createPrWatchState,
	createReviewRounds,
	execCommand,
	fillDeliveryRecord,
	gateOutcome,
	getProcessRegistry,
	hasMarkedComment,
	parseAllowedMergeMethods,
	parseCodexReview,
	parseProjectCleanup,
	planResumeSession,
	readSessionHeader,
	resolveExpectedHeadSha,
	resolveReactionSince,
	resolveUsageScriptPath,
	resolveWorkerModel,
	resolveWorkerSessionDir,
	reviewMarker,
	sessionUsageTargets,
} from "./helpers.mjs";
import {
	assessBranchDeletion,
	cleanupFailedWorktreeAdd,
	ensureWorktree,
	existingWorktreeProblem,
	listWorktrees,
	parseWorktreeList,
	projectApprovalProblem,
} from "./worktree.ts";

const bot = { login: "chatgpt-codex-connector[bot]" };

function reviewState(commitSha, status, flags = {}, user = bot) {
	const data = { code_review: { commit_sha: commitSha, status, ...flags } };
	return { user, body: `<!-- codex-review-state:v1 ${JSON.stringify(data)} -->` };
}

test("worktree operations queue in order and continue after a rejected operation", async () => {
	const lock = createMutex();
	const events = [];
	const hold = Promise.withResolvers();
	const entered = Promise.withResolvers();
	const add = lock(async () => {
		events.push("add started");
		entered.resolve();
		await hold.promise;
		events.push("add finished");
		throw new Error("add failed");
	});
	const failure = assert.rejects(add, /add failed/);
	const remove = lock(async () => events.push("remove"));
	const nextAdd = lock(async () => events.push("next add"));
	await entered.promise;
	assert.deepEqual(events, ["add started"]);
	hold.resolve();
	await Promise.all([failure, remove, nextAdd]);
	assert.deepEqual(events, ["add started", "add finished", "remove", "next add"]);
});

test("only valid Codex state for the watched commit can complete the gate", () => {
	const stale = reviewState("previous", "completed");
	const spoof = reviewState("head", "completed", {}, { login: "contributor" });
	const malformed = { user: bot, body: "<!-- codex-review-state:v1 {oops} -->" };
	const comments = [stale, spoof, malformed];
	assert.equal(parseCodexReview(comments, [], [], "head", 0).status, "pending");
	assert.equal(parseCodexReview([...comments, reviewState("head", "completed")], [], [], "head", 0).status, "passed");
});

test("inline findings belong to their original commit, not the remapped diff", () => {
	const finding = {
		user: bot,
		original_commit_id: "head",
		commit_id: "moved",
		body: "**<sub><sub>![P1 Badge](https://img.shields.io/badge/P1-orange)</sub></sub>  Preserve unsaved edits**\n\nDetails.",
		path: "Sources/Editor.swift",
		line: null,
		original_line: 19,
	};
	const remapped = { ...finding, original_commit_id: "old", commit_id: "head" };
	const reply = { ...finding, in_reply_to_id: 73 };
	const human = { ...finding, user: { login: "contributor" } };
	assert.deepEqual(parseCodexReview([], [remapped, finding, reply, human], [], "head", 0), {
		status: "findings",
		findings: [{ path: "Sources/Editor.swift", line: 19, severity: "P1", excerpt: "Preserve unsaved edits" }],
	});
});

test("a state reporting unresolved findings does not pass without inline comments", () => {
	const comments = [reviewState("head", "completed", { has_any_findings: true, has_unresolved_findings: true })];
	assert.deepEqual(parseCodexReview(comments, [], [], "head", 0), { status: "findings", findings: [] });
});

test("a pending same-head security review keeps the Codex gate open", () => {
	const state = (securityStatus) => ({
		user: bot,
		body: `<!-- codex-review-state:v1 {"code_review":{"commit_sha":"head","status":"completed"},"security_review":{"commit_sha":"head","status":"${securityStatus}"}} -->`,
	});
	assert.equal(parseCodexReview([state("in_progress")], [], [], "head", 0).status, "pending");
	assert.equal(parseCodexReview([state("completed")], [], [], "head", 0).status, "passed");
});

test("a Codex thumbs-up fallback must be fresh and cannot override commit-specific state", () => {
	const start = Date.parse("2026-11-28T12:00:00Z");
	const fresh = { user: bot, content: "+1", created_at: "2026-11-28T12:00:10Z" };
	const old = { ...fresh, created_at: "2026-11-28T11:59:59Z" };
	const human = { ...fresh, user: { login: "contributor" } };
	assert.equal(parseCodexReview([], [], [old, human], "head", start).status, "pending");
	assert.equal(parseCodexReview([], [], [fresh], "head", start).status, "passed");
	assert.equal(parseCodexReview([reviewState("old", "completed")], [], [fresh], "head", start).status, "pending");
	assert.equal(parseCodexReview([reviewState("head", "in_progress")], [], [fresh], "head", start).status, "pending");
});

test("rewatching a commit does not use another round, and limits are isolated per PR and repo", () => {
	const round = createReviewRounds();
	assert.deepEqual(round("GitHub.com/Owner/Repo", 7, "first", 2), { round: 1, allowed: true });
	assert.deepEqual(round("github.com/owner/repo", 7, "first", 2), { round: 1, allowed: true });
	assert.deepEqual(round("github.com/owner/repo", 7, "second", 2), { round: 2, allowed: true });
	assert.deepEqual(round("github.com/owner/repo", 7, "third", 2), { round: 3, allowed: false });
	assert.deepEqual(round("github.com/owner/repo", 8, "third", 2), { round: 1, allowed: true });
	assert.deepEqual(round("github.com/other/repo", 7, "third", 2), { round: 1, allowed: true });
});

const deliveryHeader = "| Implementer model | Implementer tokens | Rework rounds | Dispatch to merge | Defects found in review | Defects found in acceptance |";
const deliveryRule = "|---|---|---|---|---|---|";

test("delivery metrics fill only empty cells, preserving manual entries and the rest of the PR body", () => {
	const prefix = ["## Summary", "Closes #42", "", "## Delivery record", "", deliveryHeader, deliveryRule, ""].join("\r\n");
	const suffix = "\r\n\r\n## Follow-up\r\nNo action.";
	const body = `${prefix}| | | | | 2 | none |${suffix}`;
	const values = ["model|variant", "1820 (14 tool calls)", 0, "60s (45s implementation)", 0, 0];
	assert.equal(fillDeliveryRecord(body, values), `${prefix}| model\\|variant | 1820 (14 tool calls) | 0 | 60s (45s implementation) | 2 | none |${suffix}`);
});

test("a seven-column table gets the orchestrator cell, a six-column table keeps its six", () => {
	const header7 = `${deliveryHeader.slice(0, -1)}| Orchestrator tokens |`;
	const body7 = ["## Delivery record", "", header7, `${deliveryRule}---|`, "| | | | | | | |", ""].join("\n");
	const values = ["m", "10", 0, null, null, null, "900 (3 turns)"];
	assert.equal(fillDeliveryRecord(body7, values).split("\n")[4], "| m | 10 | 0 |  |  |  | 900 (3 turns) |");
	const body6 = ["## Delivery record", "", deliveryHeader, deliveryRule, "| | | | | | |", ""].join("\n");
	assert.equal(fillDeliveryRecord(body6, values).split("\n")[4], "| m | 10 | 0 |  |  |  |");
});

test("a table outside the Delivery record section is left unchanged", () => {
	const body = `## Delivery record\n\n## Other data\n${deliveryHeader}\n${deliveryRule}\n| | | | | | |`;
	assert.equal(fillDeliveryRecord(body, ["model", 123, 0]), body);
});

test("finalize_pr head verification rejects mismatched live heads and preserves the exact accepted SHA", () => {
	const acceptedSha = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678";
	const unreviewedSha = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef";
	assert.throws(() => resolveExpectedHeadSha(unreviewedSha, acceptedSha), /does not match expected/);
	assert.equal(resolveExpectedHeadSha(acceptedSha, acceptedSha), acceptedSha);
	assert.equal(resolveExpectedHeadSha(acceptedSha, acceptedSha.slice(0, 8)), acceptedSha);

	const state = createPrWatchState();
	state.markGatesPassedHead("GitHub.com/Owner/Repo", 46, acceptedSha);
	assert.equal(state.getGatesPassedHead("github.com/owner/repo", 46), acceptedSha);
	assert.throws(
		() => resolveExpectedHeadSha(unreviewedSha, state.getGatesPassedHead("github.com/owner/repo", 46)),
		/does not match expected/,
	);
});

test("an open PR without a gates-passed head or an explicit SHA is not merged; a merged PR keeps its live head", () => {
	const live = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678";
	assert.throws(() => resolveExpectedHeadSha(live, undefined, { required: true }), /Pass expectedHeadSha/);
	assert.equal(resolveExpectedHeadSha(live, undefined, { required: false }), live);
});

test("only passing CI and passed or exempt Codex review pass a head; findings, missing CI and failures do not", () => {
	assert.deepEqual(gateOutcome("passed", "passed"), { settled: true, gatesPassed: true, outcome: "gates passed" });
	assert.equal(gateOutcome("skipped", "passed").gatesPassed, false);
	assert.equal(gateOutcome("passed", "skipped").gatesPassed, true);
	const findings = gateOutcome("passed", "findings");
	assert.equal(findings.settled, true);
	assert.equal(findings.gatesPassed, false);
	assert.match(findings.outcome, /Codex findings/);
	const noCi = gateOutcome("none", "skipped");
	assert.equal(noCi.gatesPassed, false);
	assert.match(noCi.outcome, /no CI checks reported/);
	assert.deepEqual(gateOutcome("failed", "pending"), { settled: true, gatesPassed: false, outcome: "gate failed" });
	assert.equal(gateOutcome("pending", "passed").settled, false);
});

test("zero CI checks stay pending through the grace period, then settle as none", () => {
	const pass = { bucket: "pass", name: "test", link: "" };
	assert.equal(ciStatusFromChecks([], { elapsedMs: 10_000, noChecksGraceMs: 90_000 }), "pending");
	assert.equal(ciStatusFromChecks([], { elapsedMs: 90_000, noChecksGraceMs: 90_000 }), "none");
	assert.equal(ciStatusFromChecks([pass, { ...pass, bucket: "skipping" }]), "passed");
	assert.equal(ciStatusFromChecks([pass, { ...pass, bucket: "pending" }]), "pending");
	assert.equal(ciStatusFromChecks([pass, { ...pass, bucket: "cancel" }]), "failed");
});

test("merge method: the named method if allowed, else squash, else a merge commit", () => {
	const all = parseAllowedMergeMethods({ allow_squash_merge: true, allow_merge_commit: true, allow_rebase_merge: true });
	const mergeOnly = parseAllowedMergeMethods({ allow_squash_merge: false, allow_merge_commit: true, allow_rebase_merge: false });
	const rebaseOnly = parseAllowedMergeMethods({ allow_squash_merge: false, allow_merge_commit: false, allow_rebase_merge: true });
	assert.equal(chooseMergeMethod(undefined, all), "squash");
	assert.equal(chooseMergeMethod(undefined, mergeOnly), "merge");
	assert.equal(chooseMergeMethod("merge", all), "merge");
	assert.throws(() => chooseMergeMethod("squash", mergeOnly), /does not allow squash/);
	assert.throws(() => chooseMergeMethod(undefined, rebaseOnly), /neither squash merges nor merge commits/);
	assert.equal(chooseMergeMethod("rebase", rebaseOnly), "rebase");
	assert.equal(parseAllowedMergeMethods({ name: "repo" }), undefined);
	assert.throws(() => chooseMergeMethod(undefined, undefined), /pass mergeMethod/);
	assert.equal(chooseMergeMethod("squash", undefined), "squash");
});

test("a review comment is recognised by its marker, so a retry does not post it twice", () => {
	const sha = "A1B2C3D4E5F60718293A4B5C6D7E8F9012345678";
	const marker = reviewMarker(12, sha);
	const body = appendMarker("## Orchestrator review: accepted\n", marker);
	assert.ok(body.endsWith(`${marker}\n`));
	assert.equal(hasMarkedComment([{ body: "unrelated" }], marker), false);
	assert.equal(hasMarkedComment([{ body: "unrelated" }, { body }], marker), true);
	assert.equal(hasMarkedComment([{ body: appendMarker("x", reviewMarker(12, "ffff")) }], marker), false);
});

test("pre-existing Codex thumbs-up after commit timestamp passes when not requesting review, and passed state persists per SHA", () => {
	const commitMs = Date.parse("2026-11-28T11:55:00Z");
	const watchStartMs = Date.parse("2026-11-28T12:00:00Z");
	const reaction = { user: bot, content: "+1", created_at: "2026-11-28T11:58:00Z" };

	const passiveSince = resolveReactionSince({
		requestCodexReview: false,
		requested: false,
		commitTimestampMs: commitMs,
		startedAtMs: watchStartMs,
	});
	assert.equal(passiveSince, commitMs);
	assert.equal(parseCodexReview([], [], [reaction], "head-a", passiveSince).status, "passed");

	const activeSince = resolveReactionSince({
		requestCodexReview: true,
		requested: true,
		commitTimestampMs: commitMs,
		requestTimestampMs: watchStartMs,
		startedAtMs: watchStartMs,
	});
	assert.equal(activeSince, watchStartMs);
	assert.equal(parseCodexReview([], [], [reaction], "head-a", activeSince).status, "pending");

	const state = createPrWatchState();
	assert.equal(state.hasCodexPassed("github.com/owner/repo", 46, "head-a"), false);
	state.markCodexPassed("GitHub.com/Owner/Repo", 46, "HEAD-A");
	assert.equal(state.hasCodexPassed("github.com/owner/repo", 46, "head-a"), true);
	assert.equal(state.hasCodexPassed("github.com/owner/repo", 46, "head-b"), false);
	assert.equal(state.hasCodexPassed("github.com/owner/repo", 47, "head-a"), false);
});

test("worker model resolution prefers explicit model, then env default, then Pi default", () => {
	assert.equal(resolveWorkerModel(" provider/fast ", { PI_ORCHESTRATE_DEFAULT_MODEL: "env/model" }), "provider/fast");
	assert.equal(resolveWorkerModel("  ", { PI_ORCHESTRATE_DEFAULT_MODEL: " env/model " }), "env/model");
	assert.equal(resolveWorkerModel(undefined, {}), undefined);
});

test("usage.py resolution prefers the bundled skill script, falls back to global skill dirs, and errors when missing", () => {
	const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "orchestrate-usage-test-"));
	try {
		const fakeHome = path.join(tmpRoot, "home");
		const skillRoot = path.join(tmpRoot, "skill");
		const extDir = path.join(skillRoot, "pi-extension");
		const bundledUsage = path.join(skillRoot, "scripts", "usage.py");
		const globalUsage = path.join(fakeHome, ".agents", "skills", "orchestrate", "scripts", "usage.py");
		fs.mkdirSync(extDir, { recursive: true });
		fs.mkdirSync(path.dirname(globalUsage), { recursive: true });

		assert.throws(() => resolveUsageScriptPath(extDir, {}, fakeHome), /Could not locate orchestrate usage\.py/);

		fs.writeFileSync(globalUsage, "#!/usr/bin/env python3\n");
		assert.equal(resolveUsageScriptPath(extDir, {}, fakeHome), globalUsage);

		fs.mkdirSync(path.dirname(bundledUsage), { recursive: true });
		fs.writeFileSync(bundledUsage, "#!/usr/bin/env python3\n");
		assert.equal(resolveUsageScriptPath(extDir, {}, fakeHome), bundledUsage);
	} finally {
		fs.rmSync(tmpRoot, { recursive: true, force: true });
	}
});

test("execCommand reports exit codes, timeouts, output caps and missing commands like pi.exec", async () => {
	const ok = await execCommand(process.execPath, ["-e", "process.stdout.write('out'); process.stderr.write('err'); process.exit(3)"]);
	assert.deepEqual(ok, { stdout: "out", stderr: "err", code: 3, killed: false, truncated: false });
	const slow = await execCommand(process.execPath, ["-e", "setTimeout(() => {}, 10000)"], { timeout: 200 });
	assert.equal(slow.killed, true);
	const big = await execCommand(process.execPath, ["-e", "process.stdout.write('x'.repeat(5000))"], { maxBuffer: 100 });
	assert.equal(big.truncated, true);
	assert.equal(big.stdout.length, 100);
	const missing = await execCommand("definitely-not-a-command-orchestrate", []);
	assert.equal(missing.code, 127);
	const controller = new AbortController();
	const aborted = execCommand(process.execPath, ["-e", "setTimeout(() => {}, 10000)"], { signal: controller.signal });
	controller.abort();
	assert.equal((await aborted).killed, true);
});

test("execCommand's timeout stops descendants that hold the output pipes, and does not wait for them", async () => {
	const alive = (pid) => {
		try {
			process.kill(pid, 0);
			return true;
		} catch {
			return false;
		}
	};
	const descendant = "setTimeout(() => {}, 3000)";
	// The command starts a long-lived descendant that inherits stdout, then keeps running itself.
	const running = `const c = require("node:child_process").spawn(process.execPath, ["-e", ${JSON.stringify(descendant)}], { stdio: "inherit" }); console.log("PID=" + c.pid); setTimeout(() => {}, 10000);`;
	let started = Date.now();
	const first = await execCommand(process.execPath, ["-e", running], { timeout: 300 });
	assert.equal(first.killed, true);
	assert.ok(Date.now() - started < 2000, `took ${Date.now() - started} ms`);
	const firstPid = Number(first.stdout.match(/PID=(\d+)/)?.[1]);
	await new Promise((resolve) => setTimeout(resolve, 100));
	assert.equal(alive(firstPid), false);

	// The command itself exits at once, leaving the descendant holding the pipes.
	const exiting = `const c = require("node:child_process").spawn(process.execPath, ["-e", ${JSON.stringify(descendant)}], { stdio: "inherit" }); console.log("PID=" + c.pid);`;
	started = Date.now();
	const second = await execCommand(process.execPath, ["-e", exiting], { timeout: 300 });
	assert.equal(second.killed, true);
	assert.ok(Date.now() - started < 2000, `took ${Date.now() - started} ms`);
	const secondPid = Number(second.stdout.match(/PID=(\d+)/)?.[1]);
	await new Promise((resolve) => setTimeout(resolve, 100));
	assert.equal(alive(secondPid), false);
});

test("execCommand still kills a descendant that ignores SIGTERM after the result is in", async () => {
	const alive = (pid) => {
		try {
			process.kill(pid, 0);
			return true;
		} catch {
			return false;
		}
	};
	// The command exits on SIGTERM; its descendant ignores SIGTERM and holds the output pipes.
	const stubborn = `process.on("SIGTERM", () => {}); setTimeout(() => {}, 20000);`;
	const leader = `const c = require("node:child_process").spawn(process.execPath, ["-e", ${JSON.stringify(stubborn)}], { stdio: "inherit" }); console.log("PID=" + c.pid); setTimeout(() => {}, 20000);`;
	const started = Date.now();
	const result = await execCommand(process.execPath, ["-e", leader], { timeout: 1000 });
	const pid = Number(result.stdout.match(/PID=(\d+)/)?.[1]);
	try {
		assert.equal(result.killed, true);
		assert.ok(Date.now() - started < 3000, `took ${Date.now() - started} ms`);
		assert.equal(alive(pid), true, "the descendant survived SIGTERM");
		const deadline = Date.now() + 8000;
		while (alive(pid) && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 100));
		assert.equal(alive(pid), false);
	} finally {
		try {
			process.kill(pid, "SIGKILL");
		} catch {
			// Already gone.
		}
	}
});

test("delivery usage counts each session once, even when a resumed job shares it", () => {
	const original = { jobId: "issue-7-r1", sessionId: "repo-issue-7-r1", worktreePath: "/wt" };
	const resumed = { jobId: "issue-7-r2", sessionId: "repo-issue-7-r1", sessionFile: "/s/x_repo-issue-7-r1.jsonl", worktreePath: "/wt" };
	const fresh = { jobId: "issue-7-r3", sessionId: "repo-issue-7-r2", worktreePath: "/wt" };
	const locate = (_cwd, id) => (id === "repo-issue-7-r2" ? "/s/y_repo-issue-7-r2.jsonl" : undefined);
	assert.deepEqual(sessionUsageTargets([original, resumed, fresh], ["repo-issue-7-r1", "manual"], locate), [
		"/s/x_repo-issue-7-r1.jsonl",
		"/s/y_repo-issue-7-r2.jsonl",
		"manual",
	]);
});

function fakeOwner(log, { active = true, fail } = {}) {
	const owner = {
		active,
		isActive: () => owner.active,
		handle(item) {
			if (fail) return fail(item);
			log.push(item.id);
		},
		reportError(item, error) {
			log.push(`error:${item.id}:${error.message}`);
		},
	};
	return owner;
}

test("the process registry queues deliveries without an owner and hands them to the next one", async () => {
	const registry = createProcessRegistry();
	const first = [];
	const ownerA = fakeOwner(first);
	registry.attach(ownerA);
	registry.deliver({ id: "a1" });
	assert.deepEqual(first, ["a1"]);

	// Session replacement: the old owner detaches; results arriving in the gap wait.
	ownerA.active = false;
	registry.detach(ownerA);
	registry.deliver({ id: "gap" });
	registry.deliver({ id: "status", queue: false });
	assert.equal(registry.pendingCount(), 1);

	const second = [];
	registry.attach(fakeOwner(second));
	assert.deepEqual(second, ["gap"]);
	assert.equal(registry.pendingCount(), 0);
	assert.deepEqual(first, ["a1"]);
});

test("a delivery that fails because its owner went stale is retried by the next owner; a live owner's error is reported", async () => {
	const registry = createProcessRegistry();
	const log = [];
	const stale = fakeOwner(log, {
		fail: async () => {
			stale.active = false;
			throw new Error("This extension ctx is stale");
		},
	});
	registry.attach(stale);
	registry.deliver({ id: "result" });
	await registry.settle();
	assert.equal(registry.pendingCount(), 1);
	const next = [];
	registry.attach(fakeOwner(next));
	assert.deepEqual(next, ["result"]);

	const broken = fakeOwner(log, { fail: () => { throw new Error("bug"); } });
	registry.attach(broken);
	registry.deliver({ id: "x" });
	assert.deepEqual(log, ["error:x:bug"]);
	assert.equal(registry.pendingCount(), 0);
});

test("the process registry is shared through globalThis across extension instances", () => {
	const host = {};
	assert.equal(getProcessRegistry(host), getProcessRegistry(host));
	assert.notEqual(getProcessRegistry(host), getProcessRegistry({}));
});

test("worker session dir follows PI_CODING_AGENT_SESSION_DIR, then settings sessionDir, relative to the worker cwd", () => {
	const home = "/home/u";
	assert.equal(resolveWorkerSessionDir({ env: {}, cwd: "/w", homeDir: home }), undefined);
	assert.equal(resolveWorkerSessionDir({ env: {}, settingsSessionDir: "sessions", cwd: "/w", homeDir: home }), "/w/sessions");
	assert.equal(resolveWorkerSessionDir({ env: { PI_CODING_AGENT_SESSION_DIR: "~/s" }, settingsSessionDir: "x", cwd: "/w", homeDir: home }), "/home/u/s");
});

function writeSession(dir, id, cwd) {
	fs.mkdirSync(dir, { recursive: true });
	const file = path.join(dir, `2026-11-30T00-00-00-000Z_${id}.jsonl`);
	fs.writeFileSync(file, `${JSON.stringify({ type: "session", version: 3, id, timestamp: "2026-11-30T00:00:00.000Z", cwd })}\n`);
	return file;
}

test("resume planning opens only sessions recorded for the worktree, by file path", async () => {
	const root = fs.mkdtempSync(path.join(os.tmpdir(), "orchestrate-resume-"));
	try {
		const worktree = path.join(root, "wt");
		const other = path.join(root, "other");
		fs.mkdirSync(worktree);
		fs.mkdirSync(other);
		const local = writeSession(path.join(root, "s-wt"), "repo-issue-7-r1", worktree);
		const foreign = writeSession(path.join(root, "s-other"), "repo-issue-9-r1", other);
		assert.deepEqual(readSessionHeader(local), { id: "repo-issue-7-r1", cwd: worktree });
		const sessions = [
			{ id: "repo-issue-7-r1", path: local, cwd: worktree },
			{ id: "repo-issue-9-r1", path: foreign, cwd: other },
		];
		const lookup = {
			readHeader: readSessionHeader,
			findLocal: (id) => sessions.find((s) => s.id === id && s.cwd === worktree)?.path,
			listLocal: async () => sessions.filter((s) => s.cwd === worktree),
			listAll: async () => sessions,
		};
		const plan = (sessionArg) => planResumeSession({ sessionArg, worktreePath: worktree, baseCwd: root, lookup });
		assert.deepEqual(await plan("repo-issue-7-r1"), { sessionFile: local, sessionId: "repo-issue-7-r1" });
		assert.deepEqual(await plan("repo-issue-7"), { sessionFile: local, sessionId: "repo-issue-7-r1" });
		assert.deepEqual(await plan(local), { sessionFile: local, sessionId: "repo-issue-7-r1" });
		await assert.rejects(plan("repo-issue-9-r1"), /belongs to .*other, not/);
		await assert.rejects(plan(foreign), /belongs to .*other, not/);
		await assert.rejects(plan("missing"), /No Pi session "missing"/);
	} finally {
		fs.rmSync(root, { recursive: true, force: true });
	}
});

async function git(cwd, ...args) {
	const result = await execCommand("git", args, { cwd });
	if (result.code !== 0) throw new Error(`git ${args.join(" ")}: ${result.stderr}`);
	return result.stdout.trim();
}

async function scratchRepo() {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "orchestrate-git-")));
	const origin = path.join(root, "origin.git");
	const repo = path.join(root, "repo");
	await git(root, "init", "-q", "--bare", origin);
	await git(root, "init", "-q", "-b", "main", repo);
	await git(repo, "config", "user.name", "Test");
	await git(repo, "config", "user.email", "test@example.com");
	fs.writeFileSync(path.join(repo, "a.txt"), "a\n");
	await git(repo, "add", ".");
	await git(repo, "commit", "-qm", "init");
	await git(repo, "remote", "add", "origin", origin);
	await git(repo, "push", "-q", "origin", "main");
	await git(repo, "fetch", "-q", "origin");
	return { root, repo, cleanup: () => fs.rmSync(root, { recursive: true, force: true }) };
}

test("ensureWorktree creates and reuses linked worktrees but refuses the main checkout, subdirectories and locked worktrees", async () => {
	const { root, repo, cleanup } = await scratchRepo();
	try {
		const created = await ensureWorktree({ cwd: repo, branch: "7-feature" });
		assert.equal(created.created, true);
		assert.equal(created.worktreePath, path.join(root, "repo-worktrees", "7-feature"));
		const reused = await ensureWorktree({ cwd: repo, branch: "7-feature", worktreePath: created.worktreePath });
		assert.deepEqual({ created: reused.created, branch: reused.branch }, { created: false, branch: "7-feature" });

		await assert.rejects(ensureWorktree({ cwd: repo, worktreePath: "." }), /main checkout/);
		fs.mkdirSync(path.join(created.worktreePath, "sub"));
		await assert.rejects(ensureWorktree({ cwd: repo, worktreePath: path.join(created.worktreePath, "sub") }), /inside the work tree/);
		await assert.rejects(ensureWorktree({ cwd: repo, branch: "8-other", worktreePath: created.worktreePath }), /expected "8-other"/);

		await git(repo, "worktree", "lock", "--reason", "initializing", created.worktreePath);
		await assert.rejects(ensureWorktree({ cwd: repo, worktreePath: created.worktreePath }), /locked \(initializing\)/);
		const entries = await listWorktrees(repo);
		assert.equal(entries.find((entry) => entry.path === created.worktreePath)?.locked, "initializing");
	} finally {
		cleanup();
	}
});

test("approval vouches only for a worktree just created on a new branch from the default branch", async () => {
	const { root, repo, cleanup } = await scratchRepo();
	try {
		const fresh = await ensureWorktree({ cwd: repo, branch: "9-pi" });
		assert.equal(fresh.fromBase, "origin/main");
		assert.equal(await projectApprovalProblem({ worktree: fresh }), undefined);

		const reused = await ensureWorktree({ cwd: repo, branch: "9-pi", worktreePath: fresh.worktreePath });
		assert.match(await projectApprovalProblem({ worktree: reused }), /already existed, so a worker may have written to it/);

		await git(repo, "branch", "10-old");
		const existing = await ensureWorktree({ cwd: repo, branch: "10-old" });
		assert.equal(existing.created, true);
		assert.match(await projectApprovalProblem({ worktree: existing }), /is on an existing branch/);

		await git(fresh.worktreePath, "commit", "-q", "--allow-empty", "-m", "worker");
		await git(fresh.worktreePath, "push", "-q", "origin", "9-pi");
		await git(repo, "fetch", "-q", "origin");
		const stacked = await ensureWorktree({ cwd: repo, branch: "11-stacked", baseRef: "origin/9-pi" });
		assert.match(await projectApprovalProblem({ worktree: stacked }), /created from origin\/9-pi, not from origin\/main/);

		const tip = await git(repo, "rev-parse", "origin/main");
		const bySha = await ensureWorktree({ cwd: repo, branch: "12-sha", baseRef: tip });
		assert.equal(await projectApprovalProblem({ worktree: bySha }), undefined, "the default branch's tip by commit is the same copy");

		const parentSkills = path.join(root, "repo-worktrees", ".agents", "skills");
		fs.mkdirSync(parentSkills, { recursive: true });
		const another = await ensureWorktree({ cwd: repo, branch: "13-fresh" });
		assert.equal(await projectApprovalProblem({ worktree: another }), `Pi would also load ${parentSkills}, which the main checkout does not share`);
	} finally {
		cleanup();
	}
});

test("a failed worktree add is cleaned up: partial directory, registration and the new branch at its base", async () => {
	const { root, repo, cleanup } = await scratchRepo();
	try {
		const worktreePath = path.join(root, "repo-worktrees", "9-partial");
		const baseCommit = await git(repo, "rev-parse", "origin/main");
		await git(repo, "worktree", "add", "-q", "-b", "9-partial", worktreePath, "origin/main");
		await git(repo, "worktree", "lock", "--reason", "initializing", worktreePath);
		const notes = await cleanupFailedWorktreeAdd({ repoRoot: repo, worktreePath, newBranch: "9-partial", baseCommit });
		assert.equal(fs.existsSync(worktreePath), false);
		assert.equal((await listWorktrees(repo)).some((entry) => entry.path === worktreePath), false);
		assert.equal((await execCommand("git", ["show-ref", "--verify", "--quiet", "refs/heads/9-partial"], { cwd: repo })).code, 1);
		assert.equal(notes.length, 2);
	} finally {
		cleanup();
	}
});

test("worktree list parsing keeps branch, head, lock reason and prunable state", () => {
	const entries = parseWorktreeList([
		"worktree /r", "HEAD aaa", "branch refs/heads/main", "",
		"worktree /r-worktrees/x", "HEAD bbb", "branch refs/heads/x", "locked initializing", "",
		"worktree /r-worktrees/y", "HEAD ccc", "detached", "prunable gitdir file points to non-existent location", "",
	].join("\n"));
	assert.deepEqual(entries.map((entry) => [entry.isMain, entry.branch, entry.head, entry.locked, entry.prunable]), [
		[true, "main", "aaa", undefined, false],
		[false, "x", "bbb", "initializing", false],
		[false, undefined, "ccc", undefined, true],
	]);
	assert.match(existingWorktreeProblem({ targetPath: "/r-worktrees/y", toplevel: "/r-worktrees/y", entry: entries[2] }), /prunable/);
});

test("a branch may be deleted only when pushed or merged through a PR, including squash merges with the remote branch gone", async () => {
	const { repo, cleanup } = await scratchRepo();
	try {
		await git(repo, "switch", "-q", "-c", "5-work");
		fs.writeFileSync(path.join(repo, "b.txt"), "b\n");
		await git(repo, "add", ".");
		await git(repo, "commit", "-qm", "work");
		const tip = await git(repo, "rev-parse", "HEAD");
		await git(repo, "switch", "-q", "main");
		const noPrs = async () => [];

		const unpushed = await assessBranchDeletion({ repoRoot: repo, branch: "5-work", mergedPrHeads: noPrs });
		assert.equal(unpushed.safe, false);
		assert.match(unpushed.reason, /1 commit\(s\)/);

		const squashMerged = await assessBranchDeletion({ repoRoot: repo, branch: "5-work", mergedPrHeads: async () => [tip] });
		assert.equal(squashMerged.safe, true);

		const ghDown = await assessBranchDeletion({ repoRoot: repo, branch: "5-work", mergedPrHeads: async () => { throw new Error("offline"); } });
		assert.equal(ghDown.safe, false);

		await git(repo, "push", "-q", "origin", "5-work");
		const pushed = await assessBranchDeletion({ repoRoot: repo, branch: "5-work", mergedPrHeads: noPrs });
		assert.equal(pushed.safe, true);

		assert.equal((await assessBranchDeletion({ repoRoot: repo, branch: "main", mergedPrHeads: noPrs })).safe, false);
		assert.equal((await assessBranchDeletion({ repoRoot: repo, branch: "gone", mergedPrHeads: noPrs })).missing, true);
	} finally {
		cleanup();
	}
});

const USAGE_PY = path.join(path.dirname(new URL(import.meta.url).pathname), "..", "scripts", "usage.py");
const PYTHON = fs.existsSync("/usr/bin/python3") ? "/usr/bin/python3" : "python3";

function piSession(file, id, cwd, tokens) {
	fs.mkdirSync(path.dirname(file), { recursive: true });
	const lines = [
		{ type: "session", version: 3, id, timestamp: "2026-11-30T00:00:00.000Z", cwd },
		{ type: "message", timestamp: "2026-11-30T00:00:10.000Z", message: { role: "assistant", model: "prov/model", content: [{ type: "toolCall" }], usage: { input: tokens, output: 1 } } },
	];
	fs.writeFileSync(file, lines.map((line) => JSON.stringify(line)).join("\n") + "\n");
}

function usage(args, cwd) {
	return execCommand(PYTHON, [USAGE_PY, ...args], { cwd });
}

test("usage.py finds Pi sessions where Pi stores them, without machine-specific paths", async () => {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "orchestrate-usage-")));
	const savedEnv = { HOME: process.env.HOME, PI_CODING_AGENT_DIR: process.env.PI_CODING_AGENT_DIR, PI_CODING_AGENT_SESSION_DIR: process.env.PI_CODING_AGENT_SESSION_DIR };
	try {
		const home = path.join(root, "home");
		const cloneA = path.join(root, "a", "repo");
		const cloneB = path.join(root, "b", "repo");
		fs.mkdirSync(cloneA, { recursive: true });
		fs.mkdirSync(cloneB, { recursive: true });
		process.env.HOME = home;
		delete process.env.PI_CODING_AGENT_DIR;
		delete process.env.PI_CODING_AGENT_SESSION_DIR;

		// Default agent dir ~/.pi/agent, one subfolder per cwd; the same ID in two clones is ambiguous until --cwd picks one.
		const sessions = path.join(home, ".pi", "agent", "sessions");
		piSession(path.join(sessions, "--a-repo--", "2026-11-30T00-00-00-000Z_repo-issue-1-r1.jsonl"), "repo-issue-1-r1", cloneA, 100);
		piSession(path.join(sessions, "--b-repo--", "2026-11-30T00-00-00-000Z_repo-issue-1-r1.jsonl"), "repo-issue-1-r1", cloneB, 200);
		const ambiguous = await usage(["repo-issue-1-r1"], root);
		assert.equal(ambiguous.code, 1);
		assert.match(ambiguous.stderr, /Ambiguous Pi session ID repo-issue-1-r1/);
		const picked = JSON.parse((await usage(["--cwd", cloneB, "repo-issue-1-r1"], root)).stdout);
		assert.equal(picked.aggregate.input_tokens, 200);
		assert.equal(picked.aggregate.tool_calls, 1);

		// PI_CODING_AGENT_DIR moves the agent dir.
		process.env.PI_CODING_AGENT_DIR = path.join(root, "agent");
		piSession(path.join(root, "agent", "sessions", "--x--", "2026-11-30T00-00-00-000Z_moved.jsonl"), "moved", cloneA, 7);
		assert.equal(JSON.parse((await usage(["moved"], root)).stdout).aggregate.input_tokens, 7);

		// A sessionDir setting (relative to the cwd) is a flat folder.
		fs.mkdirSync(path.join(cloneA, ".pi"));
		fs.writeFileSync(path.join(cloneA, ".pi", "settings.json"), JSON.stringify({ sessionDir: ".sessions" }));
		piSession(path.join(cloneA, ".sessions", "2026-11-30T00-00-00-000Z_flat.jsonl"), "flat", cloneA, 9);
		assert.equal(JSON.parse((await usage(["flat"], cloneA)).stdout).aggregate.input_tokens, 9);

		// PI_CODING_AGENT_SESSION_DIR wins over the setting.
		process.env.PI_CODING_AGENT_SESSION_DIR = path.join(root, "env-sessions");
		piSession(path.join(root, "env-sessions", "2026-11-30T00-00-00-000Z_envs.jsonl"), "envs", cloneA, 11);
		assert.equal(JSON.parse((await usage(["envs"], cloneA)).stdout).aggregate.input_tokens, 11);

		// The same session named by ID and by path is counted once.
		const envsFile = path.join(root, "env-sessions", "2026-11-30T00-00-00-000Z_envs.jsonl");
		const once = JSON.parse((await usage(["envs", envsFile], cloneA)).stdout);
		assert.equal(once.conversations.length, 1);
		assert.equal(once.aggregate.input_tokens, 11);

		// --allow-missing reports instead of failing.
		const partial = JSON.parse((await usage(["--allow-missing", "envs", "nope"], cloneA)).stdout);
		assert.equal(partial.conversations.length, 1);
		assert.deepEqual(partial.missing.map((entry) => entry.target), ["nope"]);
	} finally {
		for (const [key, value] of Object.entries(savedEnv)) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("usage.py finds Antigravity transcripts in every ~/.gemini app data dir that has brain/", async () => {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "orchestrate-agy-")));
	const savedHome = process.env.HOME;
	try {
		process.env.HOME = root;
		for (const [app, id, tokens] of [["antigravity", "ide-conv", 5], ["antigravity-cli", "cli-conv", 6]]) {
			const logs = path.join(root, ".gemini", app, "brain", id, ".system_generated", "logs");
			fs.mkdirSync(logs, { recursive: true });
			fs.writeFileSync(path.join(logs, "transcript.jsonl"), `${JSON.stringify({ source: "MODEL", model: "gemini-x", created_at: "2026-11-30T00:00:00Z", input_tokens: tokens, output_tokens: 1 })}\n`);
		}
		fs.mkdirSync(path.join(root, ".gemini", "config"), { recursive: true });
		const result = JSON.parse((await usage(["ide-conv", "cli-conv"], root)).stdout);
		assert.deepEqual(result.conversations.map((conversation) => conversation.input_tokens), [5, 6]);
	} finally {
		process.env.HOME = savedHome;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("the JS rules and their copies in scripts/orch.py agree", async () => {
	const header = "| Implementer model | Implementer tokens | Rework rounds | Dispatch to merge | Defects found in review | Defects found in acceptance |";
	const rule = "|---|---|---|---|---|---|";
	const record = (row, newline = "\n") => ["## Summary", "", "## Delivery record", "", header, rule, row, "", "## Notes", "x", ""].join(newline);
	const bodies = [
		[record("| | | | | 2 | |"), ["m|x", "10 (1 tool calls)", 0, "5m", null, null]],
		[record("| | | | | | |", "\r\n"), ["m", null, 1, null, "none", "0"]],
		[record("| a | | | | | |"), ["b", "2", 2, "1h", "1", "1"]],
		[`## Delivery record\n\n## Other\n${header}\n${rule}\n| | | | | | |`, ["m", "1", 0, null, null, null]],
		[record("|  |  |  |  |  |  |").replace(`${rule}\n`, rule), ["m", "1", 0, null, null, null]],
		[record("| | | | | | |"), ["m", "1", 0, null, null, null, "77 (2 turns)"]],
		[record("| | | | | | | |").replace(header, `${header} Orchestrator tokens |`).replace(rule, `${rule}---|`),
			["m", "1", 0, null, null, null, "77 (2 turns)"]],
	];
	const bot = { login: "chatgpt-codex-connector[bot]" };
	const state = (sha, status, flags = {}, user = bot, key = "code_review") =>
		({ user, body: `<!-- codex-review-state:v1 ${JSON.stringify({ [key]: { commit_sha: sha, status, ...flags } })} -->` });
	const finding = { user: bot, original_commit_id: "head", commit_id: "moved", path: "a.py", line: null, original_line: 4, body: "**P2 Badge  Fix it**\n\nMore." };
	const since = Date.parse("2026-11-28T12:00:00Z");
	const reaction = (at, user = bot) => ({ user, content: "+1", created_at: at });
	const codex = [
		[[state("previous", "completed"), state("head", "completed", {}, { login: "someone" })], [], []],
		[[state("head", "completed")], [], []],
		[[state("head", "completed", { has_any_findings: true, has_unresolved_findings: true })], [], []],
		[[state("head", "completed"), state("head", "in_progress", {}, bot, "security_review")], [], []],
		[[state("head", "failed")], [], []],
		[[], [finding, { ...finding, in_reply_to_id: 1 }, { ...finding, user: { login: "someone" } }], []],
		[[], [], [reaction("2026-11-28T12:00:10Z"), reaction("2026-11-28T11:00:00Z")]],
		[[], [], [reaction("2026-11-28T11:00:00Z"), reaction("2026-11-28T12:00:10Z", { login: "someone" })]],
		[[state("old", "completed")], [], [reaction("2026-11-28T12:00:10Z")]],
	];
	const statuses = ["passed", "skipped", "none", "findings", "failed", "pending"];
	const gates = statuses.flatMap((ci) => statuses.map((codexStatus) => [ci, codexStatus]));
	const projects = [
		"{}",
		'{"postMergeCleanup": null}',
		'{"postMergeCleanup": ["./scripts/cleanup-worktrees.sh"]}',
		'{"postMergeCleanup": ["tool", "--flag x"], "other": 1}',
		'{"postMergeCleanup": "./scripts/cleanup-worktrees.sh"}',
		'{"postMergeCleanup": []}',
		'{"postMergeCleanup": ["tool", ""]}',
		'{"postMergeCleanup": ["tool", 3]}',
		'["./scripts/cleanup-worktrees.sh"]',
		"null",
	];
	const project = (text) => {
		try {
			return parseProjectCleanup(text) ?? null;
		} catch (error) {
			return { error: error.message };
		}
	};

	const scripts = path.join(path.dirname(new URL(import.meta.url).pathname), "..", "scripts");
	const program = [
		"import json, sys",
		`sys.path.insert(0, ${JSON.stringify(scripts)})`,
		"import orch",
		"data = json.load(sys.stdin)",
		"def project(text):",
		"  try:",
		"    return orch.parse_project_cleanup(text)",
		"  except orch.OrchError as error:",
		"    return {'error': str(error)}",
		"print(json.dumps({",
		"  'bodies': [orch.fill_delivery_record(b, v)[0] for b, v in data['bodies']],",
		"  'codex': [orch.parse_codex_review(c, i, r, 'head', data['since'] / 1000) for c, i, r in data['codex']],",
		"  'gates': [orch.gate_outcome(ci, cx) for ci, cx in data['gates']],",
		"  'projects': [project(text) for text in data['projects']],",
		"}))",
	].join("\n");
	const input = JSON.stringify({ bodies, codex, gates, since, projects });
	const python = fs.existsSync("/usr/bin/python3") ? "/usr/bin/python3" : "python3";
	const { execFileSync } = await import("node:child_process");
	const py = JSON.parse(execFileSync(python, ["-B", "-c", program], { input, encoding: "utf8" }));

	assert.deepEqual(py.bodies, bodies.map(([body, values]) => fillDeliveryRecord(body, values)));
	assert.deepEqual(py.projects, projects.map(project));
	assert.deepEqual(projects.map(project).slice(2, 5), [
		["./scripts/cleanup-worktrees.sh"],
		["tool", "--flag x"],
		{ error: '.orchestrate.json: postMergeCleanup must be a list of arguments, such as ["./scripts/cleanup.sh"]' },
	]);
	assert.deepEqual(py.codex, codex.map(([comments, inline, reactions]) => parseCodexReview(comments, inline, reactions, "head", since)));
	assert.deepEqual(
		py.gates.map((gate) => ({ settled: gate.settled, gatesPassed: gate.gatesPassed, outcome: gate.settled ? gate.outcome : undefined })),
		gates.map(([ci, codexStatus]) => {
			const js = gateOutcome(ci, codexStatus);
			return { settled: js.settled, gatesPassed: js.gatesPassed, outcome: js.settled ? js.outcome : undefined };
		}),
	);
});
