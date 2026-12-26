// Drives the extension the way Pi does (session_start / tool calls / session_shutdown) with a fake
// `pi` handle and a fake worker binary. Needs Pi installed globally (npm i -g
// @earendil-works/pi-coding-agent); skipped otherwise.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import test from "node:test";

const HERE = path.dirname(new URL(import.meta.url).pathname);

function findPi() {
	try {
		const root = execFileSync("npm", ["root", "-g"], { encoding: "utf8" }).trim();
		const pkg = path.join(root, "@earendil-works", "pi-coding-agent");
		return fs.existsSync(path.join(pkg, "package.json")) ? pkg : undefined;
	} catch {
		return undefined;
	}
}

const PI = process.env.PI_TEST_PACKAGE || findPi();

function setupSandbox() {
	const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "orchestrate-runtime-")));
	const modules = path.join(root, "node_modules");
	fs.mkdirSync(path.join(modules, "@earendil-works"), { recursive: true });
	const resolveDep = (name) => [path.join(PI, "node_modules", name), path.join(PI, "..", "..", name)].find((p) => fs.existsSync(p));
	fs.symlinkSync(PI, path.join(modules, "@earendil-works", "pi-coding-agent"));
	for (const dep of ["@earendil-works/pi-ai", "@earendil-works/pi-tui", "typebox"]) {
		fs.symlinkSync(resolveDep(dep), path.join(modules, dep));
	}
	const ext = path.join(root, "ext");
	fs.mkdirSync(ext);
	for (const file of fs.readdirSync(HERE)) {
		if (/\.(ts|mjs|json)$/.test(file) && !file.endsWith(".test.mjs")) fs.copyFileSync(path.join(HERE, file), path.join(ext, file));
	}
	fs.mkdirSync(path.join(root, "scripts"));
	fs.copyFileSync(path.join(HERE, "..", "scripts", "usage.py"), path.join(root, "scripts", "usage.py"));
	fs.copyFileSync(path.join(HERE, "..", "scripts", "orch.py"), path.join(root, "scripts", "orch.py"));
	const fakePi = path.join(root, "fake-pi.mjs");
	fs.writeFileSync(fakePi, `let input = "";
process.stdin.on("data", (c) => { input += c; });
process.stdin.on("end", () => {
	process.stdout.write("fake worker args=" + process.argv.slice(2).join(" ") + " first=" + input.split("\\n")[0] + "\\n");
	setTimeout(() => process.exit(0), Number(process.env.FAKE_PI_SLEEP_MS ?? 300));
});
`);
	const git = (cwd, ...args) => execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
	const repo = path.join(root, "repo");
	git(root, "init", "-q", "--bare", "origin.git");
	git(root, "init", "-q", "-b", "main", "repo");
	fs.writeFileSync(path.join(repo, "a.txt"), "a\n");
	git(repo, "add", ".");
	git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "init");
	git(repo, "remote", "add", "origin", path.join(root, "origin.git"));
	git(repo, "push", "-q", "origin", "main");
	git(repo, "fetch", "-q", "origin");
	return { root, ext, repo, fakePi };
}

function fakePiApi(name) {
	const handlers = {};
	const tools = {};
	const log = [];
	let stale = false;
	const guard = () => {
		if (stale) throw new Error(`${name}: This extension ctx is stale after session replacement or reload.`);
	};
	return {
		log,
		tools,
		markStale: () => { stale = true; },
		on(event, fn) { (handlers[event] ??= []).push(fn); },
		registerTool(def) { tools[def.name] = def; },
		registerMessageRenderer() {},
		sendMessage(message, options) { guard(); log.push({ customType: message.customType, content: message.content, options }); },
		appendEntry(customType, data) { guard(); log.push({ customType, data }); },
		async emit(event, payload, ctx) {
			for (const fn of handlers[event] ?? []) await fn(payload, ctx);
		},
	};
}

