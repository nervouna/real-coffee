import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { type Static, Type } from "typebox";
import { type Commands, commandRunner, LONG_TIMEOUT_MS, type Repository, resolveRepository } from "./commands.ts";
import {
	createPrWatchState,
	getProcessRegistry,
	parseCodexReview,
	prShaKey,
} from "./helpers.mjs";

const WatchParams = Type.Object({
	prNumber: Type.Integer({ minimum: 1 }),
	repo: Type.Optional(Type.String({ description: "GitHub OWNER/REPO or HOST/OWNER/REPO; defaults to the current repo" })),
	commitSha: Type.Optional(Type.String({ pattern: "^[0-9a-fA-F]{7,40}$", description: "Current PR head SHA; defaults to the head when the watch starts" })),
	requestCodexReview: Type.Optional(Type.Boolean({ default: false })),
	noChecksGraceSeconds: Type.Optional(
		Type.Number({
			minimum: 0,
			maximum: 3600,
			default: 90,
			description: "How long zero reported CI checks count as not registered yet; after that CI is 'none' and the watch settles without passing.",
		}),
	),
	pollIntervalSeconds: Type.Optional(Type.Number({ minimum: 1, maximum: 86_400, default: 15 })),
	timeoutSeconds: Type.Optional(Type.Number({ minimum: 1, maximum: 86_400, default: 600 })),
});

interface Check {
	bucket: string;
	name: string;
	link: string;
}

interface GateResult {
	watchId: string;
	prNumber: number;
	commitSha?: string;
	repo?: string;
	ci: string;
	ciFailureTail?: string;
	codex: string;
	findings: ReturnType<typeof parseCodexReview>["findings"];
	reviewRound: number;
	maxReviewRounds: number;
	outcome?: string;
	gatesPassed?: boolean;
}

export type PrWatchItem = { kind: "gate-result"; result: GateResult };

const PASSED_ENTRY = "orchestrate-pr-passed";
const GATE_RESULT = "pr-gate-result";

async function readGates(commands: Commands, repo: string, pr: number, sha: string, grace = 0, request = false) {
	const script = fileURLToPath(new URL("../scripts/orch.py", import.meta.url));
	const args = [script, "--repo", repo, "gates", "--pr", String(pr), "--sha", sha, "--no-checks-grace", String(grace)];
	if (request) args.push("--request-review");
	const output = await commands.checked("python3", args, { timeout: LONG_TIMEOUT_MS });
	return JSON.parse(output) as GateResult & { settled: boolean; failedChecks: Check[] };
}

export async function requireGates(commands: Commands, repo: string, pr: number, sha: string) {
	const gates = await readGates(commands, repo, pr, sha);
	if (!gates.gatesPassed) throw new Error(`Merge blocked: ${gates.outcome} (CI: ${gates.ci}, Codex: ${gates.codex})`);
}

async function checkFailureTail(commands: Commands, repo: string, checks: Check[]) {
	const tail = checks.slice(-5).map((check) => `${check.name}: ${check.bucket}${check.link ? ` (${check.link})` : ""}`);
	const action = checks.find((check) => /\/actions\/runs\/\d+/.test(check.link));
	const runId = action?.link.match(/\/actions\/runs\/(\d+)/)?.[1];
	if (runId) {
		const result = await commands.run("gh", ["run", "view", runId, "--repo", repo, "--log-failed"], { timeout: 8000 });
		if (result.code === 0 && result.stdout.trim()) tail.push(result.stdout.trim().split("\n").slice(-8).join("\n"));
	}
	return tail.join("\n").slice(-1800);
}

function formatResult(result: GateResult) {
	const lines = [
		`PR #${result.prNumber} (${result.repo ?? "repo unresolved"}, ${result.commitSha ?? "head unresolved"}): ${result.outcome}`,
		`CI: ${result.ci}; Codex: ${result.codex}; reviewRound: ${result.reviewRound} / ${result.maxReviewRounds}`,
		result.gatesPassed
			? "Every gate passed on this head; finalize_pr defaults to it."
			: "Merge blocked until the gates pass on this head.",
	];
	if (result.ciFailureTail) lines.push(result.ciFailureTail);
	for (const finding of result.findings.slice(0, 8)) {
		lines.push(`- ${finding.path}:${finding.line ?? "?"} ${finding.severity}: ${finding.excerpt}`);
	}
	if (result.findings.length > 8) lines.push(`(${result.findings.length - 8} more inline findings)`);
	return lines.join("\n");
}

