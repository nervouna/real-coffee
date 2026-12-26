import { requireGates } from "./pr-watch.ts";
import { existsSync, readFileSync } from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { StringEnum } from "@earendil-works/pi-ai";
import { Type } from "typebox";
import {
	type Commands,
	commandRunner,
	githubApi,
	LONG_TIMEOUT_MS,
	readPullRequest,
	type Repository,
	resolveRepository,
} from "./commands.ts";
import {
	appendMarker,
	chooseMergeMethod,
	type createPrWatchState,
	fillDeliveryRecord,
	hasMarkedComment,
	MERGE_METHODS,
	parseAllowedMergeMethods,
	parseProjectCleanup,
	PROJECT_CONFIG,
	resolveExpectedHeadSha,
	resolveUsageScriptPath,
	reviewMarker,
	sessionUsageTargets,
} from "./helpers.mjs";
import {
	canonicalizePath,
	deleteLocalBranch,
	findRepoRoot,
	isProtectedBranch,
	listWorktrees,
	removeWorktree,
	stripLeadingAt,
} from "./worktree.ts";

const EXTENSION_DIR = path.dirname(fileURLToPath(import.meta.url));

export interface Job {
	jobId: string;
	sessionId: string;
	sessionFile?: string;
	branch?: string;
	worktreePath: string;
	startedAt: number;
	status: string;
}

export type SessionLocator = (cwd: string, sessionId: string) => string | undefined;

interface Usage {
	conversations: { last_context_tokens: number; started_at: string | null }[];
	aggregate: { total_tokens: number; tool_calls: number; models: string[]; duration_seconds: number };
	missing?: { target: string; error: string }[];
}

async function readUsage(commands: Commands, targets: string[], cwd?: string): Promise<Usage> {
	const usageScript = resolveUsageScriptPath(EXTENSION_DIR);
	const args = [usageScript, "--allow-missing"];
	if (cwd) args.push("--cwd", cwd);
	return JSON.parse(await commands.checked("python3", [...args, "--", ...targets], { timeout: 60_000 }));
}

export async function workerMetadata(job: Job, signal: AbortSignal) {
	const commands = commandRunner(job.worktreePath, signal);
	const openPr = async () => {
		if (!job.branch) return undefined;
		const response = await commands.checked("gh", ["pr", "view", "--json", "number,state,headRefName"], { timeout: 8000 });
		const pr = JSON.parse(response);
		if (pr.state === "OPEN" && pr.headRefName === job.branch) return pr.number as number;
	};
	const [usage, pr, behind] = await Promise.allSettled([
		readUsage(commands, [job.sessionFile ?? job.sessionId], job.worktreePath),
		openPr(),
		commands.checked("git", ["rev-list", "--count", "HEAD..origin/main"]),
	]);
	const metadata: {
		last_context_tokens?: number;
		total_tokens?: number;
		tool_calls?: number;
		usage_error?: string;
		prNumber?: number;
		behindOriginMain?: boolean;
	} = {};
	if (usage.status === "fulfilled" && usage.value.conversations.length) {
		metadata.last_context_tokens = usage.value.conversations[0]?.last_context_tokens;
		metadata.total_tokens = usage.value.aggregate.total_tokens;
		metadata.tool_calls = usage.value.aggregate.tool_calls;
	} else if (usage.status === "fulfilled") {
		metadata.usage_error = usage.value.missing?.[0]?.error ?? "no session found";
	}
	if (pr.status === "fulfilled") metadata.prNumber = pr.value;
	if (behind.status === "fulfilled" && /^\d+$/.test(behind.value.trim())) {
		metadata.behindOriginMain = Number(behind.value.trim()) > 0;
	}
	return metadata;
}

const SyncParams = Type.Object({
	jobId: Type.Optional(Type.String()),
	worktreePath: Type.Optional(Type.String()),
	branch: Type.Optional(Type.String()),
});

