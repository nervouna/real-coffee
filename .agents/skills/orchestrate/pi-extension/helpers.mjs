import { spawn } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { StringDecoder } from "node:string_decoder";

export function createMutex() {
	let tail = Promise.resolve();
	return async (operation) => {
		const previous = tail;
		let release;
		tail = new Promise((resolve) => { release = resolve; });
		await previous;
		try {
			return await operation();
		} finally {
			release();
		}
	};
}

const KILL_GRACE_MS = 5000;
const CLOSE_GRACE_MS = 500;

// Runs a command without a shell, like Pi's own exec, but without depending on an extension
// runtime: background work started by one session must keep working after /reload or /new
// invalidate that session's `pi` handle.
//
// On POSIX the command gets its own process group, and a timeout or abort signals the whole
// group: a descendant that inherited stdout or stderr (a git transport, a hook) would otherwise
// keep the pipes open, and "close" would wait for it however long it runs.
export function execCommand(command, args, options = {}) {
	const { cwd, env, timeout = 30_000, signal, maxBuffer = 16 * 1024 * 1024 } = options;
	return new Promise((resolve) => {
		const stdoutDecoder = new StringDecoder("utf8");
		const stderrDecoder = new StringDecoder("utf8");
		let stdout = "";
		let stderr = "";
		let outputBytes = 0;
		let killed = false;
		let truncated = false;
		let done = false;
		let timeoutTimer;
		let forceKillTimer;
		let closeTimer;
		let exitCode;
		let child;
		const groupKill = process.platform !== "win32";

		const finish = (code, extraStderr) => {
			if (done) return;
			done = true;
			clearTimeout(timeoutTimer);
			// A stopped command's group still gets SIGKILL when the grace runs out, after the result
			// is in: a descendant that ignores SIGTERM would otherwise outlive it.
			if (!killed || !groupAlive()) clearTimeout(forceKillTimer);
			clearTimeout(closeTimer);
			signal?.removeEventListener("abort", kill);
			stdout += stdoutDecoder.end();
			stderr += stderrDecoder.end();
			if (extraStderr) stderr += extraStderr;
			resolve({ stdout, stderr, code, killed, truncated });
		};
		// False once the group is empty; macOS answers EPERM for a group of zombies only.
		const groupAlive = () => {
			if (!groupKill || child?.pid === undefined) return false;
			try {
				process.kill(-child.pid, 0);
				return true;
			} catch {
				return false;
			}
		};
		const signalTree = (name) => {
			if (groupKill && child.pid !== undefined) {
				try {
					process.kill(-child.pid, name);
					return;
				} catch {
					// The group is gone; fall back to the child itself.
				}
			}
			if (child.exitCode === null && child.signalCode === null) child.kill(name);
		};
		// Once stopped, stop waiting for pipes a descendant may still hold.
		const finishAfterClose = () => {
			clearTimeout(closeTimer);
			closeTimer = setTimeout(() => {
				child.stdout?.destroy();
				child.stderr?.destroy();
				finish(exitCode ?? 1);
			}, CLOSE_GRACE_MS);
			closeTimer.unref?.();
		};
		function kill() {
			if (killed || !child) return;
			killed = true;
			signalTree("SIGTERM");
			if (exitCode !== undefined) finishAfterClose();
			forceKillTimer = setTimeout(() => {
				signalTree("SIGKILL");
				if (!done) finishAfterClose();
			}, KILL_GRACE_MS);
			forceKillTimer.unref?.();
		}
		const take = (chunk) => {
			if (truncated) return undefined;
			const remaining = maxBuffer - outputBytes;
			if (chunk.length <= remaining) {
				outputBytes += chunk.length;
				return chunk;
			}
			truncated = true;
			kill();
			return remaining > 0 ? chunk.subarray(0, remaining) : undefined;
		};

		try {
			child = spawn(command, args, { cwd, env, shell: false, stdio: ["ignore", "pipe", "pipe"], detached: groupKill });
		} catch (error) {
			finish(127, error instanceof Error ? error.message : String(error));
			return;
		}
		child.stdout.on("data", (chunk) => {
			const kept = take(chunk);
			if (kept) stdout += stdoutDecoder.write(kept);
		});
		child.stderr.on("data", (chunk) => {
			const kept = take(chunk);
			if (kept) stderr += stderrDecoder.write(kept);
		});
		child.on("error", (error) => finish(127, error.message));
		child.on("exit", (code) => {
			exitCode = code ?? 1;
			if (killed) finishAfterClose();
		});
		child.on("close", (code) => finish(code ?? 1));
		if (signal) {
			if (signal.aborted) kill();
			else signal.addEventListener("abort", kill, { once: true });
		}
		if (timeout > 0) timeoutTimer = setTimeout(kill, timeout);
	});
}

