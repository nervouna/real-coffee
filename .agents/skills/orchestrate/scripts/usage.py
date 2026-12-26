#!/usr/bin/env python3

import argparse
from datetime import datetime, timezone
import glob
import json
import os
import sys

ANTIGRAVITY_HOME = "~/.gemini"

DEFAULT_PI_AGENT_DIR = "~/.pi/agent"

DEFAULT_CODEX_HOME = "~/.codex"

DEFAULT_CLAUDE_CONFIG_DIR = "~/.claude"

# Rollout items that are tool calls, and `codex exec --json` items that are.
CODEX_ROLLOUT_TOOL_ITEMS = (
    "function_call",
    "custom_tool_call",
    "local_shell_call",
    "web_search_call",
    "tool_search_call",
    "mcp_tool_call",
)
CODEX_EXEC_TOOL_ITEMS = (
    "command_execution",
    "file_change",
    "mcp_tool_call",
    "web_search",
)

ANTIGRAVITY_TOKEN_FIELDS = (
    "input_tokens",
    "cache_read_tokens",
    "output_tokens",
)

PI_USAGE_FIELDS = (
    "input",
    "cacheRead",
    "cacheWrite",
    "output",
)

CLAUDE_CODE_USAGE_FIELDS = (
    "input_tokens",
    "cache_read_input_tokens",
    "cache_creation_input_tokens",
    "output_tokens",
)


EPOCH = datetime.fromtimestamp(0, timezone.utc)


class UsageError(ValueError):
    pass


def build_parser():
    parser = argparse.ArgumentParser(
        description=(
            "Summarize token usage, tool calls, models and duration of Pi sessions, "
            "Codex sessions, Claude Code sessions and subagents, and Antigravity "
            "conversations as JSON."
        ),
    )
    parser.add_argument(
        "--app-data-dir",
        help=(
            "Antigravity app data directory (the one holding brain/). Default: every "
            "directory under ~/.gemini that has a brain/ subdirectory, such as "
            "~/.gemini/antigravity (IDE) and ~/.gemini/antigravity-cli (agy)."
        ),
    )
    parser.add_argument(
        "--pi-agent-dir",
        help="Pi agent directory. Default: $PI_CODING_AGENT_DIR, else ~/.pi/agent.",
    )
    parser.add_argument(
        "--pi-session-dir",
        help=(
            "Pi session directory. Default: $PI_CODING_AGENT_SESSION_DIR, else the "
            "sessionDir setting (project .pi/settings.json over <agent dir>/settings.json), "
            "else <agent dir>/sessions."
        ),
    )
    parser.add_argument(
        "--codex-home",
        help="Codex home directory. Default: $CODEX_HOME, else ~/.codex.",
    )
    parser.add_argument(
        "--claude-config-dir",
        help="Claude Code config directory. Default: $CLAUDE_CONFIG_DIR, else ~/.claude.",
    )
    parser.add_argument(
        "--since",
        help=(
            "Count only usage recorded at or after this ISO time (no offset: local time). "
            "With --until, measures one stretch of a long session, such as the orchestrator's "
            "work on one PR."
        ),
    )
    parser.add_argument(
        "--until",
        help="Count only usage recorded before this ISO time (no offset: local time).",
    )
    parser.add_argument(
        "--cwd",
        help=(
            "Directory the Pi session was started in: only sessions recorded for it match "
            "an ID, and its .pi/settings.json is read for sessionDir. Default for settings: "
            "the current directory."
        ),
    )
    parser.add_argument(
        "--allow-missing",
        action="store_true",
        help="Report targets that cannot be found under \"missing\" instead of failing.",
    )
    parser.add_argument(
        "targets",
        nargs="+",
        help=(
            "Pi session ID (or unique prefix), Codex session ID, Claude Code session ID or "
            "subagent agentId, Antigravity conversation ID, or the path of a session, "
            "transcript or `codex exec --json` .jsonl file."
        ),
    )
    return parser


def parse_args(argv=None):
    return build_parser().parse_args(argv)