// A stand-in for `gh`: answers the calls the PR tools make from a JSON state file and logs them.
const GH_SHIM = `#!/usr/bin/env node
const fs = require("node:fs");
const file = process.env.GH_SHIM_STATE;
const state = JSON.parse(fs.readFileSync(file, "utf8"));
const args = process.argv.slice(2);
fs.appendFileSync(file + ".log", JSON.stringify(args) + "\\n");
const save = () => fs.writeFileSync(file, JSON.stringify(state));
const out = (value) => { process.stdout.write(JSON.stringify(value)); process.exit(0); };
const flag = (name) => args[args.indexOf(name) + 1];
const [cmd, sub] = args;
if (cmd === "repo" && sub === "view") out({ nameWithOwner: "owner/repo", url: "https://github.com/owner/repo" });
if (cmd === "pr" && sub === "view") {
	if (!/^\\d+$/.test(args[2] ?? "")) { process.stderr.write("no pull requests found"); process.exit(1); }
	out(state.pr);
}
if (cmd === "pr" && sub === "checks") {
	if (!state.checks.length) { process.stderr.write("no checks reported on the '" + state.pr.headRefName + "' branch"); process.exit(1); }
	out(state.checks);
}
if (cmd === "pr" && sub === "comment") { state.comments.push({ body: flag("--body") }); save(); process.exit(0); }

if (cmd === "pr" && sub === "list") out([]);
if (cmd === "pr" && sub === "merge") {
	if (state.failMerge) { state.failMerge = false; save(); process.stderr.write("GraphQL: Base branch was modified"); process.exit(1); }
	state.pr.state = "MERGED"; state.mergedWith = args.find((a) => ["--squash", "--merge", "--rebase"].includes(a)); save(); process.exit(0);
}
if (cmd === "pr" && sub === "edit" && flag("--base")) {
	const stacked = (state.stacked ?? []).find((p) => String(p.number) === args[2]);
	if (stacked) { stacked.baseRefName = flag("--base"); save(); process.exit(0); }
}
if (cmd === "pr" && sub === "edit") { state.pr.body = flag("--body"); save(); process.exit(0); }
if (cmd === "api" && sub === "graphql") {
	out([{ data: { repository: { policy: { text: JSON.stringify({ codexReview: false }) },
		pullRequest: { reviewThreads: { nodes: [], pageInfo: { hasNextPage: false } } } } } }]);
}
if (cmd === "api") {
	const endpoint = args.find((a) => a.startsWith("repos/"));
	if (args.includes("DELETE")) { state.deletedRefs = [...(state.deletedRefs ?? []), endpoint.split("/").pop()]; save(); process.exit(0); }
	const stackedQuery = endpoint.match(/\\/pulls\\?state=open&base=([^&]+)/);
	if (stackedQuery) out([(state.stacked ?? []).filter((p) => p.baseRefName === decodeURIComponent(stackedQuery[1]))]);
	if (endpoint === "repos/owner/repo") out(state.repo);
	if (/\\/issues\\/\\d+\\/comments/.test(endpoint)) out([state.comments]);
	if (/\\/(pulls\\/\\d+\\/comments|issues\\/\\d+\\/reactions)/.test(endpoint)) out([[]]);
	if (/\\/commits\\//.test(endpoint)) out({ commit: { committer: { date: "2026-11-30T00:00:00Z" } } });
}
process.stderr.write("gh shim: unhandled " + args.join(" "));
process.exit(2);
`;