const REGISTRY_KEY = Symbol.for("pi-orchestrate-worker/registry/v1");

// One registry per Pi process. Each session runtime loads a new extension instance, so running
// workers, PR watches and undelivered results live here; the instance of the active session
// attaches as the owner and receives deliveries. Without an owner, deliveries wait in a queue.
export function getProcessRegistry(host = globalThis) {
	if (!host[REGISTRY_KEY]) {
		Object.defineProperty(host, REGISTRY_KEY, { value: createProcessRegistry(), configurable: true });
	}
	return host[REGISTRY_KEY];
}

export function createProcessRegistry() {
	let owner;
	const pending = [];
	const tasks = new Set();

	const track = (promise) => {
		tasks.add(promise);
		void promise.then(() => tasks.delete(promise), () => tasks.delete(promise));
		return promise;
	};
	const onFailure = (target, item, error) => {
		if (!target.isActive()) {
			// The owner went away mid-delivery: hand the item to the next owner.
			if (owner === target) owner = undefined;
			dispatch(item);
			return;
		}
		target.reportError?.(item, error);
	};
	const dispatch = (item) => {
		const target = owner;
		if (!target || !target.isActive()) {
			if (target) owner = undefined;
			if (item.queue !== false) pending.push(item);
			return;
		}
		let result;
		try {
			result = target.handle(item);
		} catch (error) {
			onFailure(target, item, error);
			return;
		}
		if (result && typeof result.then === "function") {
			track(Promise.resolve(result).catch((error) => onFailure(target, item, error)));
		}
	};

	return {
		workers: new Map(),
		watches: new Map(),
		watchSequence: 0,
		get owner() {
			return owner;
		},
		attach(next) {
			owner = next;
			while (owner === next && pending.length) dispatch(pending.shift());
		},
		detach(previous) {
			if (owner === previous) owner = undefined;
		},
		deliver: dispatch,
		pendingCount: () => pending.length,
		track,
		settle: () => Promise.allSettled([...tasks]),
	};
}

const CODEX = "chatgpt-codex-connector[bot]";