def expand(path, base_dir=None):
    expanded = os.path.expanduser(path)
    if base_dir is not None and not os.path.isabs(expanded):
        expanded = os.path.join(base_dir, expanded)
    return os.path.abspath(expanded)


def candidate_app_data_dirs(app_data_dir):
    if app_data_dir:
        return [expand(app_data_dir)]
    root = expand(ANTIGRAVITY_HOME)
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return []
    return [
        os.path.join(root, name)
        for name in names
        if os.path.isdir(os.path.join(root, name, "brain"))
    ]


def resolve_pi_agent_dir(pi_agent_dir):
    if pi_agent_dir:
        return expand(pi_agent_dir)
    env_dir = os.environ.get("PI_CODING_AGENT_DIR")
    if env_dir:
        return expand(env_dir)
    return expand(DEFAULT_PI_AGENT_DIR)


def read_session_dir_setting(path):
    try:
        with open(path, encoding="utf-8-sig") as handle:
            settings = json.load(handle)
    except (OSError, ValueError):
        return None
    value = settings.get("sessionDir") if isinstance(settings, dict) else None
    return value if isinstance(value, str) and value else None


def resolve_pi_session_dir(pi_session_dir, agent_dir, cwd):
    """Return (directory, flat). Pi keeps a custom session dir flat and the
    default one grouped in one subfolder per working directory."""
    if pi_session_dir:
        return expand(pi_session_dir, cwd), True
    env_dir = os.environ.get("PI_CODING_AGENT_SESSION_DIR")
    if env_dir:
        return expand(env_dir, cwd), True
    configured = read_session_dir_setting(os.path.join(cwd, ".pi", "settings.json"))
    if configured is None:
        configured = read_session_dir_setting(os.path.join(agent_dir, "settings.json"))
    if configured is not None:
        return expand(configured, cwd), True
    return os.path.join(agent_dir, "sessions"), False


def read_pi_session_header(path):
    try:
        with open(path, encoding="utf-8") as handle:
            header = json.loads(handle.readline())
    except (OSError, ValueError):
        return None
    if not isinstance(header, dict) or header.get("type") != "session":
        return None
    return header


def extract_pi_session_id(path):
    stem = os.path.splitext(os.path.basename(path))[0]
    if "_" in stem:
        return stem.split("_", 1)[1]
    return stem


def list_pi_session_files(session_dir, flat):
    pattern = "*.jsonl" if flat else os.path.join("*", "*.jsonl")
    return sorted(
        candidate
        for candidate in glob.glob(os.path.join(session_dir, pattern))
        if os.path.isfile(candidate)
    )


def same_dir(left, right):
    return os.path.realpath(left) == os.path.realpath(right)


def describe_matches(matches):
    return "; ".join(f"{path} (cwd {cwd or 'unknown'})" for _, path, cwd in matches)


def resolve_pi_session_path(target, session_dir, flat, filter_cwd):
    exact_matches = []
    prefix_matches = []
    for candidate in list_pi_session_files(session_dir, flat):
        header = read_pi_session_header(candidate)
        session_id = header.get("id") if header else None
        if not isinstance(session_id, str) or not session_id:
            session_id = extract_pi_session_id(candidate)
        session_cwd = header.get("cwd") if header else None
        if filter_cwd and not (session_cwd and same_dir(session_cwd, filter_cwd)):
            continue
        match = (session_id, candidate, session_cwd)
        if session_id == target or os.path.basename(candidate) == target:
            exact_matches.append(match)
        elif session_id.startswith(target):
            prefix_matches.append(match)

    hint = "pass --cwd <session directory> or the session file path"
    if len(exact_matches) == 1:
        return exact_matches[0][:2]
    if len(exact_matches) > 1:
        raise FileNotFoundError(
            f"Ambiguous Pi session ID {target}: {describe_matches(exact_matches)}; {hint}"
        )
    if len(prefix_matches) == 1:
        return prefix_matches[0][:2]
    if len(prefix_matches) > 1:
        raise FileNotFoundError(
            f"Ambiguous Pi session ID prefix {target}: {describe_matches(prefix_matches)}; {hint}"
        )
    return None


