import { execCommand } from "./helpers.mjs";

// Quick queries use the default; operations that touch the network or check out files get longer.
export const QUICK_TIMEOUT_MS = 30_000;
export const LONG_TIMEOUT_MS = 300_000;

export interface CommandResult {
	stdout: string;
	stderr: string;
	code: number;
	killed: boolean;
	truncated: boolean;
}

export interface CommandOptions {
	cwd?: string;
	env?: NodeJS.ProcessEnv;
	timeout?: number;
	maxBuffer?: number;
}

export function commandRunner(cwd: string, signal?: AbortSignal) {
	const run = (command: string, args: string[], options?: CommandOptions): Promise<CommandResult> => {
		signal?.throwIfAborted();
		return execCommand(command, args, { cwd, signal, timeout: QUICK_TIMEOUT_MS, ...options });
	};
	const checked = async (command: string, args: string[], options?: CommandOptions) => {
		const result = await run(command, args, options);
		if (result.code !== 0 || result.killed || result.truncated) {
			const reason = result.killed
				? `timed out or was stopped after ${(options?.timeout ?? QUICK_TIMEOUT_MS) / 1000}s`
				: result.stderr.trim() || result.stdout.trim() || `exit ${result.code}`;
			throw new Error(`${command} ${args[0]}: ${reason.slice(-1500)}`);
		}
		return result.stdout;
	};
	return { run, checked };
}

export type Commands = ReturnType<typeof commandRunner>;

export interface PullRequest {
	number: number;
	headRefOid: string;
	headRefName: string;
	baseRefName: string;
	isCrossRepository: boolean;
	state: string;
	body: string;
}

export async function readPullRequest(commands: Commands, repo: string, number: number): Promise<PullRequest> {
	const fields = "number,headRefOid,headRefName,baseRefName,isCrossRepository,state,body";
	return JSON.parse(await commands.checked("gh", ["pr", "view", String(number), "--repo", repo, "--json", fields]));
}

export interface Repository {
	host: string;
	name: string;
	selector: string;
}

export async function resolveRepository(commands: Commands, repo?: string): Promise<Repository> {
	if (repo && !/^(?:[\w.-]+\/)?[\w.-]+\/[\w.-]+$/.test(repo)) {
		throw new Error("Use OWNER/REPO or HOST/OWNER/REPO for repo.");
	}
	const args = ["repo", "view"];
	if (repo) args.push(repo);
	const data: { nameWithOwner: string; url: string } = JSON.parse(
		await commands.checked("gh", [...args, "--json", "nameWithOwner,url"]),
	);
	const host = new URL(data.url).hostname;
	return { host, name: data.nameWithOwner, selector: `${host}/${data.nameWithOwner}` };
}

export async function githubApi(commands: Commands, repo: Repository, endpoint: string): Promise<any[]> {
	const separator = endpoint.includes("?") ? "&" : "?";
	const response = await commands.checked("gh", [
		"api", "--hostname", repo.host, "--paginate", "--slurp", `repos/${repo.name}/${endpoint}${separator}per_page=100`,
	]);
	return JSON.parse(response).flat();
}