export function parseCodexReview(comments, inline, reactions, commitSha, reactionSince) {
	const findings = inline.filter((entry) => entry.user?.login === CODEX &&
		(entry.original_commit_id ?? entry.commit_id) === commitSha && !entry.in_reply_to_id)
		.map((entry) => {
			const title = entry.body.trim().split("\n", 1)[0];
			const severity = title.match(/\bP[0-4](?=\b|[-_])/i)?.[0].toUpperCase() ?? "unrated";
			const excerpt = title.replace(/!\[[^\]]*\]\([^)]*\)|<\/?sub>|\*\*/g, "").trim();
			return {
				path: entry.path,
				line: entry.line ?? entry.original_line ?? null,
				severity,
				excerpt: excerpt.slice(0, 180),
			};
		});

	const states = new Map();
	let foreignState = false;
	for (const entry of comments) {
		if (entry.user?.login !== CODEX) continue;
		const marker = entry.body.match(/<!--\s*codex-review-state:v1\s+(.*?)\s*-->/s);
		if (!marker) continue;
		try {
			const payload = JSON.parse(marker[1]);
			for (const key of ["code_review", "security_review"]) {
				const review = payload?.[key];
				if (review?.commit_sha === commitSha) states.set(key, review);
				else if (review?.commit_sha) foreignState = true;
			}
		} catch {
			continue;
		}
	}

	const reviews = [...states.values()];
	const failed = reviews.some((review) => ["failed", "error", "cancelled", "canceled"].includes(review.status));
	if (failed) return { status: "failed", findings };
	const code = states.get("code_review");
	const security = states.get("security_review");
	if (code?.status === "completed" && (!security || ["completed", "skipped"].includes(security.status))) {
		const unresolved = reviews.some((review) => review.has_unresolved_findings ||
			(review.has_any_findings && review.has_unresolved_findings !== false));
		return { status: findings.length || unresolved ? "findings" : "passed", findings };
	}
	if (!states.size && findings.length) return { status: "findings", findings };
	const approved = !states.size && !foreignState && reactions.some((entry) => entry.user?.login === CODEX &&
		entry.content === "+1" && Date.parse(entry.created_at) > reactionSince);
	return { status: approved ? "passed" : "pending", findings };
}

// CI status for one PR head. Zero checks right after a push usually means they are not
// registered yet, so it stays pending until the grace period ends, then reports "none".
export function ciStatusFromChecks(checks, { elapsedMs = 0, noChecksGraceMs = 90_000 } = {}) {
	if (checks.some((check) => check.bucket === "fail" || check.bucket === "cancel")) return "failed";
	if (!checks.length) return elapsedMs >= noChecksGraceMs ? "none" : "pending";
	if (checks.some((check) => !["pass", "skipping"].includes(check.bucket))) return "pending";
	return checks.some((check) => check.bucket === "pass") ? "passed" : "skipped";
}

export function gateOutcome(ci, codex) {
	if (ci === "failed" || codex === "failed") return { settled: true, gatesPassed: false, outcome: "gate failed" };
	if (ci === "pending" || codex === "pending") return { settled: false, gatesPassed: false };
	const ok = (status) => status === "passed" || status === "skipped";
	if (ci === "passed" && ok(codex)) return { settled: true, gatesPassed: true, outcome: "gates passed" };
	const reasons = [];
	if (ci !== "passed") reasons.push(ci === "none" ? "no CI checks reported" : `CI ${ci}`);
	if (!ok(codex)) reasons.push(codex === "findings" ? "Codex findings" : `Codex ${codex}`);
	return { settled: true, gatesPassed: false, outcome: `settled without passing (${reasons.join(", ")})` };
}

export function createReviewRounds() {
	const tracked = new Map();
	return (repo, prNumber, sha, maxRounds) => {
		const key = `${repo.toLowerCase()}#${prNumber}`;
		const commits = tracked.get(key) ?? new Map();
		const prior = commits.get(sha);
		if (prior !== undefined) return { round: prior, allowed: prior <= maxRounds };
		const round = commits.size + 1;
		if (round > maxRounds) return { round, allowed: false };
		commits.set(sha, round);
		tracked.set(key, commits);
		return { round, allowed: true };
	};
}

export function createPrWatchState() {
	const passedCodex = new Set();
	const gatesPassedHeads = new Map();
	return {
		markCodexPassed(repo, prNumber, sha) {
			passedCodex.add(prShaKey(repo, prNumber, sha));
		},
		hasCodexPassed(repo, prNumber, sha) {
			return passedCodex.has(prShaKey(repo, prNumber, sha));
		},
		markGatesPassedHead(repo, prNumber, sha) {
			gatesPassedHeads.set(prKey(repo, prNumber), sha);
		},
		getGatesPassedHead(repo, prNumber) {
			return gatesPassedHeads.get(prKey(repo, prNumber));
		},
	};
}

export function prKey(repo, prNumber) {
	return `${repo.toLowerCase()}#${prNumber}`;
}