def resolve_codex_home(codex_home):
    if codex_home:
        return expand(codex_home)
    env_dir = os.environ.get("CODEX_HOME")
    if env_dir:
        return expand(env_dir)
    return expand(DEFAULT_CODEX_HOME)


def find_codex_rollouts(session_id, codex_home):
    """Rollout files of one Codex session; a resumed session can span several."""
    if not session_id or any(ch in session_id for ch in "*?[]/\\"):
        return []
    matches = []
    for folder in ("sessions", "archived_sessions"):
        pattern = os.path.join(codex_home, folder, "**", f"rollout-*-{session_id}.jsonl")
        matches.extend(glob.glob(pattern, recursive=True))
    return sorted(set(matches))


def resolve_claude_config_dir(claude_config_dir):
    if claude_config_dir:
        return expand(claude_config_dir)
    env_dir = os.environ.get("CLAUDE_CONFIG_DIR")
    if env_dir:
        return expand(env_dir)
    return expand(DEFAULT_CLAUDE_CONFIG_DIR)


def find_claude_code_transcripts(target, config_dir):
    """A subagent's transcript (projects/<project>/<session>/subagents/agent-<agentId>.jsonl)
    or a session's own (projects/<project>/<session>.jsonl)."""
    if not target or any(ch in target for ch in "*?[]/\\"):
        return []
    projects = os.path.join(config_dir, "projects")
    agent_id = target[len("agent-"):] if target.startswith("agent-") else target
    matches = glob.glob(os.path.join(projects, "*", "*", "subagents", f"agent-{agent_id}.jsonl"))
    matches += glob.glob(os.path.join(projects, "*", f"{target}.jsonl"))
    return sorted(set(matches))


def resolve_transcript_path(target, args):
    if os.path.isfile(target):
        return os.path.basename(target), target
    for base_dir in candidate_app_data_dirs(args.app_data_dir):
        candidate = os.path.join(
            base_dir,
            "brain",
            target,
            ".system_generated",
            "logs",
            "transcript.jsonl",
        )
        if os.path.isfile(candidate):
            return target, candidate
    cwd = expand(args.cwd) if args.cwd else os.getcwd()
    agent_dir = resolve_pi_agent_dir(args.pi_agent_dir)
    session_dir, flat = resolve_pi_session_dir(args.pi_session_dir, agent_dir, cwd)
    pi_match = resolve_pi_session_path(
        target, session_dir, flat, cwd if args.cwd else None
    )
    if pi_match is not None:
        return pi_match
    codex_home = resolve_codex_home(getattr(args, "codex_home", None))
    rollouts = find_codex_rollouts(target, codex_home)
    if rollouts:
        return target, rollouts
    claude_dir = resolve_claude_config_dir(getattr(args, "claude_config_dir", None))
    claude_transcripts = find_claude_code_transcripts(target, claude_dir)
    if claude_transcripts:
        return target, claude_transcripts
    raise FileNotFoundError(
        f"Transcript or session not found for {target} (Pi sessions searched in "
        f"{session_dir}, Codex sessions in {codex_home}, Claude Code sessions in "
        f"{os.path.join(claude_dir, 'projects')})"
    )


def parse_timestamp(raw_value):
    if not raw_value:
        return None
    normalized = raw_value
    if raw_value.endswith("Z"):
        normalized = raw_value[:-1] + "+00:00"
    return datetime.fromisoformat(normalized)


def aware(parsed):
    return parsed if parsed.tzinfo is not None else parsed.astimezone()


def parse_window(since, until):
    """(since, until) as aware datetimes, or None when neither is given."""
    if not since and not until:
        return None
    try:
        window = tuple(aware(parse_timestamp(raw)) if raw else None for raw in (since, until))
    except ValueError as error:
        raise UsageError(f"--since/--until: {error}")
    if window[0] and window[1] and window[1] <= window[0]:
        raise UsageError("--until must be later than --since")
    return window


def record_time(raw_timestamp):
    try:
        parsed = parse_timestamp(raw_timestamp)
    except (TypeError, ValueError):
        return None
    return aware(parsed) if parsed is not None else None


