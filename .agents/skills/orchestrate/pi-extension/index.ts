import { type ChildProcess, spawn } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { StringEnum } from "@earendil-works/pi-ai";
import {
	type ExtensionAPI,
	type ExtensionContext,
	formatSize,
	getAgentDir,
	SessionManager,
	SettingsManager,
	truncateHead,
	truncateTail,
} from "@earendil-works/pi-coding-agent";
import { Box, Text } from "@earendil-works/pi-tui";
import { Type } from "typebox";
import { commandRunner, resolveRepository } from "./commands.ts";
import {
	createMutex,
	createPrWatchState,
	getProcessRegistry,
	planResumeSession,
	readSessionHeader,
	resolveWorkerModel,
	resolveWorkerSessionDir,
} from "./helpers.mjs";
import { registerPrDelivery, workerMetadata } from "./pr-delivery.ts";
import { type PrWatchItem, registerPrWatch } from "./pr-watch.ts";
import {
	assessBranchDeletion,
	canonicalizePath,
	DEFAULT_BASE_REF,
	deleteLocalBranch,
	ensureWorktree,
	findRepoRoot,
	listWorktrees,
	projectApprovalProblem,
	removeWorktree,
	sanitizeSegment,
	stripLeadingAt,
} from "./worktree.ts";

const WORKER_CHILD_ENV = "PI_ORCHESTRATE_WORKER_CHILD";
const DEFAULT_MODEL_DISPLAY = "(Pi default)";
const WORKER_RESULT_CUSTOM_TYPE = "worker-result";
const STATUS_KEY = "orchestrate-worker";
const KILL_GRACE_MS = 5000;
const SHUTDOWN_GRACE_MS = 2000;
const MAX_CAPTURE_BYTES = 2 * 1024 * 1024;
const INLINE_STDOUT_MAX_LINES = 250;
const INLINE_STDOUT_MAX_BYTES = 20 * 1024;
const INLINE_STDERR_MAX_LINES = 80;
const INLINE_STDERR_MAX_BYTES = 8 * 1024;
const SESSION_ID_PATTERN = /^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$/;

const THINKING_LEVELS = ["off", "minimal", "low", "medium", "high", "xhigh", "max"] as const;

type WorkerStatus = "running" | "completed" | "failed" | "killed" | "interrupted";

interface WorkerJob {
	jobId: string;
	issue?: string;
	branch?: string;
	model: string;
	thinking?: string;
	tools?: string;
	approveProject?: boolean;
	sessionId: string;
	sessionFile?: string;
	worktreePath: string;
	pid?: number;
	status: WorkerStatus;
	startedAt: number;
	endedAt?: number;
	exitCode: number | null;
	terminationSignal: NodeJS.Signals | null;
	logFile: string;
	errorMessage?: string;
	resumedFrom?: string;
}

interface WorkerResultDetails {
	job: WorkerJob;
	durationMs: number;
	outputPreview: string;
	stdoutTruncated: boolean;
	stderrPresent: boolean;
	metadata?: Awaited<ReturnType<typeof workerMetadata>>;
}

type Capture = ReturnType<typeof createBoundedCapture>;

// A worker process tracked in the process registry. Its event handlers touch only this record
// and the registry, never a session's `pi` or `ctx`, so it keeps running across session
// replacement and its result reaches whichever session is active when it exits.
interface WorkerRecord {
	job: WorkerJob;
	child: ChildProcess;
	stdout: Capture;
	stderr: Capture;
	waitForClose: Promise<void>;
	exited: boolean;
	stopRequested?: "user" | "quit";
	killTimer?: ReturnType<typeof setTimeout>;
}

type RegistryItem =
	| { kind: "worker-exit"; jobId: string }
	| { kind: "status"; queue: false }
	| PrWatchItem;

interface ProcessRegistry {
	workers: Map<string, WorkerRecord>;
	watches: Map<string, { stop: () => void; prNumber: number }>;
	watchSequence: number;
	attach(owner: RegistryOwner): void;
	detach(owner: RegistryOwner): void;
	deliver(item: RegistryItem): void;
	track<T>(promise: Promise<T>): Promise<T>;
	settle(): Promise<unknown>;
}

interface RegistryOwner {
	isActive(): boolean;
	handle(item: RegistryItem): unknown;
	reportError(item: RegistryItem, error: unknown): void;
}

function getPiInvocation(args: string[]): { command: string; args: string[] } {
	const currentScript = process.argv[1];
	// Bun-compiled binaries expose an embedded virtual entry in argv[1] that fs.existsSync resolves.
	const isBunVirtualScript =
		currentScript !== undefined &&
		(currentScript.startsWith("/$bunfs/root/") || /^[A-Za-z]:[\\/]~BUN[\\/]root[\\/]/.test(currentScript));
	if (currentScript && !isBunVirtualScript && fs.existsSync(currentScript)) {
		return { command: process.execPath, args: [currentScript, ...args] };
	}

	const execName = path.basename(process.execPath).toLowerCase();
	const isGenericRuntime = /^(node|bun)(\.exe)?$/.test(execName);
	if (!isGenericRuntime) {
		return { command: process.execPath, args };
	}

	return { command: "pi", args };
}

function validateSessionId(sessionId: string): string {
	const trimmed = sessionId.trim();
	if (!SESSION_ID_PATTERN.test(trimmed)) {
		throw new Error(
			`Invalid sessionId "${sessionId}". Use letters, numbers, ".", "_", and "-", starting and ending with a letter or number.`,
		);
	}
	return trimmed;
}

