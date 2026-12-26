// Pi adapter for agent-guard: Pi has no command hooks, so this extension hands each bash tool call to
// bin/agent-guard in the same JSON shape Claude Code's PreToolUse hook gets, and blocks the call when the
// guard refuses it (exit 2, the reason on stderr). Anything else, a guard error included, lets it run.
import { spawn } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { type ExtensionAPI, isToolCallEventType } from "@earendil-works/pi-coding-agent";

const GUARD = join(dirname(fileURLToPath(import.meta.url)), "..", "bin", "agent-guard");
const TIMEOUT_MS = 10_000;

function runGuard(payload: string): Promise<{ status: number | null; stderr: string }> {
	return new Promise((resolve) => {
		let stderr = "";
		let child;
		try {
			child = spawn(GUARD, ["hook", "--agent", "pi"], { stdio: ["pipe", "ignore", "pipe"], timeout: TIMEOUT_MS });
		} catch {
			resolve({ status: null, stderr: "" });
			return;
		}
		child.stderr.on("data", (chunk) => {
			stderr += chunk;
		});
		child.on("error", () => resolve({ status: null, stderr: "" }));
		child.on("close", (status) => resolve({ status, stderr }));
		child.stdin.on("error", () => {});
		child.stdin.end(payload);
	});
}

export default function (pi: ExtensionAPI) {
	pi.on("tool_call", async (event, ctx) => {
		if (!isToolCallEventType("bash", event)) return;
		const payload = JSON.stringify({
			hook_event_name: "PreToolUse",
			tool_name: "Bash",
			tool_input: { command: event.input.command },
			cwd: ctx.cwd,
		});
		const { status, stderr } = await runGuard(payload);
		if (status === 2) {
			return { block: true, reason: stderr.trim() || "agent-guard refused this command." };
		}
	});
}