def in_window(raw_timestamp, window):
    if window is None:
        return True
    moment = record_time(raw_timestamp)
    if moment is None:
        return False
    since, until = window
    return (since is None or moment >= since) and (until is None or moment < until)


def before_window(raw_timestamp, window):
    moment = record_time(raw_timestamp)
    return moment is not None and window[0] is not None and moment < window[0]


def read_int(mapping, key):
    value = mapping.get(key)
    if value is None:
        return 0
    return int(value)


def has_any_field(mapping, fields):
    for field in fields:
        if field in mapping:
            return True
    return False


def load_jsonl(path):
    records = []
    with open(path, encoding="utf-8") as handle:
        for raw_line in handle:
            line = raw_line.strip()
            if not line:
                continue
            records.append(json.loads(line))
    return records


def is_pi_session(records):
    if not records:
        return False
    first = records[0]
    if first.get("type") == "session":
        return True
    for record in records:
        record_type = record.get("type")
        if record_type == "message" and isinstance(record.get("message"), dict):
            return True
        if record_type == "usage" and isinstance(record.get("usage"), dict):
            return True
    return False


def update_time_bounds(raw_timestamp, bounds):
    parsed_time = parse_timestamp(raw_timestamp)
    if parsed_time is None:
        return
    if bounds["earliest"] is None or parsed_time < bounds["earliest"]:
        bounds["earliest"] = parsed_time
        bounds["started_at"] = raw_timestamp
    if bounds["latest"] is None or parsed_time > bounds["latest"]:
        bounds["latest"] = parsed_time
        bounds["ended_at"] = raw_timestamp


def format_duration(bounds):
    if bounds["earliest"] is None or bounds["latest"] is None:
        return 0.0
    return round((bounds["latest"] - bounds["earliest"]).total_seconds(), 1)


def summarize_antigravity_transcript(conversation_id, records, window=None):
    models = []
    turns = 0
    tool_calls = 0
    input_tokens = 0
    cache_read_tokens = 0
    cache_write_tokens = 0
    output_tokens = 0
    last_context_tokens = 0
    bounds = {
        "earliest": None,
        "latest": None,
        "started_at": None,
        "ended_at": None,
    }

    for step in records:
        if not in_window(step.get("created_at"), window):
            continue
        update_time_bounds(step.get("created_at"), bounds)

        if step.get("source") != "MODEL":
            continue

        model_name = step.get("model")
        if model_name and model_name not in models:
            models.append(model_name)

        step_tool_calls = step.get("tool_calls")
        if isinstance(step_tool_calls, list):
            tool_calls += len(step_tool_calls)

        if has_any_field(step, ANTIGRAVITY_TOKEN_FIELDS):
            turns += 1
            step_input = read_int(step, "input_tokens")
            step_cache_read = read_int(step, "cache_read_tokens")
            step_output = read_int(step, "output_tokens")
            input_tokens += step_input
            cache_read_tokens += step_cache_read
            output_tokens += step_output
            last_context_tokens = step_input + step_cache_read

    total_tokens = input_tokens + cache_read_tokens + cache_write_tokens + output_tokens
    return {
        "conversation_id": conversation_id,
        "models": models,
        "turns": turns,
        "tool_calls": tool_calls,
        "input_tokens": input_tokens,
        "cache_read_tokens": cache_read_tokens,
        "cache_write_tokens": cache_write_tokens,
        "output_tokens": output_tokens,
        "total_tokens": total_tokens,
        "last_context_tokens": last_context_tokens,
        "started_at": bounds["started_at"],
        "ended_at": bounds["ended_at"],
        "duration_seconds": format_duration(bounds),
    }