const FinalizeParams = Type.Object({
	prNumber: Type.Integer({ minimum: 1 }),
	expectedHeadSha: Type.Optional(
		Type.String({
			pattern: "^[0-9a-fA-F]{7,40}$",
			description:
				"The PR head commit you reviewed and accepted. Required for an open PR unless a watch_pr run in this session passed every gate on the current head.",
		}),
	),
	jobIds: Type.Optional(Type.Array(Type.String())),
	sessionIds: Type.Optional(Type.Array(Type.String())),
	reviewBody: Type.Optional(Type.String({ description: "Review comment to post; posted once per PR head, so a retry does not repeat it." })),
	mergeMethod: Type.Optional(
		StringEnum(MERGE_METHODS, {
			description: "The method the project's instructions name. Default: squash if the repository allows it, else a merge commit.",
		}),
	),
	deleteBranch: Type.Optional(Type.Boolean({ default: true })),
	pullMain: Type.Optional(Type.Boolean({ default: true })),
	cleanup: Type.Optional(
		Type.Boolean({
			default: true,
			description: `false leaves the local worktree and branch, and skips the postMergeCleanup command in ${PROJECT_CONFIG}.`,
		}),
	),
});

function result<T>(text: string, details: T) {
	return { content: [{ type: "text" as const, text }], details };
}

function selectJobs(jobs: Map<string, Job>, ids: string[]) {
	return ids.map((id) => {
		const job = jobs.get(id);
		if (!job) throw new Error(`Unknown jobId "${id}".`);
		return job;
	});
}

function assertIdle(jobs: Iterable<Job>, worktreePath: string) {
	for (const job of jobs) {
		if (job.status === "running" && canonicalizePath(job.worktreePath) === worktreePath) {
			throw new Error(`Worker ${job.jobId} is still running in ${worktreePath}.`);
		}
	}
}

async function safeBranchTip(commands: Commands, branch: string, mergedHead: string) {
	const ref = `refs/heads/${branch}`;
	const local = await commands.run("git", ["show-ref", "--verify", "--quiet", ref]);
	if (local.code === 1) return false;
	if (local.code !== 0) throw new Error(`Could not verify local branch ${branch}: ${local.stderr.trim()}`);
	const ancestry = await commands.run("git", ["merge-base", "--is-ancestor", ref, mergedHead]);
	if (ancestry.code !== 0) throw new Error(`Kept ${branch}: could not prove its tip was included in the merged PR head ${mergedHead}.`);
	return true;
}

async function readAllowedMergeMethods(commands: Commands, repo: Repository) {
	try {
		return parseAllowedMergeMethods(JSON.parse(await commands.checked("gh", ["api", "--hostname", repo.host, `repos/${repo.name}`])));
	} catch {
		return undefined;
	}
}

function deliveryValues(usage: Usage, jobs: Job[], sessions: string[]) {
	const starts = [
		...jobs.map((job) => job.startedAt),
		...usage.conversations.map((conversation) => Date.parse(conversation.started_at ?? "")),
	].filter(Number.isFinite);
	const duration = Math.round(usage.aggregate.duration_seconds);
	const elapsed = starts.length ? `${Math.max(0, Math.round((Date.now() - Math.min(...starts)) / 1000))}s ` : "";
	return [
		usage.aggregate.models.join(", "),
		`${usage.aggregate.total_tokens} (${usage.aggregate.tool_calls} tool calls)`,
		Math.max(jobs.length, sessions.length) - 1,
		`${elapsed}(${duration}s implementation)`,
	];
}