export function prShaKey(repo, prNumber, sha) {
	return `${prKey(repo, prNumber)}@${sha.toLowerCase()}`;
}

export function resolveExpectedHeadSha(liveHeadSha, expectedHeadSha, { required = false } = {}) {
	if (!expectedHeadSha) {
		if (required) {
			throw new Error(
				"No watch_pr run passed every gate on this PR's head in this session, so there is no accepted head to merge. Pass expectedHeadSha: the commit you reviewed and accepted.",
			);
		}
		return liveHeadSha;
	}
	const normalizedExpected = expectedHeadSha.trim().toLowerCase();
	const normalizedLive = liveHeadSha.trim().toLowerCase();
	if (!/^[0-9a-f]{7,40}$/.test(normalizedExpected)) {
		throw new Error(`Invalid expectedHeadSha "${expectedHeadSha}".`);
	}
	if (!normalizedLive.startsWith(normalizedExpected)) {
		throw new Error(`PR head ${liveHeadSha} does not match expected ${expectedHeadSha}; refusing to merge.`);
	}
	return normalizedExpected.length === 40 ? normalizedExpected : liveHeadSha;
}

export const MERGE_METHODS = ["squash", "merge", "rebase"];

export function parseAllowedMergeMethods(repo) {
	const allowed = {
		squash: repo?.allow_squash_merge,
		merge: repo?.allow_merge_commit,
		rebase: repo?.allow_rebase_merge,
	};
	return Object.values(allowed).some((value) => typeof value === "boolean") ? allowed : undefined;
}

// The project's named method wins; otherwise squash if allowed, else a merge commit.
export function chooseMergeMethod(requested, allowed) {
	if (requested) {
		if (allowed && allowed[requested] === false) {
			throw new Error(`This repository does not allow ${requested} merges.`);
		}
		return requested;
	}
	if (!allowed) {
		throw new Error(
			"Could not read the repository's allowed merge methods; pass mergeMethod (the method the project's instructions name).",
		);
	}
	if (allowed.squash) return "squash";
	if (allowed.merge) return "merge";
	throw new Error(
		"The repository allows neither squash merges nor merge commits; pass mergeMethod if the project's instructions name another method.",
	);
}

// Checked in at the root of the main checkout; declares the project's own post-merge cleanup,
// which finalize_pr (and orch.py merge) run after their own: {"postMergeCleanup": ["./scripts/cleanup.sh"]}
export const PROJECT_CONFIG = ".orchestrate.json";

// The postMergeCleanup argument list in PROJECT_CONFIG's text, or undefined when it declares none.
export function parseProjectCleanup(text) {
	const config = JSON.parse(text);
	if (config === null || typeof config !== "object" || Array.isArray(config)) {
		throw new Error(`${PROJECT_CONFIG} must hold a JSON object`);
	}
	const command = config.postMergeCleanup;
	if (command === undefined || command === null) return undefined;
	if (!Array.isArray(command) || !command.length || !command.every((part) => typeof part === "string" && part)) {
		throw new Error(`${PROJECT_CONFIG}: postMergeCleanup must be a list of arguments, such as ["./scripts/cleanup.sh"]`);
	}
	return command;
}

export function reviewMarker(prNumber, sha) {
	return `<!-- orchestrate-review pr=${prNumber} head=${sha.toLowerCase()} -->`;
}

export function appendMarker(body, marker) {
	return `${body.trimEnd()}\n\n${marker}\n`;
}

export function hasMarkedComment(comments, marker) {
	return comments.some((comment) => typeof comment?.body === "string" && comment.body.includes(marker));
}

export function resolveReactionSince({
	requestCodexReview,
	requested,
	commitTimestampMs,
	requestTimestampMs,
	startedAtMs,
}) {
	if (requestCodexReview && requested) {
		return Number.isFinite(requestTimestampMs) ? requestTimestampMs : startedAtMs;
	}
	if (Number.isFinite(commitTimestampMs)) return commitTimestampMs;
	return startedAtMs;
}