def summarize_pi_session(conversation_id, records, window=None):
    resolved_id = conversation_id
    models = []
    turns = 0
    tool_calls = 0
    input_tokens = 0
    cache_read_tokens = 0
    cache_write_tokens = 0
    output_tokens = 0
    last_context_tokens = 0
    bounds = {
        "earliest": None,
        "latest": None,
        "started_at": None,
        "ended_at": None,
    }

    for entry in records:
        entry_type = entry.get("type")

        if entry_type == "session":
            header_id = entry.get("id")
            if header_id:
                resolved_id = header_id
            if window is None:
                update_time_bounds(entry.get("timestamp"), bounds)
            continue

        if not in_window(entry.get("timestamp"), window):
            continue
        update_time_bounds(entry.get("timestamp"), bounds)

        if entry_type == "message":
            message = entry.get("message")
            if not isinstance(message, dict) or message.get("role") != "assistant":
                continue

            model_name = message.get("model")
            if model_name and model_name not in models:
                models.append(model_name)

            content = message.get("content")
            if isinstance(content, list):
                for block in content:
                    if isinstance(block, dict) and block.get("type") == "toolCall":
                        tool_calls += 1

            usage = message.get("usage")
            if isinstance(usage, dict) and has_any_field(usage, PI_USAGE_FIELDS):
                turns += 1
                step_input = read_int(usage, "input")
                step_cache_read = read_int(usage, "cacheRead")
                step_cache_write = read_int(usage, "cacheWrite")
                step_output = read_int(usage, "output")
                input_tokens += step_input
                cache_read_tokens += step_cache_read
                cache_write_tokens += step_cache_write
                output_tokens += step_output
                last_context_tokens = step_input + step_cache_read + step_cache_write
            continue

        if entry_type in ("usage", "compaction"):
            model_name = entry.get("model")
            if model_name and model_name not in models:
                models.append(model_name)

            usage = entry.get("usage")
            if isinstance(usage, dict) and has_any_field(usage, PI_USAGE_FIELDS):
                input_tokens += read_int(usage, "input")
                cache_read_tokens += read_int(usage, "cacheRead")
                cache_write_tokens += read_int(usage, "cacheWrite")
                output_tokens += read_int(usage, "output")

    total_tokens = input_tokens + cache_read_tokens + cache_write_tokens + output_tokens
    return {
        "conversation_id": resolved_id,
        "models": models,
        "turns": turns,
        "tool_calls": tool_calls,
        "input_tokens": input_tokens,
        "cache_read_tokens": cache_read_tokens,
        "cache_write_tokens": cache_write_tokens,
        "output_tokens": output_tokens,
        "total_tokens": total_tokens,
        "last_context_tokens": last_context_tokens,
        "started_at": bounds["started_at"],
        "ended_at": bounds["ended_at"],
        "duration_seconds": format_duration(bounds),
    }


def is_codex_rollout(records):
    return bool(records) and records[0].get("type") == "session_meta" and isinstance(
        records[0].get("payload"), dict
    )


def is_codex_exec_output(records):
    return any(record.get("type") in ("thread.started", "turn.completed") for record in records)


def empty_summary(conversation_id):
    return {
        "conversation_id": conversation_id,
        "models": [],
        "turns": 0,
        "tool_calls": 0,
        "input_tokens": 0,
        "cache_read_tokens": 0,
        "cache_write_tokens": 0,
        "output_tokens": 0,
        "total_tokens": 0,
        "last_context_tokens": 0,
        "started_at": None,
        "ended_at": None,
        "duration_seconds": 0.0,
    }


def summarize_codex_rollout(conversation_id, records, window=None):
    """A Codex rollout file: token_count events carry cumulative usage, where
    input_tokens includes cached_input_tokens and total = input + output. With a window,
    the usage is the last total inside it minus the last total before it."""
    summary = empty_summary(conversation_id)
    bounds = {"earliest": None, "latest": None, "started_at": None, "ended_at": None}
    totals = None
    baseline = None
    for record in records:
        payload = record.get("payload")
        record_type = record.get("type")
        if record_type == "session_meta" and isinstance(payload, dict) and payload.get("id"):
            summary["conversation_id"] = payload["id"]
        if not in_window(record.get("timestamp"), window):
            if (
                window is not None
                and record_type == "event_msg"
                and isinstance(payload, dict)
                and payload.get("type") == "token_count"
                and isinstance(payload.get("info"), dict)
                and isinstance(payload["info"].get("total_token_usage"), dict)
                and before_window(record.get("timestamp"), window)
            ):
                baseline = payload["info"]["total_token_usage"]
            continue
        update_time_bounds(record.get("timestamp"), bounds)
        if not isinstance(payload, dict):
            continue
        if record_type == "session_meta":
            continue
        elif record_type == "turn_context":
            model_name = payload.get("model")
            if model_name and model_name not in summary["models"]:
                summary["models"].append(model_name)
        elif record_type == "response_item" and payload.get("type") in CODEX_ROLLOUT_TOOL_ITEMS:
            summary["tool_calls"] += 1
        elif record_type == "event_msg" and payload.get("type") == "token_count":
            info = payload.get("info")
            if not isinstance(info, dict):
                continue
            if isinstance(info.get("total_token_usage"), dict):
                totals = info["total_token_usage"]
            last = info.get("last_token_usage")
            if isinstance(last, dict):
                summary["turns"] += 1
                summary["last_context_tokens"] = read_int(last, "input_tokens")
    if totals:
        apply_codex_usage(summary, subtract_usage(totals, baseline) if baseline else totals)
    summary["started_at"] = bounds["started_at"]
    summary["ended_at"] = bounds["ended_at"]
    summary["duration_seconds"] = format_duration(bounds)
    return summary