// Watches run on the process registry, so they survive /reload, /new, /resume and /fork; their
// results go to whichever session is active when they settle (see index.ts).
export function registerPrWatch(
	pi: ExtensionAPI,
	prWatchState: ReturnType<typeof createPrWatchState> = createPrWatchState(),
) {
	const registry = getProcessRegistry();
	const persistedGatesPassed = new Set<string>();

	interface PassedEntry {
		repo: string;
		prNumber: number;
		sha: string;
		codexPassed?: boolean;
		gatesPassed?: boolean;
	}
	pi.on("session_start", (_event, ctx) => {
		for (const entry of ctx.sessionManager.getEntries()) {
			if (entry.type !== "custom" || !entry.data) continue;
			if (entry.customType === PASSED_ENTRY) {
				// Entries written before gatesPassed existed used `accepted`, which also covered heads
				// with Codex findings; they are not trusted.
				const passed = entry.data as PassedEntry;
				const shaKey = prShaKey(passed.repo, passed.prNumber, passed.sha);
				if (passed.gatesPassed) {
					prWatchState.markGatesPassedHead(passed.repo, passed.prNumber, passed.sha);
					persistedGatesPassed.add(shaKey);
				}
			}
		}
	});

	const handle = (item: PrWatchItem) => {
		const { result } = item;
		if (result.gatesPassed && result.repo && result.commitSha) {
			prWatchState.markGatesPassedHead(result.repo, result.prNumber, result.commitSha);
			const shaKey = prShaKey(result.repo, result.prNumber, result.commitSha);
			if (!persistedGatesPassed.has(shaKey)) {
				pi.appendEntry(PASSED_ENTRY, {
					repo: result.repo,
					prNumber: result.prNumber,
					sha: result.commitSha,
					codexPassed: result.codex === "passed",
					gatesPassed: true,
				});
				persistedGatesPassed.add(shaKey);
			}
		}
		pi.sendMessage(
			{ customType: GATE_RESULT, content: formatResult(result), display: true, details: { ...result } },
			{ triggerTurn: true, deliverAs: "followUp" },
		);
	};

	const startWatch = (watchId: string, params: Static<typeof WatchParams>, cwd: string) => {
		const pr = String(params.prNumber);
		const startedAt = Date.now();
		const controller = new AbortController();
		const commands = commandRunner(cwd, controller.signal);
		const result: GateResult = {
			watchId, prNumber: params.prNumber, repo: params.repo, commitSha: params.commitSha,
			ci: "pending",
			codex: "pending",
			findings: [], reviewRound: 0, maxReviewRounds: 2,
		};
		let repo: Repository | undefined;
		let pollTimer: ReturnType<typeof setTimeout> | undefined;
		let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
		let request = params.requestCodexReview ?? false;

		const stop = () => {
			registry.watches.delete(watchId);
			clearTimeout(pollTimer);
			clearTimeout(deadlineTimer);
			controller.abort();
		};
		const finish = (outcome: string, gatesPassed = false) => {
			if (!registry.watches.has(watchId)) return;
			stop();
			result.outcome = outcome;
			result.gatesPassed = gatesPassed;
			registry.deliver({ kind: "gate-result", result: { ...result } });
		};
		const currentHead = async () => {
			const response = await commands.checked("gh", ["pr", "view", pr, "--repo", repo!.selector, "--json", "headRefOid"]);
			return JSON.parse(response).headRefOid as string;
		};
		const poll = async () => {
			if (!repo) {
				repo = await resolveRepository(commands, params.repo);
				result.repo = repo.selector;
				const head = await currentHead();
				if (result.commitSha && !head.startsWith(result.commitSha.toLowerCase())) {
					throw new Error(`Requested commit is not the current PR head (${head}).`);
				}
				result.commitSha = head;
			}
			const elapsed = Math.floor((Date.now() - startedAt) / 1000);
			const grace = Math.max(0, Math.ceil(params.noChecksGraceSeconds ?? 90) - elapsed);
			const gate = await readGates(commands, repo.selector, params.prNumber, result.commitSha!, grace, request);
			request = false;
			result.ci = gate.ci;
			result.codex = gate.codex;
			result.findings = gate.findings;
			result.reviewRound = gate.reviewRound;
			if (gate.failedChecks.length) result.ciFailureTail = await checkFailureTail(commands, repo.selector, gate.failedChecks);
			if (gate.settled) finish(gate.outcome!, gate.gatesPassed);
			else if (registry.watches.has(watchId)) schedule((params.pollIntervalSeconds ?? 15) * 1000);
		};
		const schedule = (delay: number) => {
			pollTimer = setTimeout(() => {
				registry.track(poll().catch((error: unknown) => {
					finish(error instanceof Error ? error.message : String(error));
				}));
			}, delay);
			pollTimer.unref();
		};

		registry.watches.set(watchId, { stop, prNumber: params.prNumber });
		deadlineTimer = setTimeout(() => finish("timed out"), (params.timeoutSeconds ?? 600) * 1000);
		deadlineTimer.unref();
		schedule(0);
	};

	pi.registerTool({
		name: "watch_pr",
		label: "Watch PR",
		description:
			"Watch a PR head for CI and Codex without blocking. Sends a pr-gate-result follow-up when the gates pass, fail, settle without passing (Codex findings, no CI checks), or time out.",
		parameters: WatchParams,
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			signal?.throwIfAborted();
			const watchId = `pr-${params.prNumber}-watch-${++registry.watchSequence}`;
			startWatch(watchId, params, ctx.cwd);
			return { content: [{ type: "text", text: `Started ${watchId}. A pr-gate-result message will report the outcome.` }], details: { watchId } };
		},
	});

	const stopAll = async () => {
		for (const watch of registry.watches.values()) watch.stop();
		await registry.settle();
	};
	return { stopAll, handle };
}