function installGhShim(root, state) {
	const bin = path.join(root, "bin");
	fs.mkdirSync(bin, { recursive: true });
	fs.writeFileSync(path.join(bin, "gh"), GH_SHIM, { mode: 0o755 });
	const stateFile = path.join(root, "gh-state.json");
	fs.writeFileSync(stateFile, JSON.stringify(state));
	process.env.PATH = `${bin}${path.delimiter}${process.env.PATH}`;
	process.env.GH_SHIM_STATE = stateFile;
	return {
		read: () => JSON.parse(fs.readFileSync(stateFile, "utf8")),
		update: (patch) => fs.writeFileSync(stateFile, JSON.stringify({ ...JSON.parse(fs.readFileSync(stateFile, "utf8")), ...patch })),
		calls: () => (fs.existsSync(`${stateFile}.log`) ? fs.readFileSync(`${stateFile}.log`, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []),
	};
}

const alive = (pid) => {
	try {
		process.kill(pid, 0);
		return true;
	} catch {
		return false;
	}
};

async function waitFor(predicate, ms = 15_000) {
	const end = Date.now() + ms;
	while (!predicate()) {
		if (Date.now() > end) throw new Error("timed out waiting");
		await new Promise((resolve) => setTimeout(resolve, 50));
	}
}

test("workers survive session replacement, results reach the active session, and quitting stops them", { skip: !PI && "Pi is not installed globally" }, async () => {
	const { root, ext, repo, fakePi } = setupSandbox();
	const savedArgv1 = process.argv[1];
	const savedSleep = process.env.FAKE_PI_SLEEP_MS;
	process.argv[1] = fakePi;
	const ctx = { cwd: repo, hasUI: false, sessionManager: { getBranch: () => [], getEntries: () => [] } };
	try {
		const factory = (await import(path.join(ext, "index.ts"))).default;

		const a = fakePiApi("A");
		factory(a);
		await a.emit("session_start", { reason: "startup" }, ctx);
		process.env.FAKE_PI_SLEEP_MS = "1500";
		const first = await a.tools.dispatch_worker.execute("1", { prompt: "Brief line one\nmore", branch: "7-x", issue: 7 }, undefined, undefined, ctx);
		await a.emit("session_shutdown", { reason: "reload" }, ctx);
		a.markStale();
		assert.ok(alive(first.details.job.pid), "a /reload must not kill the worker");

		const b = fakePiApi("B");
		factory(b);
		await b.emit("session_start", { reason: "reload" }, ctx);
		const running = await b.tools.list_workers.execute("2", { includeFinished: false });
		assert.match(running.content[0].text, /issue-7-r1: running/);
		await waitFor(() => b.log.some((entry) => entry.customType === "worker-result"));
		const delivered = b.log.find((entry) => entry.customType === "worker-result");
		assert.match(delivered.content, /Worker issue-7-r1 completed/);
		assert.match(delivered.content, /first=Brief line one/);
		assert.equal(a.log.length, 0);

		// A worker that exits while no session is attached is delivered by the next session_start.
		process.env.FAKE_PI_SLEEP_MS = "200";
		const second = await b.tools.dispatch_worker.execute("3", { prompt: "second", branch: "8-y", issue: 8 }, undefined, undefined, ctx);
		await b.emit("session_shutdown", { reason: "new" }, ctx);
		b.markStale();
		await waitFor(() => !alive(second.details.job.pid));
		await new Promise((resolve) => setTimeout(resolve, 200));
		const c = fakePiApi("C");
		factory(c);
		await c.emit("session_start", { reason: "new" }, ctx);
		await waitFor(() => c.log.some((entry) => entry.customType === "worker-result" && /issue-8-r1/.test(entry.content)));

		// resume_worker refuses a session recorded for another directory before spawning anything.
		const foreign = path.join(root, "foreign.jsonl");
		fs.writeFileSync(foreign, `${JSON.stringify({ type: "session", version: 3, id: "other", timestamp: "t", cwd: repo })}\n`);
		const worktree = path.join(root, "repo-worktrees", "7-x");
		await assert.rejects(
			c.tools.resume_worker.execute("4", { message: "fix", sessionId: foreign, worktreePath: worktree }, undefined, undefined, ctx),
			/belongs to .*repo, not/,
		);

		// Quitting Pi stops running workers and delivers nothing.
		process.env.FAKE_PI_SLEEP_MS = "20000";
		const third = await c.tools.dispatch_worker.execute("5", { prompt: "third", branch: "9-z", issue: 9 }, undefined, undefined, ctx);
		const before = c.log.length;
		await c.emit("session_shutdown", { reason: "quit" }, ctx);
		assert.equal(alive(third.details.job.pid), false);
		assert.equal(c.log.length, before);
	} finally {
		process.argv[1] = savedArgv1;
		if (savedSleep === undefined) delete process.env.FAKE_PI_SLEEP_MS;
		else process.env.FAKE_PI_SLEEP_MS = savedSleep;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("approveProject passes --approve only on a fresh worktree from the default branch, and rework never inherits it", { skip: !PI && "Pi is not installed globally" }, async () => {
	const { root, ext, repo, fakePi } = setupSandbox();
	const savedArgv1 = process.argv[1];
	const savedSleep = process.env.FAKE_PI_SLEEP_MS;
	process.argv[1] = fakePi;
	process.env.FAKE_PI_SLEEP_MS = "100";
	const ctx = { cwd: repo, hasUI: false, sessionManager: { getBranch: () => [], getEntries: () => [] } };
	try {
		const factory = (await import(path.join(ext, "index.ts"))).default;
		const api = fakePiApi("A");
		factory(api);
		await api.emit("session_start", { reason: "startup" }, ctx);
		const results = () => api.log.filter((entry) => entry.customType === "worker-result");

		const first = await api.tools.dispatch_worker.execute("1", { prompt: "brief", branch: "7-x", issue: 7, approveProject: true }, undefined, undefined, ctx);
		await waitFor(() => results().length === 1);
		assert.match(results()[0].content, /args=.* --approve/);

		const worktree = first.details.job.worktreePath;
		await assert.rejects(
			api.tools.dispatch_worker.execute("2", { prompt: "again", worktreePath: worktree, approveProject: true }, undefined, undefined, ctx),
			/Refusing --approve: .*already existed.*Nothing was started/,
		);

		const session = path.join(root, "worker.jsonl");
		fs.writeFileSync(session, `${JSON.stringify({ type: "session", version: 3, id: "w", timestamp: "t", cwd: worktree })}\n`);
		const resume = (extra) => api.tools.resume_worker.execute("3", { message: "fix", jobId: first.details.job.jobId, sessionId: session, ...extra }, undefined, undefined, ctx);
		await assert.rejects(resume({ approveProject: true }), /Refusing --approve: a resumed worktree holds a worker's writes/);
		assert.equal(results().length, 1, "a refused run starts no worker");

		await resume({});
		await waitFor(() => results().length === 2);
		assert.doesNotMatch(results()[1].content, /--approve/, "rework does not inherit approveProject");
		await api.emit("session_shutdown", { reason: "quit" }, ctx);
	} finally {
		process.argv[1] = savedArgv1;
		if (savedSleep === undefined) delete process.env.FAKE_PI_SLEEP_MS;
		else process.env.FAKE_PI_SLEEP_MS = savedSleep;
		fs.rmSync(root, { recursive: true, force: true });
	}
});

test("PR tools: gate outcomes, merge refusal before writes, one review per head, allowed merge method, safe cleanup", { skip: !PI && "Pi is not installed globally" }, async () => {
	const { root, ext, repo } = setupSandbox();
	const savedPath = process.env.PATH;
	const savedState = process.env.GH_SHIM_STATE;
	const git = (cwd, ...args) => execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
	const id = ["-c", "user.name=t", "-c", "user.email=t@example.com"];
	const ctx = { cwd: repo, hasUI: false, sessionManager: { getBranch: () => [], getEntries: () => [] } };
	try {
		// A PR branch with one commit, pushed, checked out in its own worktree.
		const prWorktree = path.join(root, "repo-worktrees", "10-pr");
		git(repo, "worktree", "add", "-q", "-b", "10-pr", prWorktree, "origin/main");
		fs.writeFileSync(path.join(prWorktree, "pr.txt"), "pr\n");
		git(prWorktree, "add", ".");
		git(prWorktree, ...id, "commit", "-qm", "pr work");
		git(prWorktree, "push", "-q", "origin", "10-pr");

		// main moves on; sync_pr_branch merges it into the PR branch without rebasing and pushes.
		fs.writeFileSync(path.join(repo, "main.txt"), "main\n");
		git(repo, "add", ".");
		git(repo, ...id, "commit", "-qm", "main moves");
		git(repo, "push", "-q", "origin", "main");
		const factory = (await import(path.join(ext, "index.ts"))).default;
		const pi = fakePiApi("P");
		factory(pi);
		await pi.emit("session_start", { reason: "startup" }, ctx);
		git(prWorktree, "config", "user.name", "t");
		git(prWorktree, "config", "user.email", "t@example.com");
		const synced = await pi.tools.sync_pr_branch.execute("s", { worktreePath: prWorktree }, undefined, undefined, ctx);
		const head = git(prWorktree, "rev-parse", "HEAD");
		assert.equal(synced.details.commitSha, head);
		assert.equal(git(repo, "rev-parse", "origin/10-pr"), head);
		git(prWorktree, "merge-base", "--is-ancestor", "origin/main", "HEAD");

		const shim = installGhShim(root, {
			pr: { number: 10, headRefOid: head, headRefName: "10-pr", baseRefName: "main", isCrossRepository: false, state: "OPEN", body: "## Summary\n" },
			checks: [],
			comments: [],
			repo: { allow_squash_merge: false, allow_merge_commit: true, allow_rebase_merge: false },
			failMerge: true,
			stacked: Array.from({ length: 35 }, (_, i) => ({ number: 15 + i, baseRefName: "10-pr" })),
		});

		// No CI checks after the grace period settles the watch without passing it.
		await pi.tools.watch_pr.execute("w1", { prNumber: 10, noChecksGraceSeconds: 0, pollIntervalSeconds: 1 }, undefined, undefined, ctx);
		await waitFor(() => pi.log.some((entry) => entry.customType === "pr-gate-result"));
		const settled = pi.log.find((entry) => entry.customType === "pr-gate-result");
		assert.match(settled.content, /settled without passing \(no CI checks reported\)/);

		// Without a gates-passed head, finalize_pr refuses before writing anything.
		await assert.rejects(pi.tools.finalize_pr.execute("f0", { prNumber: 10 }, undefined, undefined, ctx), /Pass expectedHeadSha/);
		const writes = (calls) => calls.filter((call) => call[0] === "pr" && ["comment", "edit", "merge"].includes(call[1]));
		await assert.rejects(pi.tools.finalize_pr.execute("blocked", { prNumber: 10, expectedHeadSha: head }, undefined, undefined, ctx), /Merge blocked/);
		assert.deepEqual(writes(shim.calls()), []);
		shim.update({ checks: [{ bucket: "pass", name: "UI" }, { bucket: "skipping", name: "Rust Core" }] });

		// The project's declared post-merge cleanup runs in the main checkout, only after a confirmed merge.
		const marker = path.join(root, "post-merge.json");
		const hook = "require('fs').writeFileSync(process.argv[1], JSON.stringify({ pr: process.env.ORCH_PR, branch: process.env.ORCH_BRANCH, cwd: process.cwd() }))";
		fs.writeFileSync(path.join(repo, ".orchestrate.json"), JSON.stringify({ postMergeCleanup: [process.execPath, "-e", hook, marker] }));

		// A failed merge posts the review once; the retry does not repeat it and merges with the allowed method.
		const review = "## Orchestrator review: accepted";
		await assert.rejects(
			pi.tools.finalize_pr.execute("f1", { prNumber: 10, expectedHeadSha: head, reviewBody: review }, undefined, undefined, ctx),
			/Merge not confirmed/,
		);
		assert.equal(shim.read().stacked[0].baseRefName, "10-pr", "a failed merge must not move stacked PRs");
		assert.equal(fs.existsSync(marker), false, "no project cleanup before the merge is confirmed");
		const done = await pi.tools.finalize_pr.execute("f2", { prNumber: 10, expectedHeadSha: head, reviewBody: review }, undefined, undefined, ctx);
		const state = shim.read();
		assert.ok(state.stacked.every((stacked) => stacked.baseRefName === "main"), "every stacked PR moves, beyond the first 30");
		assert.deepEqual(state.deletedRefs, ["10-pr"]);
		assert.equal(state.comments.length, 1);
		assert.equal(state.mergedWith, "--merge");
		assert.match(done.content[0].text, /already posted; not posted again/);
		assert.equal(fs.existsSync(prWorktree), false);
		assert.match(done.content[0].text, /Ran the project's post-merge cleanup/);
		assert.deepEqual(JSON.parse(fs.readFileSync(marker, "utf8")), { pr: "10", branch: "10-pr", cwd: repo });

		// Passing checks pass the gates, so finalize_pr may default to that head.
		shim.update({ checks: [{ bucket: "pass", name: "test", link: "" }], pr: { ...state.pr, state: "OPEN", number: 11, headRefName: "11-next" } });
		await pi.tools.watch_pr.execute("w2", { prNumber: 11, pollIntervalSeconds: 1 }, undefined, undefined, ctx);
		await waitFor(() => pi.log.filter((entry) => entry.customType === "pr-gate-result").length === 2);
		assert.match(pi.log.filter((entry) => entry.customType === "pr-gate-result")[1].content, /: gates passed/);

		// cleanup_worktree keeps unpushed work unless told to discard it.
		const local = path.join(root, "repo-worktrees", "12-local");
		git(repo, "worktree", "add", "-q", "-b", "12-local", local, "origin/main");
		fs.writeFileSync(path.join(local, "x.txt"), "x\n");
		git(local, "add", ".");
		git(local, ...id, "commit", "-qm", "unpushed");
		await assert.rejects(
			pi.tools.cleanup_worktree.execute("c1", { worktreePath: local, deleteBranch: true }, undefined, undefined, ctx),
			/on no remote and in no merged PR.*Nothing was removed/,
		);
		assert.ok(fs.existsSync(local));
		const discarded = await pi.tools.cleanup_worktree.execute("c2", { worktreePath: local, deleteBranch: true, discardUnpushed: true }, undefined, undefined, ctx);
		assert.match(discarded.content[0].text, /unpushed commits discarded/);
		assert.equal(fs.existsSync(local), false);

		await pi.emit("session_shutdown", { reason: "quit" }, ctx);
	} finally {
		process.env.PATH = savedPath;
		if (savedState === undefined) delete process.env.GH_SHIM_STATE;
		else process.env.GH_SHIM_STATE = savedState;
		fs.rmSync(root, { recursive: true, force: true });
	}
});