def subtract_usage(totals, baseline):
    keys = set(totals) | set(baseline)
    return {key: max(0, read_int(totals, key) - read_int(baseline, key)) for key in keys}


def apply_codex_usage(summary, usage):
    total_input = read_int(usage, "input_tokens")
    cached = min(read_int(usage, "cached_input_tokens"), total_input)
    output = read_int(usage, "output_tokens")
    summary["input_tokens"] += total_input - cached
    summary["cache_read_tokens"] += cached
    summary["cache_write_tokens"] += read_int(usage, "cache_write_input_tokens")
    summary["output_tokens"] += output
    summary["total_tokens"] += read_int(usage, "total_tokens") or total_input + output


def summarize_codex_exec_output(conversation_id, records, window=None):
    """`codex exec --json` output: usage per turn, no model or timestamps."""
    if window is not None:
        raise UsageError(
            f"{conversation_id}: `codex exec --json` output has no timestamps, so "
            "--since/--until cannot apply; pass the session's rollout instead"
        )
    summary = empty_summary(conversation_id)
    for record in records:
        record_type = record.get("type")
        if record_type == "thread.started" and record.get("thread_id"):
            summary["conversation_id"] = record["thread_id"]
        elif record_type == "turn.completed" and isinstance(record.get("usage"), dict):
            summary["turns"] += 1
            apply_codex_usage(summary, record["usage"])
            summary["last_context_tokens"] = read_int(record["usage"], "input_tokens")
        elif record_type == "item.completed":
            item = record.get("item")
            if isinstance(item, dict) and item.get("type") in CODEX_EXEC_TOOL_ITEMS:
                summary["tool_calls"] += 1
    return summary


def is_claude_code_transcript(records):
    return any(
        record.get("type") in ("user", "assistant")
        and isinstance(record.get("message"), dict)
        and "uuid" in record
        and "sessionId" in record
        for record in records
    )


def new_claimed():
    """What one run has counted from Claude Code transcripts, so that no copy counts it again."""
    return {"entries": set(), "messages": set(), "tools": set()}


def claude_code_entry_key(record):
    """A record's identity across copies. Bookkeeping records without a uuid (API request logs)
    only feed the time bounds, so their type, timestamp and id are identity enough."""
    return record.get("uuid") or (record.get("type"), record.get("timestamp"), record.get("id"))


def claude_code_entries(files, claimed):
    """The records of a session's or subagent's transcript files, each counted once. A forked
    session copies its parent's transcript and its subagents' transcripts with every record
    unchanged (uuid, message id, timestamp), so the copies overlap the original. A session
    file can also hold subagent (sidechain) records; those belong to the subagent and are left
    out when the file has main-thread records."""
    entries = []
    keys = set()
    for records in files:
        main_thread = any(
            record.get("type") == "assistant" and not record.get("isSidechain")
            for record in records
        )
        for record in records:
            key = claude_code_entry_key(record)
            if key in keys or key in claimed["entries"]:
                continue
            if main_thread and record.get("isSidechain"):
                continue
            keys.add(key)
            entries.append(record)
    claimed["entries"].update(keys)
    if len(files) > 1:
        # Copies that each went on after the fork interleave; put their records in time order.
        entries.sort(
            key=lambda record: (record_time(record.get("timestamp")) or EPOCH).timestamp()
        )
    return entries