export function registerPrDelivery(
	pi: ExtensionAPI,
	jobs: Map<string, Job>,
	withWorktreeLock: <T>(operation: () => Promise<T>) => Promise<T>,
	prWatchState?: ReturnType<typeof createPrWatchState>,
	locateSessionFile?: SessionLocator,
) {
	pi.registerTool({
		name: "sync_pr_branch",
		label: "Sync PR Branch",
		description: "Fetch origin, merge origin/main into a clean PR worktree without rebasing, and push its branch. Aborts and reports merge conflicts.",
		parameters: SyncParams,
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return withWorktreeLock(async () => {
				const job = params.jobId ? selectJobs(jobs, [params.jobId])[0] : undefined;
				const repoRoot = await findRepoRoot(ctx.cwd, signal);
				const worktrees = await listWorktrees(repoRoot, signal);
				const rawPath = params.worktreePath ?? job?.worktreePath;
				const branch = params.branch ?? job?.branch;
				const target = rawPath
					? worktrees.find((entry) => entry.path === canonicalizePath(path.resolve(ctx.cwd, stripLeadingAt(rawPath))))
					: worktrees.find((entry) => branch && entry.branch === branch);
				if (!target?.branch || isProtectedBranch(target.branch)) throw new Error("Select a registered PR worktree on a non-protected branch.");
				if (branch && branch !== target.branch) throw new Error(`Expected branch ${branch}, found ${target.branch}.`);
				assertIdle(jobs.values(), target.path);
				const commands = commandRunner(target.path, signal);
				if ((await commands.checked("git", ["status", "--porcelain"])).trim()) throw new Error("Worktree must be clean before syncing.");
				const mergeInProgress = await commands.run("git", ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]);
				if (mergeInProgress.code !== 1) throw new Error("Could not verify that the worktree has no in-progress merge.");
				await commands.checked("git", ["fetch", "origin"], { timeout: LONG_TIMEOUT_MS });
				const merge = await commands.run("git", ["merge", "--no-edit", "origin/main"], { timeout: LONG_TIMEOUT_MS });
				if (merge.code !== 0) {
					const recovery = commandRunner(target.path);
					const conflicts = (await recovery.checked("git", ["diff", "--name-only", "--diff-filter=U", "-z"]))
						.split("\0").filter(Boolean);
					const mergeHead = await recovery.run("git", ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"]);
					if (mergeHead.code === 0) await recovery.checked("git", ["merge", "--abort"]);
					if (conflicts.length) {
						if (mergeHead.code !== 0) throw new Error("Conflicts found but git did not report an in-progress merge.");
						return result(`Merge aborted; conflicting files:\n${conflicts.join("\n")}`, { conflicts });
					}
					throw new Error(`git merge failed: ${merge.stderr.trim() || `exit ${merge.code}`}`);
				}
				const commitSha = (await commands.checked("git", ["rev-parse", "HEAD"])).trim();
				await commands.checked("git", ["push", "origin", `HEAD:refs/heads/${target.branch}`], { timeout: LONG_TIMEOUT_MS });
				return result(`Pushed ${target.branch} at ${commitSha}.`, { branch: target.branch, commitSha });
			});
		},
	});

	pi.registerTool({
		name: "finalize_pr",
		label: "Finalize PR",
		description:
			"After accepting a PR, record worker usage, post the review once, merge with the repository's allowed method, fast-forward local main, clean up safely, and run the project's postMergeCleanup command if it declares one.",
		promptGuidelines: [
			"Use finalize_pr only after independent acceptance and all required PR gates pass; pass expectedHeadSha unless watch_pr reported that every gate passed on the current head.",
		],
		parameters: FinalizeParams,
		async execute(_toolCallId, params, signal, _onUpdate, ctx) {
			return withWorktreeLock(async () => {
				const repoRoot = await findRepoRoot(ctx.cwd, signal);
				const commands = commandRunner(repoRoot, signal);
				const repo = await resolveRepository(commands);
				const pr = await readPullRequest(commands, repo.selector, params.prNumber);
				const prArgs = [String(pr.number), "--repo", repo.selector];
				if (pr.state !== "OPEN" && pr.state !== "MERGED") throw new Error(`PR #${pr.number} is ${pr.state}.`);
				const open = pr.state === "OPEN";

				// Everything that can refuse the merge is decided before anything is written.
				const expectedHead = params.expectedHeadSha ?? prWatchState?.getGatesPassedHead(repo.selector, pr.number);
				const targetHeadSha = resolveExpectedHeadSha(pr.headRefOid, expectedHead, { required: open });
				if (open) await requireGates(commands, repo.selector, pr.number, targetHeadSha);
				const mergeMethod = open ? chooseMergeMethod(params.mergeMethod, await readAllowedMergeMethods(commands, repo)) : undefined;

				const worktrees = await listWorktrees(repoRoot, signal);
				const target = !pr.isCrossRepository && !isProtectedBranch(pr.headRefName)
					? worktrees.find((entry) => entry.branch === pr.headRefName)
					: undefined;
				if (target) assertIdle(jobs.values(), target.path);
				const knownJobs = [...jobs.values()].filter((job) => target?.path === canonicalizePath(job.worktreePath) && job.branch === pr.headRefName);
				const explicitJobs = selectJobs(jobs, params.jobIds ?? []);
				if (explicitJobs.some((job) => job.status === "running")) throw new Error("Wait for all associated workers to finish.");
				const selected = explicitJobs.length || params.sessionIds?.length
					? [...new Set([...explicitJobs, ...knownJobs.filter((job) => params.sessionIds?.includes(job.sessionId))])]
					: knownJobs;
				const sessions = [...new Set([...selected.map((job) => job.sessionId), ...(params.sessionIds ?? [])])];
				const deleteBranch = params.deleteBranch ?? true;
				const notes: string[] = [];

				// Delivery record: fills only empty cells, so a retry is harmless; usage problems never block the merge.
				if (sessions.length) {
					const targets = sessionUsageTargets(selected, sessions, locateSessionFile);
					try {
						const usage = await readUsage(commands, targets);
						if (usage.missing?.length) {
							const missing = usage.missing.map((entry) => `${entry.target} (${entry.error})`).join("; ");
							notes.push(`Delivery record not filled, usage missing for: ${missing}. Fill it by hand.`);
						} else {
							const body = fillDeliveryRecord(pr.body, deliveryValues(usage, selected, sessions));
							if (body !== pr.body) {
								await commands.checked("gh", ["pr", "edit", ...prArgs, "--body", body]);
								notes.push("Updated the delivery record.");
							}
						}
					} catch (error) {
						notes.push(`Delivery record not filled: ${error instanceof Error ? error.message : String(error)}. Fill it by hand.`);
					}
				} else {
					notes.push("No associated sessions; the delivery record was left unchanged.");
				}

				if (params.reviewBody?.trim()) {
					const marker = reviewMarker(pr.number, targetHeadSha);
					const comments = await githubApi(commands, repo, `issues/${pr.number}/comments`);
					if (hasMarkedComment(comments, marker)) {
						notes.push("The review comment for this head was already posted; not posted again.");
					} else {
						await commands.checked("gh", ["pr", "comment", ...prArgs, "--body", appendMarker(params.reviewBody, marker)]);
						notes.push("Posted the review comment.");
					}
				}

				if (open) {
					await requireGates(commands, repo.selector, pr.number, targetHeadSha);
					const merge = ["pr", "merge", ...prArgs, `--${mergeMethod}`, "--match-head-commit", targetHeadSha];
					const outcome = await commands.run("gh", merge, { timeout: LONG_TIMEOUT_MS });
					const confirmed = await readPullRequest(commands, repo.selector, pr.number);
					if (confirmed.state !== "MERGED" || confirmed.headRefOid !== targetHeadSha) {
						throw new Error(`Merge not confirmed for PR #${pr.number} at ${targetHeadSha}; local cleanup skipped. ${outcome.stderr.trim()}`);
					}
					notes.push(`Merged with --${mergeMethod}.`);
					if (outcome.code !== 0) notes.push(`Merge confirmed, but gh reported: ${outcome.stderr.trim().slice(-500)}`);
				}

				// Deleting the head branch closes PRs stacked on it, so move them to this PR's base first,
				// and only once the merge is confirmed.
				if (deleteBranch && !pr.isCrossRepository && !isProtectedBranch(pr.headRefName)) {
					try {
						// Every page: gh pr list stops at 30 by default.
						const stacked = await githubApi(commands, repo, `pulls?state=open&base=${encodeURIComponent(pr.headRefName)}`) as { number: number }[];
						for (const dependent of stacked) {
							await commands.checked("gh", ["pr", "edit", String(dependent.number), "--repo", repo.selector, "--base", pr.baseRefName]);
							notes.push(`Moved stacked PR #${dependent.number} to ${pr.baseRefName}.`);
						}
						const deleted = await commands.run("gh", [
							"api", "--hostname", repo.host, "-X", "DELETE", `repos/${repo.name}/git/refs/heads/${pr.headRefName}`,
						]);
						if (deleted.code === 0) notes.push(`Deleted remote branch ${pr.headRefName}.`);
					} catch (error) {
						notes.push(`Remote branch kept: ${error instanceof Error ? error.message : String(error)}`);
					}
				}

				if (params.pullMain ?? true) {
					try {
						await commands.checked("git", ["fetch", "origin"], { timeout: LONG_TIMEOUT_MS });
						const main = worktrees.find((entry) => entry.branch === "main");
						if (main) {
							assertIdle(jobs.values(), main.path);
							await commands.checked("git", ["pull", "--ff-only", "origin", "main"], { cwd: main.path, timeout: LONG_TIMEOUT_MS });
						} else {
							await commands.checked("git", ["fetch", ".", "refs/remotes/origin/main:refs/heads/main"]);
						}
						notes.push("Updated local main from origin/main.");
					} catch (error) {
						notes.push(`Local main update failed: ${String(error)}`);
					}
				}
				const cleanup = params.cleanup ?? true;
				if (cleanup && !pr.isCrossRepository && !isProtectedBranch(pr.headRefName)) {
					try {
						if (await safeBranchTip(commands, pr.headRefName, targetHeadSha)) {
							if (target) {
								await removeWorktree({ cwd: ctx.cwd, worktreePath: target.path, force: false, signal });
								notes.push(`Removed ${target.path}.`);
							}
							if (deleteBranch) {
								await deleteLocalBranch(repoRoot, pr.headRefName, signal);
								notes.push(`Deleted local branch ${pr.headRefName}.`);
							}
						}
					} catch (error) {
						notes.push(`Local cleanup incomplete: ${String(error)}`);
					}
				}
				if (cleanup) {
					// The project's own cleanup, declared in its main checkout, as orch.py merge runs it.
					try {
						const main = worktrees.find((entry) => entry.isMain);
						const config = main ? path.join(main.path, PROJECT_CONFIG) : undefined;
						const declared = config !== undefined && existsSync(config);
						// On a PR branch the declaration is unreviewed; finalize_pr updates and reads main only.
						if (declared && main?.branch !== "main") {
							notes.push(`Project post-merge cleanup skipped: the main checkout is on ${main?.branch ?? "a detached HEAD"}, not main.`);
						}
						const command = declared && main?.branch === "main" ? parseProjectCleanup(readFileSync(config, "utf8")) : undefined;
						if (main && command) {
							const env = { ...process.env, ORCH_PR: String(pr.number), ORCH_BRANCH: pr.headRefName, ORCH_SHA: targetHeadSha };
							const outcome = await commands.run(command[0], command.slice(1), { cwd: main.path, env, timeout: LONG_TIMEOUT_MS });
							const output = [outcome.stdout, outcome.stderr].map((text) => text.trim()).filter(Boolean).join("\n").slice(-1500);
							notes.push(outcome.code === 0 && !outcome.killed
								? `Ran the project's post-merge cleanup: ${command.join(" ")}.`
								: `The project's post-merge cleanup ${command.join(" ")} failed (${outcome.killed ? "stopped" : `exit ${outcome.code}`}): ${output}`);
						}
					} catch (error) {
						notes.push(`Project post-merge cleanup not run: ${error instanceof Error ? error.message : String(error)}`);
					}
				}
				return result([`PR #${pr.number} merged.`, ...notes].join("\n"), { prNumber: pr.number, merged: true, notes });
			});
		},
	});
}