function normalizeIssue(issue: number | string | undefined): string | undefined {
	if (issue === undefined) return undefined;
	const text = String(issue).trim().replace(/^#/, "");
	return text || undefined;
}

function formatDuration(ms: number): string {
	const totalSeconds = Math.max(0, ms / 1000);
	if (totalSeconds < 60) {
		return `${totalSeconds.toFixed(1)}s`;
	}
	const minutes = Math.floor(totalSeconds / 60);
	const seconds = Math.round(totalSeconds % 60);
	return `${minutes}m${seconds}s`;
}

function createLogFilePath(jobId: string): string {
	const logDir = path.join(os.tmpdir(), "pi-orchestrate-workers");
	fs.mkdirSync(logDir, { recursive: true });
	const safeJob = sanitizeSegment(jobId);
	const stamp = new Date().toISOString().replace(/[:.]/g, "-");
	return path.join(logDir, `${safeJob}-${stamp}.log`);
}

function createBoundedCapture(): {
	append: (chunk: string) => void;
	getText: () => string;
	wasCapped: () => boolean;
} {
	let text = "";
	let bytes = 0;
	let capped = false;

	return {
		append(chunk: string) {
			if (capped) return;
			const chunkBytes = Buffer.byteLength(chunk, "utf8");
			if (bytes + chunkBytes <= MAX_CAPTURE_BYTES) {
				text += chunk;
				bytes += chunkBytes;
				return;
			}
			const remaining = MAX_CAPTURE_BYTES - bytes;
			if (remaining > 0) {
				text += Buffer.from(chunk, "utf8").subarray(0, remaining).toString("utf8");
				bytes = MAX_CAPTURE_BYTES;
			}
			capped = true;
		},
		getText() {
			return text;
		},
		wasCapped() {
			return capped;
		},
	};
}

function formatMetadata(metadata?: WorkerResultDetails["metadata"]): string {
	return Object.entries(metadata ?? {})
		.filter(([, value]) => value !== undefined)
		.map(([key, value]) => `${key}=${value}`)
		.join(", ");
}

function formatWorkerCompletionMessage(
	job: WorkerJob,
	durationMs: number,
	stdoutText: string,
	stderrText: string,
	stdoutCapped: boolean,
): { content: string; details: WorkerResultDetails } {
	const statusParts: string[] = [];
	if (job.exitCode !== null) statusParts.push(`exit ${job.exitCode}`);
	if (job.terminationSignal) statusParts.push(`signal ${job.terminationSignal}`);
	statusParts.push(formatDuration(durationMs));

	const lines: string[] = [
		`Worker ${job.jobId} ${job.status} (${statusParts.join(", ")})`,
		`Model: ${job.model}`,
		`Session: ${job.sessionId}`,
	];
	if (job.branch) lines.push(`Branch: ${job.branch}`);
	lines.push(`Worktree: ${job.worktreePath}`);
	lines.push(`Log: ${job.logFile}`);
	if (job.errorMessage) lines.push(`Error: ${job.errorMessage}`);

	const trimmedStdout = stdoutText.trim();
	const stdoutTruncation = truncateHead(trimmedStdout, {
		maxLines: INLINE_STDOUT_MAX_LINES,
		maxBytes: INLINE_STDOUT_MAX_BYTES,
	});
	const stdoutTruncated = stdoutTruncation.truncated || stdoutCapped;

	lines.push("");
	lines.push("Output:");
	lines.push(stdoutTruncation.content || "(no output)");
	if (stdoutTruncated) {
		lines.push(
			`[Output truncated: ${stdoutTruncation.outputLines} of ${stdoutTruncation.totalLines} lines (${formatSize(stdoutTruncation.outputBytes)} of ${formatSize(stdoutTruncation.totalBytes)}). Full log: ${job.logFile}]`,
		);
	}

	const trimmedStderr = stderrText.trim();
	const showStderr = job.status !== "completed" && trimmedStderr.length > 0;
	if (showStderr) {
		const stderrTruncation = truncateTail(trimmedStderr, {
			maxLines: INLINE_STDERR_MAX_LINES,
			maxBytes: INLINE_STDERR_MAX_BYTES,
		});
		lines.push("");
		lines.push("Stderr:");
		lines.push(stderrTruncation.content);
		if (stderrTruncation.truncated) {
			lines.push(`[Stderr truncated. Full log: ${job.logFile}]`);
		}
	}

	const previewSource = trimmedStdout || trimmedStderr || job.errorMessage || "(no output)";
	const outputPreview = previewSource.split("\n").slice(0, 4).join("\n");

	return {
		content: lines.join("\n"),
		details: {
			job: { ...job },
			durationMs,
			outputPreview,
			stdoutTruncated,
			stderrPresent: trimmedStderr.length > 0,
		},
	};
}

function makeUniqueJobId(base: string, existing: Map<string, WorkerJob>): string {
	if (!existing.has(base)) return base;
	let suffix = 2;
	while (existing.has(`${base}-${suffix}`)) {
		suffix++;
	}
	return `${base}-${suffix}`;
}

function nextResumeJobId(baseJobId: string, existing: Map<string, WorkerJob>): string {
	const roundMatch = baseJobId.match(/^(.*)-r(\d+)$/);
	if (roundMatch) {
		const prefix = roundMatch[1];
		let round = Number(roundMatch[2]) + 1;
		while (existing.has(`${prefix}-r${round}`)) {
			round++;
		}
		return `${prefix}-r${round}`;
	}
	return makeUniqueJobId(`${baseJobId}-r2`, existing);
}
const ApproveProjectParam = Type.Optional(
	Type.Boolean({
		description:
			"Pass --approve so the worker loads the worktree's trust-gated project resources (.pi/settings.json, .pi extensions and skills, .agents/skills). Without it, a worktree with no saved trust decision and defaultProjectTrust \"ask\" or \"never\" skips them. Allowed only when this call creates the worktree on a new branch from the default branch: with project trust Pi runs code that can reach any file in the worktree, so --approve vouches only for a checkout nobody has written to. Refused otherwise, with nothing started. Default: false.",
	}),
);

const ResumeApproveParam = Type.Optional(
	Type.Boolean({
		description:
			"Refused when true: a resumed worktree holds a worker's writes, and --approve would let Pi run them at startup. Rework runs without project resources; resume_worker never inherits approveProject.",
	}),
);

const DispatchWorkerParams = Type.Object({
	prompt: Type.String({ description: "Filled worker brief passed to pi -p via stdin" }),
	branch: Type.Optional(
		Type.String({
			description: "Git branch name for the worker worktree, e.g. 12-add-feature. Required when creating a new worktree.",
		}),
	),
	issue: Type.Optional(
		Type.Union([Type.Integer(), Type.String()], {
			description: "Optional issue number or identifier used for default jobId and sessionId",
		}),
	),
	jobId: Type.Optional(Type.String({ description: "Optional unique worker job ID (auto-generated if omitted)" })),
	model: Type.Optional(
		Type.String({
			description:
				"Optional Pi --model value (for example provider/model-id). Pass explicitly per task tier; falls back to PI_ORCHESTRATE_DEFAULT_MODEL or Pi's configured default model.",
		}),
	),
	thinking: Type.Optional(
		StringEnum(THINKING_LEVELS, {
			description: "Optional Pi --thinking level",
		}),
	),
	worktreePath: Type.Optional(
		Type.String({
			description:
				"Optional worktree path: the top level of a linked worktree of this repository (never the main checkout). Defaults to ../<repo>-worktrees/<branch> and is created from baseRef if absent.",
		}),
	),
	baseRef: Type.Optional(
		Type.String({
			description: 'Git ref to branch from when creating a new worktree. Default: "origin/main".',
		}),
	),
	sessionId: Type.Optional(
		Type.String({
			description:
				'Optional deterministic Pi --session-id (letters, numbers, ".", "_", "-"; starts and ends with a letter or number).',
		}),
	),
	tools: Type.Optional(
		Type.String({
			description: "Optional Pi --tools value (e.g. read,grep,find,ls for read-only work)",
		}),
	),
	approveProject: ApproveProjectParam,
});

const ResumeWorkerParams = Type.Object({
	message: Type.String({ description: "Follow-up or defect brief passed via stdin to the resumed worker session" }),
	jobId: Type.Optional(
		Type.String({
			description: "Previous worker jobId to resume (provides sessionId, worktreePath, and branch automatically)",
		}),
	),
	sessionId: Type.Optional(
		Type.String({
			description:
				"Existing Pi session ID or session file path to resume (required if jobId is not known). The session must have been started in worktreePath.",
		}),
	),
	worktreePath: Type.Optional(
		Type.String({
			description: "Worktree directory path for the resumed worker (optional if jobId is known)",
		}),
	),
	model: Type.Optional(Type.String({ description: "Optional Pi --model override" })),
	thinking: Type.Optional(
		StringEnum(THINKING_LEVELS, {
			description: "Optional Pi --thinking override",
		}),
	),
	approveProject: ResumeApproveParam,
	newJobId: Type.Optional(Type.String({ description: "Optional job ID for this resumed run" })),
});

const ListWorkersParams = Type.Object({
	includeFinished: Type.Optional(
		Type.Boolean({
			description: "Include completed, failed, killed, and interrupted workers from this session. Default: true.",
		}),
	),
});

const KillWorkerParams = Type.Object({
	jobId: Type.String({ description: "Job ID of the running worker to terminate" }),
});

const CleanupWorktreeParams = Type.Object({
	worktreePath: Type.Optional(
		Type.String({
			description: "Path to the git worktree to remove (optional if jobId is provided)",
		}),
	),
	jobId: Type.Optional(
		Type.String({
			description: "Worker job ID whose git worktree should be removed",
		}),
	),
	force: Type.Optional(
		Type.Boolean({
			description: "Remove the worktree even if it has uncommitted changes, which are lost. Default: false.",
		}),
	),
	deleteBranch: Type.Optional(
		Type.Boolean({
			description:
				"Also delete the worktree's local branch, but only when its tip is on a remote or in a merged PR (checked first; nothing is removed otherwise). Default: false.",
		}),
	),
	discardUnpushed: Type.Optional(
		Type.Boolean({
			description: "With deleteBranch, delete the branch even if its commits are on no remote and in no merged PR. Default: false.",
		}),
	),
});

function readSessionDirSetting(cwd: string): string | undefined {
	try {
		return SettingsManager.create(cwd, getAgentDir()).getSessionDir();
	} catch {
		return undefined;
	}
}

// The session directory a `pi` child started in `cwd` uses (undefined: Pi's default per-cwd folder).
function workerSessionDir(cwd: string): string | undefined {
	return resolveWorkerSessionDir({ env: process.env, settingsSessionDir: readSessionDirSetting(cwd), cwd });
}

function locateSessionFile(cwd: string, sessionId: string): string | undefined {
	try {
		return SessionManager.findById(cwd, sessionId, workerSessionDir(cwd));
	} catch {
		return undefined;
	}
}

function sessionLookup(cwd: string) {
	const sessionDir = workerSessionDir(cwd);
	const toEntry = (session: { id: string; path: string; cwd: string }) => ({ id: session.id, path: session.path, cwd: session.cwd });
	return {
		readHeader: (file: string) => readSessionHeader(file),
		findLocal: (id: string) => SessionManager.findById(cwd, id, sessionDir),
		listLocal: async () => (await SessionManager.list(cwd, sessionDir)).map(toEntry),
		listAll: async () => (await SessionManager.listAll(sessionDir)).map(toEntry),
	};
}

export default function (pi: ExtensionAPI) {
	if (process.env[WORKER_CHILD_ENV] === "1") {
		return;
	}

	const registry = getProcessRegistry() as ProcessRegistry;
	const jobs = new Map<string, WorkerJob>();
	const withWorktreeLock = createMutex();
	const prWatchState = createPrWatchState();
	const prWatch = registerPrWatch(pi, prWatchState);
	registerPrDelivery(pi, jobs, withWorktreeLock, prWatchState, locateSessionFile);
	let activeUiContext: ExtensionContext | undefined;
	let ownerActive = false;
	let ownerController = new AbortController();
	let workerSequence = 0;

	const runningRecords = () => [...registry.workers.values()].filter((record) => !record.exited);

	const updateStatusBar = (ctx?: ExtensionContext) => {
		const targetCtx = ctx ?? activeUiContext;
		if (!targetCtx?.hasUI) return;
		const runningCount = runningRecords().length;
		if (runningCount === 0) {
			targetCtx.ui.setStatus(STATUS_KEY, undefined);
			return;
		}
		const label = runningCount === 1 ? "1 worker running" : `${runningCount} workers running`;
		targetCtx.ui.setStatus(STATUS_KEY, targetCtx.ui.theme.fg("accent", `workers: ${label}`));
	};

	const findRunningWorkerInWorktree = (worktreePath: string): WorkerJob | undefined => {
		const target = canonicalizePath(worktreePath);
		return runningRecords().find((record) => canonicalizePath(record.job.worktreePath) === target)?.job;
	};

	const findRunningWorkerWithSession = (sessionId: string, sessionFile?: string): WorkerJob | undefined => {
		return runningRecords().find((record) =>
			record.job.sessionId === sessionId || (sessionFile !== undefined && record.job.sessionFile === sessionFile))?.job;
	};

	const reconstructHistory = (ctx: ExtensionContext) => {
		for (const entry of ctx.sessionManager.getBranch()) {
			if (entry.type === "message" && entry.message.role === "toolResult") {
				const toolName = entry.message.toolName;
				if (toolName !== "dispatch_worker" && toolName !== "resume_worker" && toolName !== "kill_worker") {
					continue;
				}
				const details = entry.message.details as { job?: WorkerJob } | undefined;
				const recorded = details?.job;
				if (!recorded || registry.workers.has(recorded.jobId)) continue;
				const status: WorkerStatus = recorded.status === "running" ? "interrupted" : recorded.status;
				jobs.set(recorded.jobId, { ...recorded, status });
				continue;
			}

			if (entry.type === "custom_message" && entry.customType === WORKER_RESULT_CUSTOM_TYPE) {
				const details = entry.details as WorkerResultDetails | undefined;
				const recorded = details?.job;
				if (!recorded || registry.workers.has(recorded.jobId)) continue;
				jobs.set(recorded.jobId, { ...recorded });
			}
		}
	};

	const terminate = async (record: WorkerRecord, graceMs: number): Promise<void> => {
		const { child, waitForClose } = record;
		if (record.exited || child.exitCode !== null || child.signalCode !== null) {
			await waitForClose;
			return;
		}
		if (!record.killTimer) {
			child.kill("SIGTERM");
			const timer = setTimeout(() => {
				if (child.exitCode === null && child.signalCode === null) {
					child.kill("SIGKILL");
				}
			}, graceMs);
			timer.unref();
			record.killTimer = timer;
		}
		await waitForClose;
	};

	const spawnWorkerProcess = (job: WorkerJob, piArgs: string[], stdinText: string, ctx: ExtensionContext): void => {
		const invocation = getPiInvocation(piArgs);
		const logStream = fs.createWriteStream(job.logFile, { encoding: "utf8", mode: 0o600 });
		logStream.write(`# jobId=${job.jobId} sessionId=${job.sessionId} model=${job.model} cwd=${job.worktreePath}\n`);
		logStream.write(`# startedAt=${new Date(job.startedAt).toISOString()}\n\n`);

		let child: ChildProcess;
		try {
			child = spawn(invocation.command, invocation.args, {
				cwd: job.worktreePath,
				shell: false,
				stdio: ["pipe", "pipe", "pipe"],
				env: {
					...process.env,
					[WORKER_CHILD_ENV]: "1",
				},
			});
		} catch (error) {
			logStream.end();
			const message = error instanceof Error ? error.message : String(error);
			throw new Error(`Failed to spawn Pi worker: ${message}`);
		}

		job.pid = child.pid;
		jobs.set(job.jobId, job);

		let resolveClose!: () => void;
		const record: WorkerRecord = {
			job,
			child,
			stdout: createBoundedCapture(),
			stderr: createBoundedCapture(),
			waitForClose: new Promise<void>((resolve) => {
				resolveClose = resolve;
			}),
			exited: false,
		};
		registry.workers.set(job.jobId, record);
		activeUiContext = ctx;
		updateStatusBar(ctx);

		const finalize = (code: number | null, terminationSignal: NodeJS.Signals | null, spawnError?: Error) => {
			if (record.exited) return;
			record.exited = true;
			if (record.killTimer) {
				clearTimeout(record.killTimer);
				record.killTimer = undefined;
			}

			job.endedAt = Date.now();
			job.exitCode = code;
			job.terminationSignal = terminationSignal;
			if (record.stopRequested === "user") {
				job.status = "killed";
			} else if (record.stopRequested === "quit") {
				job.status = "killed";
				job.errorMessage = "Stopped because Pi quit";
			} else if (spawnError) {
				job.status = "failed";
				job.errorMessage = spawnError.message;
			} else if (terminationSignal) {
				job.status = "failed";
				job.errorMessage = `Worker terminated by signal ${terminationSignal}`;
			} else if (code !== 0) {
				job.status = "failed";
				job.errorMessage = `Worker exited with code ${code}`;
			} else {
				job.status = "completed";
			}

			logStream.write(
				`\n\n# finishedAt=${new Date(job.endedAt).toISOString()} status=${job.status} exitCode=${String(code)} signal=${String(terminationSignal)}\n`,
			);
			logStream.end();
			resolveClose();

			if (record.stopRequested) {
				// kill_worker reports the kill itself; on quit there is no session left to tell.
				registry.workers.delete(job.jobId);
				registry.deliver({ kind: "status", queue: false });
				return;
			}
			registry.deliver({ kind: "worker-exit", jobId: job.jobId });
		};

		child.stdout?.on("data", (chunk: Buffer) => {
			const text = chunk.toString("utf8");
			record.stdout.append(text);
			logStream.write(text);
		});
		child.stderr?.on("data", (chunk: Buffer) => {
			const text = chunk.toString("utf8");
			record.stderr.append(text);
			logStream.write(`[stderr] ${text}`);
		});
		child.on("error", (error) => finalize(null, null, error));
		child.on("close", (code, terminationSignal) => finalize(code, terminationSignal));
		child.stdin?.on("error", () => {
			// Ignore EPIPE if the child exits before reading stdin.
		});
		child.stdin?.end(stdinText, "utf8");
	};

	// Delivers a finished worker's result into this (active) session.
	const deliverWorkerResult = async (jobId: string) => {
		const record = registry.workers.get(jobId);
		if (!record) return;
		const { job } = record;
		jobs.set(job.jobId, job);
		updateStatusBar();
		job.sessionFile ??= locateSessionFile(job.worktreePath, job.sessionId);
		const durationMs = (job.endedAt ?? Date.now()) - job.startedAt;
		const formatted = formatWorkerCompletionMessage(
			job,
			durationMs,
			record.stdout.getText(),
			record.stderr.getText(),
			record.stdout.wasCapped(),
		);
		const metadata = await workerMetadata(job, ownerController.signal).catch(() => ({}));
		if (!ownerActive) throw new Error("The session ended before the worker result was delivered.");
		const summary = formatMetadata(metadata);
		const content = summary ? `Worker metadata: ${summary}\n\n${formatted.content}` : formatted.content;
		pi.sendMessage(
			{
				customType: WORKER_RESULT_CUSTOM_TYPE,
				content,
				display: true,
				details: { ...formatted.details, job: { ...job }, metadata },
			},
			{ triggerTurn: true, deliverAs: "followUp" },
		);
		registry.workers.delete(jobId);
		updateStatusBar();
	};

	const owner: RegistryOwner = {
		isActive: () => ownerActive,
		handle(item) {
			switch (item.kind) {
				case "worker-exit":
					return deliverWorkerResult(item.jobId);
				case "status":
					updateStatusBar();
					return undefined;
				default:
					return prWatch.handle(item);
			}
		},
		reportError(item, error) {
			if (item.kind === "worker-exit") registry.workers.delete(item.jobId);
			const message = `orchestrate: could not deliver ${item.kind}: ${error instanceof Error ? error.message : String(error)}`;
			if (activeUiContext?.hasUI) activeUiContext.ui.notify(message, "error");
			else console.error(message);
		},
	};

	pi.on("session_start", (event, ctx) => {
		activeUiContext = ctx;
		ownerActive = true;
		ownerController = new AbortController();
		for (const record of registry.workers.values()) jobs.set(record.job.jobId, record.job);
		reconstructHistory(ctx);
		const adopted = runningRecords().length;
		const watching = registry.watches.size;
		registry.attach(owner);
		if ((adopted || watching) && ctx.hasUI && event?.reason && event.reason !== "startup") {
			ctx.ui.notify(
				`orchestrate: ${adopted} worker(s) and ${watching} PR watch(es) from before are still running; their results will arrive in this session.`,
				"info",
			);
		}
		updateStatusBar(ctx);
	});

	pi.on("session_tree", (_event, ctx) => {
		activeUiContext = ctx;
		reconstructHistory(ctx);
		updateStatusBar(ctx);
	});

	pi.on("session_shutdown", async (event, ctx) => {
		ownerActive = false;
		registry.detach(owner);
		ownerController.abort();
		if (ctx.hasUI) {
			ctx.ui.setStatus(STATUS_KEY, undefined);
		}
		// /reload, /new, /resume and /fork replace the runtime in this process: leave workers and
		// watches running for the next session's instance to adopt. Only quitting Pi stops them.
		if (event?.reason && event.reason !== "quit") return;
		const running = runningRecords();
		for (const record of running) record.stopRequested = "quit";
		await Promise.all([
			prWatch.stopAll(),
			...running.map((record) => terminate(record, SHUTDOWN_GRACE_MS)),
		]);
	});

	pi.registerMessageRenderer(WORKER_RESULT_CUSTOM_TYPE, (message, { expanded, outputPad }, theme) => {
		const details = message.details as WorkerResultDetails | undefined;
		if (!details) {
			const box = new Box(outputPad, 1, (t) => theme.bg("customMessageBg", t));
			box.addChild(new Text(String(message.content), 0, 0));
			return box;
		}

		const { job, durationMs, outputPreview } = details;
		const succeeded = job.status === "completed";
		const icon = succeeded ? theme.fg("success", "✓") : theme.fg("error", "✗");
		const header =
			`${icon} ${theme.fg("toolTitle", theme.bold(`worker ${job.jobId}`))} ` +
			`${theme.fg(succeeded ? "success" : "error", job.status)} ` +
			`${theme.fg("muted", `(${formatDuration(durationMs)})`)} ` +
			`${theme.fg("dim", `${job.model} [${job.sessionId}]`)}`;

		let body = header;
		if (expanded) {
			body += `\n\n${String(message.content)}`;
		} else {
			if (job.errorMessage) {
				body += `\n${theme.fg("error", job.errorMessage)}`;
			}
			const summary = formatMetadata(details.metadata);
			if (summary) body += `\n${theme.fg("dim", summary)}`;
			body += `\n${theme.fg("toolOutput", outputPreview)}`;
			body += `\n${theme.fg("dim", `Log: ${job.logFile}`)}`;
		}

		const box = new Box(outputPad, 1, (t) => theme.bg("customMessageBg", t));
		box.addChild(new Text(body, 0, 0));
		return box;
	});

	pi.registerTool({
		name: "dispatch_worker",
		label: "Dispatch Worker",
		description:
			"Non-blocking worker dispatch in an isolated git worktree. Spawns `pi -p [--model <model>] --session-id <sessionId>`, returns immediately with job metadata, and wakes up the active session with a `worker-result` message when the worker exits (also after /reload or /new; quitting Pi stops workers).",
		promptSnippet: "Dispatch a non-blocking Pi worker in an isolated git worktree and wake up on completion",
		promptGuidelines: [
			"Use dispatch_worker to launch isolated implementer workers asynchronously; after dispatching, end your turn or continue independent work instead of polling.",
			"Only run parallel dispatch_worker jobs on disjoint files, each in its own branch and worktree.",
		],
		parameters: DispatchWorkerParams,

		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return withWorktreeLock(async () => {
				const prompt = params.prompt.trim();
				if (!prompt) {
					throw new Error("prompt must not be empty.");
				}

				const issue = normalizeIssue(params.issue);
				const resolvedModel = resolveWorkerModel(params.model);
				const model = resolvedModel ?? DEFAULT_MODEL_DISPLAY;
				const thinking = params.thinking;
				const tools = params.tools?.trim() || undefined;
				const approveProject = params.approveProject ?? false;

				const worktree = await ensureWorktree({
					cwd: ctx.cwd,
					branch: params.branch,
					worktreePath: params.worktreePath,
					baseRef: params.baseRef ?? DEFAULT_BASE_REF,
					signal,
				});
				if (approveProject) {
					const problem = await projectApprovalProblem({ worktree, signal });
					if (problem) {
						throw new Error(`Refusing --approve: ${problem}. Nothing was started; run without approveProject.`);
					}
				}

				const existingInWorktree = findRunningWorkerInWorktree(worktree.worktreePath);
				if (existingInWorktree) {
					throw new Error(
						`Worker "${existingInWorktree.jobId}" is already running in worktree ${worktree.worktreePath}.`,
					);
				}

				const repoName = sanitizeSegment(path.basename(worktree.repoRoot));
				let jobId: string;
				if (params.jobId?.trim()) {
					jobId = params.jobId.trim();
					if (jobs.has(jobId) || registry.workers.has(jobId)) {
						throw new Error(`Worker jobId "${jobId}" already exists. Choose a unique jobId or omit it.`);
					}
				} else if (issue) {
					jobId = makeUniqueJobId(`issue-${issue}-r1`, jobs);
				} else {
					workerSequence++;
					const label = worktree.branch ? sanitizeSegment(worktree.branch) : `worker-${workerSequence}`;
					jobId = makeUniqueJobId(label, jobs);
				}

				const defaultSessionBase = issue ? `${repoName}-issue-${issue}-r1` : `${repoName}-${jobId}`;
				const sessionId = params.sessionId?.trim()
					? validateSessionId(params.sessionId)
					: validateSessionId(sanitizeSegment(defaultSessionBase));

				const existingWithSession = findRunningWorkerWithSession(sessionId);
				if (existingWithSession) {
					throw new Error(`Worker "${existingWithSession.jobId}" is already running with sessionId "${sessionId}".`);
				}

				const piArgs = ["-p", "--session-id", sessionId];
				if (resolvedModel) piArgs.push("--model", resolvedModel);
				if (thinking) piArgs.push("--thinking", thinking);
				if (tools) piArgs.push("--tools", tools);
				if (approveProject) piArgs.push("--approve");

				const job: WorkerJob = {
					jobId,
					issue,
					branch: worktree.branch,
					model,
					thinking,
					tools,
					approveProject,
					sessionId,
					worktreePath: worktree.worktreePath,
					status: "running",
					startedAt: Date.now(),
					exitCode: null,
					terminationSignal: null,
					logFile: createLogFilePath(jobId),
				};

				spawnWorkerProcess(job, piArgs, prompt, ctx);

				const summaryLines = [
					`Dispatched worker ${job.jobId} (status: running, pid: ${job.pid ?? "unknown"})`,
					`Model: ${job.model}${job.thinking ? ` (thinking: ${job.thinking})` : ""}`,
					`Session: ${job.sessionId}`,
					...(job.branch ? [`Branch: ${job.branch}`] : []),
					`Worktree: ${job.worktreePath}${worktree.created ? " (created)" : " (reused)"}`,
					`Log: ${job.logFile}`,
					"A worker-result message will wake up this session automatically when the worker finishes.",
				];

				return {
					content: [{ type: "text", text: summaryLines.join("\n") }],
					details: { job: { ...job }, worktreeCreated: worktree.created },
				};
			});
		},

		renderCall(args, theme) {
			const target = args.jobId || (args.issue !== undefined ? `issue-${args.issue}` : args.branch || "worker");
			const model = resolveWorkerModel(args.model) ?? DEFAULT_MODEL_DISPLAY;
			return new Text(
				`${theme.fg("toolTitle", theme.bold("dispatch_worker "))}${theme.fg("accent", String(target))} ${theme.fg("dim", model)}`,
				0,
				0,
			);
		},

		renderResult(result, { expanded }, theme) {
			const details = result.details as { job?: WorkerJob; worktreeCreated?: boolean } | undefined;
			const job = details?.job;
			if (!job) {
				const first = result.content[0];
				return new Text(first?.type === "text" ? first.text : "", 0, 0);
			}
			let text =
				`${theme.fg("accent", "▶")} ${theme.fg("toolTitle", job.jobId)} ` +
				`${theme.fg("muted", `pid ${job.pid ?? "?"}`)} ${theme.fg("dim", `[${job.sessionId}]`)}`;
			if (expanded) {
				text += `\n${theme.fg("dim", `worktree: ${job.worktreePath}`)}`;
				text += `\n${theme.fg("dim", `log: ${job.logFile}`)}`;
			}
			return new Text(text, 0, 0);
		},
	});

	pi.registerTool({
		name: "resume_worker",
		label: "Resume Worker",
		description:
			"Non-blocking rework dispatch that resumes an existing Pi worker session in its worktree (`pi --session <session file> -p`) and wakes up the active session with a `worker-result` message when finished. Refuses a session that was started in another directory.",
		promptSnippet: "Resume a previous Pi worker session asynchronously with follow-up or defect instructions",
		promptGuidelines: [
			"Use resume_worker for rework when the worker's prior context is still small; otherwise use dispatch_worker with a fresh sessionId.",
		],
		parameters: ResumeWorkerParams,

		async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
			return withWorktreeLock(async () => {
				const message = params.message.trim();
				if (!message) {
					throw new Error("message must not be empty.");
				}
				if (params.approveProject) {
					throw new Error(
						"Refusing --approve: a resumed worktree holds a worker's writes, and Pi would run them at startup. Nothing was started; resume without approveProject.",
					);
				}

				const priorJob = params.jobId?.trim() ? jobs.get(params.jobId.trim()) : undefined;
				if (params.jobId?.trim() && !priorJob && !params.sessionId?.trim()) {
					throw new Error(
						`Unknown jobId "${params.jobId}". Provide sessionId and worktreePath directly to resume a session from outside this runtime.`,
					);
				}

				const sessionArg = params.sessionId?.trim() || priorJob?.sessionFile || priorJob?.sessionId;
				if (!sessionArg) {
					throw new Error("Provide jobId or sessionId to identify the worker session to resume.");
				}

				const rawWorktreePath = params.worktreePath?.trim()
					? path.resolve(ctx.cwd, stripLeadingAt(params.worktreePath.trim()))
					: priorJob?.worktreePath;
				if (!rawWorktreePath) {
					throw new Error("Provide worktreePath (or a known jobId) for the resumed worker.");
				}
				if (!fs.existsSync(rawWorktreePath) || !fs.statSync(rawWorktreePath).isDirectory()) {
					throw new Error(`Worktree directory does not exist: ${rawWorktreePath}`);
				}

				const worktreePath = canonicalizePath(rawWorktreePath);
				const existingInWorktree = findRunningWorkerInWorktree(worktreePath);
				if (existingInWorktree) {
					throw new Error(`Worker "${existingInWorktree.jobId}" is already running in worktree ${worktreePath}.`);
				}

				const { sessionFile, sessionId } = await planResumeSession({
					sessionArg,
					worktreePath,
					baseCwd: ctx.cwd,
					lookup: sessionLookup(worktreePath),
				});

				const existingWithSession = findRunningWorkerWithSession(sessionId, sessionFile);
				if (existingWithSession) {
					throw new Error(`Worker "${existingWithSession.jobId}" is already running with sessionId "${sessionId}".`);
				}

				let jobId: string;
				if (params.newJobId?.trim()) {
					jobId = params.newJobId.trim();
					if (jobs.has(jobId) || registry.workers.has(jobId)) {
						throw new Error(`Worker jobId "${jobId}" already exists. Choose a unique newJobId or omit it.`);
					}
				} else if (priorJob) {
					jobId = nextResumeJobId(priorJob.jobId, jobs);
				} else {
					workerSequence++;
					jobId = makeUniqueJobId(`resume-${sanitizeSegment(sessionId)}-${workerSequence}`, jobs);
				}

				const modelOverride = params.model?.trim() || undefined;
				const thinking = params.thinking;
				const tools = priorJob?.tools;
				// Passing the file (not the ID) means Pi opens it directly and never prompts on stdin.
				const piArgs = ["--session", sessionFile, "-p"];
				if (modelOverride) piArgs.push("--model", modelOverride);
				if (thinking) piArgs.push("--thinking", thinking);
				if (tools) piArgs.push("--tools", tools);

				const job: WorkerJob = {
					jobId,
					issue: priorJob?.issue,
					branch: priorJob?.branch,
					model: modelOverride ?? priorJob?.model ?? "(session default)",
					thinking: thinking ?? priorJob?.thinking,
					tools,
					sessionId,
					sessionFile,
					worktreePath,
					status: "running",
					startedAt: Date.now(),
					exitCode: null,
					terminationSignal: null,
					logFile: createLogFilePath(jobId),
					resumedFrom: priorJob?.jobId,
				};

				spawnWorkerProcess(job, piArgs, message, ctx);

				const summaryLines = [
					`Resumed worker ${job.jobId} (status: running, pid: ${job.pid ?? "unknown"})`,
					`Session: ${job.sessionId} (${sessionFile})`,
					`Model: ${job.model}${job.thinking ? ` (thinking: ${job.thinking})` : ""}`,
					...(job.branch ? [`Branch: ${job.branch}`] : []),
					`Worktree: ${job.worktreePath}`,
					`Log: ${job.logFile}`,
					"A worker-result message will wake up this session automatically when the worker finishes.",
				];

				return {
					content: [{ type: "text", text: summaryLines.join("\n") }],
					details: { job: { ...job } },
				};
			});
		},

		renderCall(args, theme) {
			const target = args.jobId || args.sessionId || "worker";
			return new Text(
				`${theme.fg("toolTitle", theme.bold("resume_worker "))}${theme.fg("accent", String(target))}`,
				0,
				0,
			);
		},

		renderResult(result, { expanded }, theme) {
			const details = result.details as { job?: WorkerJob } | undefined;
			const job = details?.job;
			if (!job) {
				const first = result.content[0];
				return new Text(first?.type === "text" ? first.text : "", 0, 0);
			}
			let text =
				`${theme.fg("accent", "▶")} ${theme.fg("toolTitle", job.jobId)} ` +
				`${theme.fg("muted", `resumed pid ${job.pid ?? "?"}`)} ${theme.fg("dim", `[${job.sessionId}]`)}`;
			if (expanded) {
				text += `\n${theme.fg("dim", `worktree: ${job.worktreePath}`)}`;
				text += `\n${theme.fg("dim", `log: ${job.logFile}`)}`;
			}
			return new Text(text, 0, 0);
		},
	});

	pi.registerTool({
		name: "list_workers",
		label: "List Workers",
		description:
			"List running workers (including ones adopted from before a /reload or /new) and finished workers recorded in this session.",
		promptSnippet: "Inspect active and finished orchestrate worker jobs",
		parameters: ListWorkersParams,

		async execute(_toolCallId, params) {
			const includeFinished = params.includeFinished ?? true;
			const allJobs = Array.from(jobs.values()).filter(
				(job) => includeFinished || job.status === "running",
			);

			if (allJobs.length === 0) {
				return {
					content: [{ type: "text", text: includeFinished ? "No workers recorded in this session." : "No running workers." }],
					details: { jobs: [] as WorkerJob[] },
				};
			}

			const now = Date.now();
			const lines = allJobs.map((job) => {
				const elapsed = formatDuration((job.endedAt ?? now) - job.startedAt);
				const pidPart = job.pid !== undefined ? `pid=${job.pid}` : "pid=-";
				const exitPart = job.exitCode !== null ? ` exit=${job.exitCode}` : "";
				const branchPart = job.branch ? ` branch=${job.branch}` : "";
				return `- ${job.jobId}: ${job.status} (${elapsed}, ${pidPart}${exitPart}) model=${job.model} session=${job.sessionId}${branchPart} worktree=${job.worktreePath} log=${job.logFile}`;
			});

			return {
				content: [{ type: "text", text: lines.join("\n") }],
				details: { jobs: allJobs.map((job) => ({ ...job })) },
			};
		},
	});

	pi.registerTool({
		name: "kill_worker",
		label: "Kill Worker",
		description:
			"Terminate a running worker process (SIGTERM, escalating to SIGKILL after 5 seconds). Does not delete the git worktree; use cleanup_worktree explicitly when ready.",
		promptSnippet: "Terminate a running Pi worker process without removing its worktree",
		parameters: KillWorkerParams,

		async execute(_toolCallId, params) {
			const jobId = params.jobId.trim();
			const record = registry.workers.get(jobId);
			if (!record || record.exited) {
				const job = jobs.get(jobId);
				const suffix = job ? ` (current status: ${job.status})` : "";
				throw new Error(`Worker "${jobId}" is not running${suffix}.`);
			}

			record.stopRequested = "user";
			await terminate(record, KILL_GRACE_MS);

			const updated = record.job;
			jobs.set(jobId, updated);
			const durationMs = (updated.endedAt ?? Date.now()) - updated.startedAt;
			const text = [
				`Killed worker ${updated.jobId} (pid: ${updated.pid ?? "unknown"}, duration: ${formatDuration(durationMs)})`,
				`Session: ${updated.sessionId}`,
				`Worktree preserved: ${updated.worktreePath}`,
				`Log: ${updated.logFile}`,
			].join("\n");

			return {
				content: [{ type: "text", text }],
				details: { job: { ...updated } },
			};
		},
	});

	pi.registerTool({
		name: "cleanup_worktree",
		label: "Cleanup Worktree",
		description:
			"Explicitly remove a linked git worktree (and optionally its local branch) after its commits are pushed or merged. Refuses the main worktree, a worktree with a running worker, and deleting a branch whose commits are on no remote and in no merged PR unless discardUnpushed is set.",
		promptSnippet: "Remove a finished worker's git worktree after its commits are pushed or merged",
		promptGuidelines: [
			"Use cleanup_worktree only after a worker's commits are pushed or merged; pass discardUnpushed only when the user agreed to throw the work away.",
		],
		parameters: CleanupWorktreeParams,

		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return withWorktreeLock(async () => {
				const job = params.jobId?.trim() ? jobs.get(params.jobId.trim()) : undefined;
				if (params.jobId?.trim() && !job && !params.worktreePath?.trim()) {
					throw new Error(`Unknown jobId "${params.jobId}". Provide worktreePath directly.`);
				}

				const rawPath = params.worktreePath?.trim() || job?.worktreePath;
				if (!rawPath) {
					throw new Error("Provide worktreePath or a known jobId.");
				}

				const resolved = canonicalizePath(path.resolve(ctx.cwd, stripLeadingAt(rawPath)));
				const running = findRunningWorkerInWorktree(resolved);
				if (running) {
					throw new Error(
						`Worker "${running.jobId}" is still running in ${resolved}. Call kill_worker first.`,
					);
				}

				const repoRoot = await findRepoRoot(ctx.cwd, signal);
				const entry = (await listWorktrees(repoRoot, signal)).find((worktree) => worktree.path === resolved);
				const branch = entry?.branch ?? job?.branch;
				const deleteBranch = params.deleteBranch ?? false;

				let verdict: Awaited<ReturnType<typeof assessBranchDeletion>> | undefined;
				if (deleteBranch && branch) {
					verdict = await assessBranchDeletion({
						repoRoot,
						branch,
						signal,
						mergedPrHeads: async () => {
							const commands = commandRunner(repoRoot, signal);
							const repo = await resolveRepository(commands);
							const output = await commands.checked("gh", [
								"pr", "list", "--repo", repo.selector, "--head", branch, "--state", "merged", "--json", "headRefOid", "--limit", "20",
							]);
							return (JSON.parse(output) as { headRefOid: string }[]).map((pr) => pr.headRefOid);
						},
					});
					if (!verdict.safe && !params.discardUnpushed) {
						throw new Error(`${verdict.reason} Push it first, or pass discardUnpushed=true to delete it anyway. Nothing was removed.`);
					}
				}

				const removed = await removeWorktree({ cwd: ctx.cwd, worktreePath: resolved, force: params.force ?? false, signal });
				const lines = [`Removed worktree: ${removed.worktreePath}`];
				if (deleteBranch) {
					if (!branch) {
						lines.push("No branch name associated with the worktree.");
					} else if (verdict?.missing) {
						lines.push(verdict.reason);
					} else {
						await deleteLocalBranch(repoRoot, branch, signal);
						lines.push(`Deleted local branch ${branch} (${verdict?.safe ? verdict.reason : "unpushed commits discarded"}).`);
					}
				}

				return {
					content: [{ type: "text", text: lines.join("\n") }],
					details: { ...removed, deletedBranch: deleteBranch && branch && !verdict?.missing ? branch : undefined },
				};
			});
		},
	});
}