def summarize_claude_code(conversation_id, files, window=None, claimed=None):
    """One Claude Code session or subagent: its transcript files, the original and the copies
    forked sessions keep of it. Records and responses another target of the run already
    counted (claimed) are left out. One API response is written as several records, one per
    content block, that repeat its message id and usage, so usage counts once per message id."""
    claimed = new_claimed() if claimed is None else claimed
    summary = empty_summary(conversation_id)
    bounds = {"earliest": None, "latest": None, "started_at": None, "ended_at": None}
    usage_by_message = {}
    order = []
    tool_ids = set()
    unnamed_tool_calls = 0
    for record in claude_code_entries(files, claimed):
        if not in_window(record.get("timestamp"), window):
            continue
        update_time_bounds(record.get("timestamp"), bounds)
        message = record.get("message")
        if record.get("type") != "assistant" or not isinstance(message, dict):
            continue
        model_name = message.get("model")
        if not model_name or model_name.startswith("<"):
            continue
        if model_name not in summary["models"]:
            summary["models"].append(model_name)
        content = message.get("content")
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "tool_use":
                    if not block.get("id"):
                        unnamed_tool_calls += 1
                    elif block["id"] not in claimed["tools"]:
                        tool_ids.add(block["id"])
        key = message.get("id") or record.get("requestId") or record.get("uuid")
        usage = message.get("usage")
        if key in claimed["messages"]:
            continue
        if isinstance(usage, dict) and has_any_field(usage, CLAUDE_CODE_USAGE_FIELDS):
            if key not in usage_by_message:
                order.append(key)
            usage_by_message[key] = usage
    claimed["messages"].update(order)
    claimed["tools"].update(tool_ids)
    for key in order:
        usage = usage_by_message[key]
        step_input = read_int(usage, "input_tokens")
        step_cache_read = read_int(usage, "cache_read_input_tokens")
        step_cache_write = read_int(usage, "cache_creation_input_tokens")
        summary["turns"] += 1
        summary["input_tokens"] += step_input
        summary["cache_read_tokens"] += step_cache_read
        summary["cache_write_tokens"] += step_cache_write
        summary["output_tokens"] += read_int(usage, "output_tokens")
        summary["last_context_tokens"] = step_input + step_cache_read + step_cache_write
    summary["tool_calls"] = len(tool_ids) + unnamed_tool_calls
    summary["total_tokens"] = (
        summary["input_tokens"]
        + summary["cache_read_tokens"]
        + summary["cache_write_tokens"]
        + summary["output_tokens"]
    )
    summary["started_at"] = bounds["started_at"]
    summary["ended_at"] = bounds["ended_at"]
    summary["duration_seconds"] = format_duration(bounds)
    return summary


def merge_summaries(conversation_id, summaries):
    if len(summaries) == 1:
        return summaries[0]
    merged = build_aggregate(summaries)
    merged["conversation_id"] = summaries[0]["conversation_id"] or conversation_id
    merged["last_context_tokens"] = summaries[-1]["last_context_tokens"]
    starts = [s["started_at"] for s in summaries if s["started_at"]]
    ends = [s["ended_at"] for s in summaries if s["ended_at"]]
    merged["started_at"] = min(starts, key=parse_timestamp) if starts else None
    merged["ended_at"] = max(ends, key=parse_timestamp) if ends else None
    return merged


def summarized_sources(paths, codex_home=None):
    """The files a summary actually reads: a `codex exec --json` file stands for its session's
    rollouts when those exist. Two targets with the same sources are the same session."""
    sources = []
    for path in [paths] if isinstance(paths, str) else paths:
        records = load_jsonl(path)
        if not is_codex_rollout(records) and is_codex_exec_output(records):
            thread = summarize_codex_exec_output(None, records)["conversation_id"]
            rollouts = find_codex_rollouts(thread, resolve_codex_home(codex_home))
            if rollouts:
                sources.extend(rollouts)
                continue
        sources.append(path)
    return tuple(sorted(set(os.path.realpath(source) for source in sources)))