const DELIVERY_HEADER = ["Implementer model", "Implementer tokens", "Rework rounds", "Dispatch to merge",
	"Defects found in review", "Defects found in acceptance", "Orchestrator tokens"];
// Tables written before the orchestrator column existed still fill their six cells.
const LEGACY_DELIVERY_COLUMNS = 6;

function cells(line) {
	return line.trim().replace(/^\||\|$/g, "").split(/(?<!\\)\|/).map((cell) => cell.trim());
}

export function fillDeliveryRecord(body, values) {
	const lines = body.split(/(?<=\n)/);
	const section = lines.findIndex((line) => /^##\s+Delivery record[ \t]*$/i.test(line.trimEnd()));
	if (section < 0) return body;
	for (let i = section + 1; i + 2 < lines.length; i++) {
		if (/^#{1,2}\s/.test(lines[i])) break;
		const header = cells(lines[i]).join("\t");
		const known = [DELIVERY_HEADER, DELIVERY_HEADER.slice(0, LEGACY_DELIVERY_COLUMNS)].find(
			(columns) => columns.join("\t") === header,
		);
		if (!known) continue;
		const rule = cells(lines[i + 1]);
		const row = lines[i + 2];
		if (rule.length !== known.length || !rule.every((cell) => /^:?-{3,}:?$/.test(cell))) continue;
		if (!row.trimStart().startsWith("|") || cells(row).length !== known.length) continue;
		const updated = cells(row).map((cell, index) => {
			if (cell || values[index] == null) return cell;
			return String(values[index]).replace(/\|/g, "\\|").replace(/\s+/g, " ").trim();
		});
		const newline = row.match(/\r?\n$/)?.[0] ?? "";
		lines[i + 2] = `| ${updated.join(" | ")} |${newline}`;
		return lines.join("");
	}
	return body;
}

// One usage target per session. A resumed job shares its session, and its session file, with the
// job it resumed, so listing every job would count that session once per round.
export function sessionUsageTargets(jobs, sessionIds = [], locate) {
	const bySession = new Map();
	for (const job of jobs) {
		const entries = bySession.get(job.sessionId) ?? [];
		entries.push(job);
		bySession.set(job.sessionId, entries);
	}
	const targets = [];
	for (const [sessionId, sessionJobs] of bySession) {
		const withFile = sessionJobs.find((job) => job.sessionFile);
		targets.push(withFile?.sessionFile ?? locate?.(sessionJobs[0].worktreePath, sessionId) ?? sessionId);
	}
	for (const sessionId of sessionIds) {
		if (!bySession.has(sessionId)) targets.push(sessionId);
	}
	return [...new Set(targets)];
}

export function resolveWorkerModel(requestedModel, env = process.env) {
	const explicit = requestedModel?.trim();
	if (explicit) return explicit;
	const configured = env.PI_ORCHESTRATE_DEFAULT_MODEL?.trim();
	return configured || undefined;
}

export function resolveUsageScriptPath(extensionDir, env = process.env, homeDir = os.homedir()) {
	const candidates = [
		path.resolve(extensionDir, "../scripts/usage.py"),
		path.join(homeDir, ".agents", "skills", "orchestrate", "scripts", "usage.py"),
	];
	const piAgentDir = env.PI_CODING_AGENT_DIR?.trim();
	if (piAgentDir) {
		candidates.push(path.join(expandTilde(piAgentDir, homeDir), "skills", "orchestrate", "scripts", "usage.py"));
	}
	candidates.push(path.join(homeDir, ".pi", "agent", "skills", "orchestrate", "scripts", "usage.py"));
	for (const candidate of candidates) {
		if (fs.existsSync(candidate)) return candidate;
	}
	throw new Error(`Could not locate orchestrate usage.py. Checked: ${candidates.join(", ")}`);
}

export function expandTilde(rawPath, homeDir = os.homedir()) {
	if (rawPath === "~") return homeDir;
	if (rawPath.startsWith("~/")) return path.join(homeDir, rawPath.slice(2));
	return rawPath;
}

// Where a `pi` child started in `cwd` looks for sessions: PI_CODING_AGENT_SESSION_DIR, else
// the merged settings `sessionDir` (both relative to the child's cwd), else Pi's default
// per-cwd folder under the agent dir (undefined here).
export function resolveWorkerSessionDir({ env = process.env, settingsSessionDir, cwd, homeDir = os.homedir() }) {
	const raw = env.PI_CODING_AGENT_SESSION_DIR || settingsSessionDir;
	if (!raw) return undefined;
	return path.resolve(cwd, expandTilde(raw, homeDir));
}

export function samePath(left, right) {
	const canonical = (value) => {
		const resolved = path.resolve(value);
		try {
			return fs.realpathSync(resolved);
		} catch {
			return resolved;
		}
	};
	return canonical(left) === canonical(right);
}

export function readSessionHeader(file) {
	let handle;
	try {
		handle = fs.openSync(file, "r");
		const buffer = Buffer.alloc(1024 * 1024);
		const bytes = fs.readSync(handle, buffer, 0, buffer.length, 0);
		const firstLine = buffer.subarray(0, bytes).toString("utf8").split("\n", 1)[0];
		const header = JSON.parse(firstLine);
		if (header?.type !== "session" || typeof header.id !== "string") return undefined;
		return { id: header.id, cwd: typeof header.cwd === "string" ? header.cwd : "" };
	} catch {
		return undefined;
	} finally {
		if (handle !== undefined) fs.closeSync(handle);
	}
}

export function looksLikeSessionPath(sessionArg) {
	return sessionArg.includes("/") || sessionArg.includes("\\") || sessionArg.endsWith(".jsonl");
}

// Resolve the session a resumed worker opens to a file whose recorded cwd is the worktree.
// Pi would otherwise prompt on stdin ("Fork this session into current directory?") for a
// session from another cwd, eat the first line of the brief and exit 0; and opening a session
// file by path runs Pi in the cwd recorded in that file.
export async function planResumeSession({ sessionArg, worktreePath, baseCwd, lookup }) {
	if (looksLikeSessionPath(sessionArg)) {
		const file = path.resolve(baseCwd, expandTilde(sessionArg));
		const header = await lookup.readHeader(file);
		if (!header) throw new Error(`Not a readable Pi session file: ${file}`);
		if (!header.cwd || !samePath(header.cwd, worktreePath)) {
			throw new Error(
				`Session file ${file} belongs to ${header.cwd || "an unknown directory"}, not ${worktreePath}. Resume it with that worktreePath, or dispatch_worker with a fresh sessionId.`,
			);
		}
		return { sessionFile: file, sessionId: header.id };
	}
	const exact = await lookup.findLocal(sessionArg);
	if (exact) return { sessionFile: exact, sessionId: sessionArg };
	const local = (await lookup.listLocal()).filter((session) => session.id.startsWith(sessionArg));
	if (local.length === 1) return { sessionFile: local[0].path, sessionId: local[0].id };
	if (local.length > 1) {
		throw new Error(`Session prefix "${sessionArg}" matches ${local.length} sessions in ${worktreePath}; pass the full session ID.`);
	}
	const elsewhere = (await lookup.listAll()).filter((session) => session.id.startsWith(sessionArg));
	if (elsewhere.length) {
		const owners = [...new Set(elsewhere.map((session) => session.cwd || "an unknown directory"))];
		throw new Error(
			`Pi session "${sessionArg}" belongs to ${owners.join(", ")}, not ${worktreePath}. Resume it with that worktreePath, or dispatch_worker with a fresh sessionId.`,
		);
	}
	throw new Error(
		`No Pi session "${sessionArg}" found for ${worktreePath}. A worker that failed before its prompt was recorded leaves no session; dispatch a fresh worker instead.`,
	);
}