def summarize_records(conversation_id, records, codex_home=None, window=None):
    if is_codex_rollout(records):
        return summarize_codex_rollout(conversation_id, records, window)
    if is_codex_exec_output(records):
        thread = summarize_codex_exec_output(conversation_id, records)["conversation_id"]
        # The session's rollout has the model and timestamps; prefer it when present.
        rollouts = find_codex_rollouts(thread, resolve_codex_home(codex_home))
        if rollouts:
            return summarize_transcript(thread, rollouts, codex_home, window)
        return summarize_codex_exec_output(conversation_id, records, window)
    if is_pi_session(records):
        return summarize_pi_session(conversation_id, records, window)
    return summarize_antigravity_transcript(conversation_id, records, window)


def summarize_transcript(conversation_id, paths, codex_home=None, window=None, claimed=None):
    """One target's files. Claude Code transcripts are read as one: a subagent's agentId finds
    its transcript in every session forked from the one that ran it."""
    if isinstance(paths, str):
        paths = [paths]
    summaries = []
    claude_code = []
    for path in paths:
        records = load_jsonl(path)
        if is_claude_code_transcript(records):
            claude_code.append(records)
        else:
            summaries.append(summarize_records(conversation_id, records, codex_home, window))
    if claude_code:
        summaries.append(summarize_claude_code(conversation_id, claude_code, window, claimed))
    return merge_summaries(conversation_id, summaries)


def build_aggregate(summaries):
    models = []
    turns = 0
    tool_calls = 0
    input_tokens = 0
    cache_read_tokens = 0
    cache_write_tokens = 0
    output_tokens = 0
    total_tokens = 0
    duration_seconds = 0.0

    for summary in summaries:
        for model_name in summary["models"]:
            if model_name not in models:
                models.append(model_name)
        turns += summary["turns"]
        tool_calls += summary["tool_calls"]
        input_tokens += summary["input_tokens"]
        cache_read_tokens += summary["cache_read_tokens"]
        cache_write_tokens += summary["cache_write_tokens"]
        output_tokens += summary["output_tokens"]
        total_tokens += summary["total_tokens"]
        duration_seconds += summary["duration_seconds"]

    return {
        "models": models,
        "turns": turns,
        "tool_calls": tool_calls,
        "input_tokens": input_tokens,
        "cache_read_tokens": cache_read_tokens,
        "cache_write_tokens": cache_write_tokens,
        "output_tokens": output_tokens,
        "total_tokens": total_tokens,
        "duration_seconds": round(duration_seconds, 1),
    }


def collect(args):
    """Summarize args.targets; raises FileNotFoundError unless args.allow_missing, and
    UsageError for a time window that cannot apply."""
    window = parse_window(getattr(args, "since", None), getattr(args, "until", None))
    summaries = []
    missing = []
    seen = set()
    # A forked Claude Code session repeats its parent's records: named together, they count once.
    claimed = new_claimed()
    for target in args.targets:
        try:
            conversation_id, paths = resolve_transcript_path(target, args)
        except FileNotFoundError as error:
            if not args.allow_missing:
                raise
            missing.append({"target": target, "error": str(error)})
            continue
        # The same session named twice (by ID and by path, by an exec output file, or by two
        # jobs) is counted once: compare the files the summary would read.
        key = summarized_sources(paths, getattr(args, "codex_home", None))
        if key in seen:
            continue
        seen.add(key)
        summaries.append(
            summarize_transcript(
                conversation_id, paths, getattr(args, "codex_home", None), window, claimed
            )
        )

    payload = {
        "conversations": summaries,
        "aggregate": build_aggregate(summaries),
    }
    if window is not None:
        payload["window"] = {"since": args.since, "until": args.until}
    if args.allow_missing:
        payload["missing"] = missing
    return payload


def main():
    args = parse_args()
    try:
        payload = collect(args)
    except (FileNotFoundError, UsageError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
    print(json.dumps(payload, indent=2))


if __name__ == "__main__":
    main()
