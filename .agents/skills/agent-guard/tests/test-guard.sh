#!/bin/bash
# Cases for agent-guard: what each rule refuses and lets through, the modes, the log, and the three
# agents' hook formats. Builds its fixtures (git repo, worktree, config files, a fake HOME) in a
# temporary folder. Usage: tests/test-guard.sh   (needs git and jq). Bash 3.2 compatible.
set -u

SKILL="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
GUARD="$SKILL/bin/agent-guard"
T=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" XDG_CONFIG_HOME="$T/config" XDG_STATE_HOME="$T/state"
unset AGENT_GUARD_CONFIG_DIR AGENT_GUARD_STATE_DIR SIMQ_COMMAND
CONF="$XDG_CONFIG_HOME/agent-guard"
LOG="$XDG_STATE_HOME/agent-guard/log.jsonl"
mkdir -p "$HOME/.config/app" "$HOME/Library/Application Support/App" "$CONF" "$HOME/plain"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.com
git config --global init.defaultBranch main

# A checkout with a linked worktree; settings.json is tracked, .env is not.
REPO="$HOME/proj"
WT="$HOME/proj-wt"
mkdir -p "$REPO/ios" "$REPO/.github/workflows"
git -C "$REPO" init -q
echo '{}' > "$REPO/settings.json"
echo 'a: 1' > "$REPO/ci.yml"
echo 'print(1)' > "$REPO/main.swift"
git -C "$REPO" add -A && git -C "$REPO" commit -qm init
echo 'X=1' > "$REPO/.env"
git -C "$REPO" worktree add -q "$WT" -b wt
mkdir -p "$WT/ios"
echo 'x' > "$HOME/.zshrc"
echo 'a = 1' > "$HOME/.config/app/config.toml"

# Simulators with made-up UDIDs.
U1=11111111-2222-3333-4444-555555555555
U2=66666666-7777-8888-9999-000000000000
printf '# simulators agents may use\n%s iPhone Test\n%s iPhone Test Max  # the big one\n' "$U1" "$U2" > "$CONF/simulators"

pass=0
failed=0
ok() { pass=$((pass + 1)); }
bad() { failed=$((failed + 1)); printf 'FAIL %s\n' "$*"; }

payload() {  # payload <agent> <cwd> <command>
  case $1 in
    agy) jq -n --arg c "$3" --arg d "$2" '{hookEventName: "PreToolUse", cwd: $d, workspacePaths: [$d],
           toolCall: {id: "t1", name: "run_command", args: {CommandLine: $c, WaitMsBeforeAsync: 5000}}}' ;;
    *) jq -n --arg c "$3" --arg d "$2" '{hook_event_name: "PreToolUse", cwd: $d, tool_name: "Bash",
           tool_input: {command: $c}}' ;;
  esac
}

OUT=""
run() {  # run <agent> <cwd> <command>; sets OUT and prints allow/block
  local rc
  OUT=$(payload "$1" "$2" "$3" | "$GUARD" hook --agent "$1" 2>&1)
  rc=$?
  if [ "$1" = agy ]; then
    if [ $rc -ne 0 ]; then echo "exit $rc"
    elif [ -z "$OUT" ]; then echo allow
    elif [ "$(printf '%s' "$OUT" | jq -r .decision 2>/dev/null)" = deny ]; then echo block
    else echo "bad output"
    fi
  else
    case $rc in 0) [ -z "$OUT" ] && echo allow || echo "allow with output" ;; 2) echo block ;; *) echo "exit $rc" ;; esac
  fi
}

check() {  # check <want> <cwd> <command> [agent]
  local got
  got=$(run "${4:-claude}" "$2" "$3")
  [ "$got" = "$1" ] && ok || bad "want $1, got $got (${4:-claude} in $2): $3"
}

says() {  # says <text> <cwd> <command> [agent]: the refusal contains text
  run "${4:-claude}" "$2" "$3" >/dev/null
  case $OUT in
    *"$1"*) ok ;;
    *) bad "refusal of [$3] does not say [$1]:"; printf '%s\n' "$OUT" ;;
  esac
}

lacks() {  # lacks <text> <cwd> <command>
  run claude "$2" "$3" >/dev/null
  case $OUT in
    *"$1"*) bad "refusal of [$3] should not say [$1]" ;;
    *) ok ;;
  esac
}

echo "mode=enforce" > "$CONF/config"

# derived-data: xcodebuild in a linked worktree needs -derivedDataPath.
check block "$WT" "xcodebuild build -scheme A"
check block "$WT" "xcodebuild -scheme A -destination 'generic/platform=iOS' build | xcbeautify"
check block "$WT/ios" "xcrun xcodebuild -scheme A build"
check block "$HOME" "cd $WT && xcodebuild build -scheme A"
check block "$HOME" "cd proj-wt/ios; xcodebuild build -scheme A"
check block "$HOME" "xcodebuild -project $WT/ios/App.xcodeproj -scheme A build"
check block "$WT" "bash -c 'cd ios && xcodebuild archive -scheme A -archivePath /tmp/A.xcarchive'"
check block "$WT" "xcodebuild -resolvePackageDependencies"
check allow "$WT" "xcodebuild -derivedDataPath build/DerivedData build -scheme A"
check allow "$WT" "xcodebuild build -scheme A -derivedDataPath \"\$PWD/build/DerivedData\""
check allow "$WT" "xcodebuild -version"
check allow "$WT" "xcodebuild -list -project ios/App.xcodeproj"
check allow "$WT" "xcodebuild -showdestinations -scheme A"
check allow "$WT" "xcodebuild -showBuildSettings -scheme A"
check allow "$REPO" "xcodebuild build -scheme A"
check allow "$REPO/ios" "xcodebuild build -scheme A"
check allow "$HOME/plain" "xcodebuild build -scheme A"
check allow "$WT" "cd $REPO && xcodebuild build -scheme A"
check block "$WT" "(cd $REPO && echo preparing); xcodebuild build -scheme A"
check allow "$REPO" "(cd $WT && echo preparing); xcodebuild build -scheme A"
check block "$REPO" "(cd $WT && xcodebuild build -scheme A)"
check allow "$WT" "(cd $REPO && xcodebuild build -scheme A); echo done"
check allow "$WT" "git commit -m 'run xcodebuild build in the worktree'"
check allow "$WT" "grep -rn xcodebuild docs/"
says "xcodebuild -derivedDataPath build/DerivedData build -scheme A" "$WT" "xcodebuild build -scheme A"
says "cd ios && xcodebuild -derivedDataPath build/DerivedData archive" "$WT" "bash -c 'cd ios && xcodebuild archive -scheme A'"
says "echo /build/ >> $REPO/.git/info/exclude" "$WT" "xcodebuild build -scheme A"
says "echo /ios/build/ >> $REPO/.git/info/exclude" "$WT/ios" "xcodebuild build -scheme A"
echo /build/ >> "$REPO/.git/info/exclude"
lacks "info/exclude" "$WT" "xcodebuild build -scheme A"

# simctl-create: agents use the simulators on the list.
check block "$HOME" "xcrun simctl create test com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
check block "$HOME" "xcrun simctl --set /tmp/sims create test X Y"
check block "$HOME" "simctl clone $U1 copy"
check block "$HOME" "UDID=\$(xcrun simctl create t X Y) && echo \$UDID"
check allow "$HOME" "xcrun simctl list devices available"
check allow "$HOME" "xcrun simctl shutdown $U1"
check allow "$HOME" "xcrun simctl io $U1 screenshot shot.png"
check allow "$HOME" "echo 'xcrun simctl create t X Y'"
says "iPhone Test Max  $U2" "$HOME" "xcrun simctl create t X Y"
says "-destination 'id=$U1'" "$HOME" "xcrun simctl create t X Y"
says "(The list is $CONF/simulators.)" "$HOME" "xcrun simctl create t X Y"
mv "$CONF/simulators" "$CONF/simulators.off"
says "There is no simulator list at $CONF/simulators" "$HOME" "xcrun simctl create t X Y"
mv "$CONF/simulators.off" "$CONF/simulators"

# config-backup: no backup copies of config files.
check block "$HOME" "cp ~/.zshrc ~/.zshrc.bak"
check block "$HOME" "cp -p ~/.zshrc{,.bak}"
check block "$HOME/plain" "cp \$HOME/.zshrc \$HOME/.zshrc.orig"
check block "$HOME" "mv ~/.config/app/config.toml ~/.config/app/config.toml.backup"
check block "$REPO" "cp settings.json settings.json.bak-20261127"
check block "$REPO" "cp settings.json settings.bak.json"
check block "$REPO" "cp .env .env.backup"
check block "$REPO" "cp settings.json before-cleanup-settings.json"
check block "$HOME" "cp ~/.config/app/config.toml ~/.config/app/config.toml.pre-hooks"
check block "$HOME" "rsync -a ~/.config/app/ ~/.config/app.bak/"
check block "$HOME" "ditto \"$HOME/Library/Application Support/App\" \"$HOME/Library/Application Support/App.orig\""
check block "$HOME" "cp -r ~/.config/app ~/backup"
check block "$HOME" "cp ~/.zshrc ~/.zshrc.bak && vim ~/.zshrc"
check allow "$HOME" "mv ~/.zshrc.bak ~/.zshrc"
check allow "$HOME" "cp ~/.zshrc ~/.zshrc.new"
check allow "$REPO" "cp main.swift main.swift.bak"
check allow "$REPO" "cp ci.yml .github/workflows/pre-release.yml"
check allow "$REPO" "cp .git/hooks/pre-commit.sample .git/hooks/pre-commit"
check allow "$REPO" "cp settings.json ../plain/"
check allow "$HOME" "cp /tmp/a.json /tmp/a.json.bak"
check allow "$HOME" "rsync -a ~/.config/app/ host:backup/app.bak/"
check allow "$HOME" "echo cp ~/.zshrc ~/.zshrc.bak"
check allow "$REPO" "git commit -m 'cp settings.json settings.json.bak'"
says "git -C $REPO restore -- settings.json" "$REPO" "cp settings.json settings.json.bak"
says "Overwrite it in place" "$REPO" "mv settings.json settings.json.bak"
if command -v trash >/dev/null 2>&1; then
  says "cp -Rp $HOME/.zshrc \"\$d/\" && trash \"\$d/\".zshrc" "$HOME" "cp ~/.zshrc ~/.zshrc.bak"
  says "trash $HOME/.config/app/config.toml" "$HOME" "mv ~/.config/app/config.toml ~/.config/app/config.toml.bak"
fi

# simq: the simq skill's own check, when simq is installed next to this skill.
if [ -f "$SKILL/../simq/bin/simq" ]; then
  check block "$HOME" "xcodebuild test -scheme A -destination id=$U1"
  check block "$HOME" "xcrun simctl boot $U1"
  check allow "$HOME" "simq run --device $U1 -- xcodebuild test -scheme A -destination id=$U1"
  check allow "$HOME" "simq run --device $U1 --time-limit 45m -- xcodebuild test -scheme A -destination id=$U1"
  check allow "$HOME" "simq run --time-limit=2h --device $U1 -- xcodebuild test -scheme A -destination id=$U1"
  says "simq: refused \`xcodebuild test\` outside \`simq run\`" "$HOME" "xcodebuild test -scheme A"
  says "\"$(cd "$SKILL/.." && pwd)/simq/bin/simq\" run --device" "$HOME" "xcodebuild test -scheme A"
  says "put -derivedDataPath on the xcodebuild after \`simq run" "$WT" "xcodebuild test -scheme A"
  check block "$WT" "simq run --device $U1 -- xcodebuild test -scheme A -destination id=$U1"
  check block "$WT" "simq run --device $U1 -- bash -c 'xcodebuild build-for-testing -scheme A && xcodebuild test-without-building -scheme A'"
  check allow "$WT" "simq run --device $U1 -- xcodebuild -derivedDataPath build/DerivedData test -scheme A -destination id=$U1"
  # The time-limit flag, in either spelling, does not hide the command simq runs.
  check block "$WT" "simq run --device $U1 --time-limit 45m -- xcodebuild test -scheme A -destination id=$U1"
  check block "$WT" "simq run --time-limit=45m --device $U1 -- xcodebuild test -scheme A -destination id=$U1"
  check allow "$WT" "simq run --time-limit=45m --device $U1 -- xcodebuild -derivedDataPath build/DerivedData test -scheme A -destination id=$U1"
  says "simq run --device $U1 -- xcodebuild -derivedDataPath build/DerivedData test" "$WT" "simq run --device $U1 -- xcodebuild test -scheme A"
else
  echo "skip: simq is not installed next to agent-guard"
fi

# The three agents' formats.
check block "$WT" "xcodebuild build -scheme A" codex
check block "$WT" "xcodebuild build -scheme A" pi
check allow "$WT" "ls -la" pi
check block "$HOME" "xcrun simctl create t X Y" agy
check allow "$HOME" "ls -la" agy
says "agent-guard: refused \`simctl create\`" "$HOME" "xcrun simctl create t X Y" agy
got=$(jq -n --arg d "$HOME" '{cwd: $d, tool_name: "Bash", tool_input: {command: ["xcrun", "simctl", "create", "t", "X", "Y"]}}' \
  | "$GUARD" hook --agent codex 2>/dev/null; echo "rc=$?")
[ "$got" = "rc=2" ] && ok || bad "codex command given as a list is not checked: $got"
got=$(jq -n --arg d "$HOME" '{cwd: $d, tool_name: "apply_patch", tool_input: {command: "xcrun simctl create t X Y"}}' \
  | "$GUARD" hook --agent codex 2>&1; echo "rc=$?")
[ "$got" = "rc=0" ] && ok || bad "codex apply_patch is checked as a shell command: $got"
got=$(jq -n --arg d "$HOME" '{cwd: $d, toolCall: {name: "write_to_file", args: {CommandLine: "xcrun simctl create t X Y"}}}' \
  | "$GUARD" hook --agent agy 2>&1; echo "rc=$?")
[ "$got" = "rc=0" ] && ok || bad "agy non-command tool is checked: $got"
got=$(jq -n --arg d "$HOME" --arg w "$WT" '{cwd: $d, toolCall: {name: "run_command", args: {CommandLine: "xcodebuild build -scheme A", Cwd: $w}}}' \
  | "$GUARD" hook --agent agy 2>&1)
case $got in *'"decision": "deny"'*) ok ;; *) bad "agy args.Cwd is not used: $got" ;; esac
got=$(printf 'not json' | "$GUARD" hook --agent claude 2>&1; echo "rc=$?")
[ "$got" = "rc=0" ] && ok || bad "a broken payload is not let through: $got"

# Modes and the log.
rm -f "$LOG"
echo "mode=observe" > "$CONF/config"
check allow "$HOME" "xcrun simctl create t X Y"
check allow "$WT" "xcodebuild build -scheme A" agy
[ "$(wc -l < "$LOG" | tr -d ' ')" = 2 ] && ok || bad "observe mode does not log each finding: $(cat "$LOG")"
[ "$(jq -r '.decision + " " + .rule + " " + .agent' "$LOG" | head -1)" = "observed simctl-create claude" ] && ok \
  || bad "log entry: $(head -1 "$LOG")"
printf 'mode=observe\nmode.config-backup=enforce\nmode.simctl-create=off\n' > "$CONF/config"
check block "$HOME" "cp ~/.zshrc ~/.zshrc.bak"
rm -f "$LOG"
check allow "$HOME" "xcrun simctl create t X Y"
[ ! -s "$LOG" ] && ok || bad "a rule that is off still logs"
check allow "$WT" "xcodebuild build -scheme A"
rm -f "$CONF/config"
check allow "$HOME" "cp ~/.zshrc ~/.zshrc.bak"
check allow "$HOME" "SECRET_TOKEN=abc123 cp ~/.zshrc ~/.zshrc.bak"
grep -q abc123 "$LOG" && bad "the log keeps a secret assignment" || ok
check allow "$HOME" "PASSWORD='fixture quoted value' xcrun simctl create t X Y"
jq -se 'last | .rule == "simctl-create" and (keys == ["agent", "decision", "mode", "rule", "time"])' \
  "$LOG" >/dev/null && ok || bad "log entry retains command details"
printf '%s\n' '{"summary":"private fixture","rule":"config-backup"}' '{"error":"private fixture"}' >> "$LOG"
"$GUARD" log | grep -q 'private fixture' && bad "log displays old command details" || ok
"$GUARD" mode enforce --rule simctl-create >/dev/null
"$GUARD" mode observe >/dev/null
[ "$("$GUARD" mode | awk '$1 == "simctl-create" {print $2}')" = enforce ] && ok || bad "mode --rule is not kept"
grep -qx "mode=observe" "$CONF/config" && ok || bad "mode does not write the default: $(cat "$CONF/config")"
"$GUARD" log | grep -q "observed config-backup" && ok || bad "log does not list findings"

# install: the preview masks secrets, the files written keep them.
mkdir -p "$HOME/.claude"
printf '{"env":{"ANTHROPIC_AUTH_TOKEN":"placeholder-not-a-token","DEBUG":"1"},"apiKeyHelper":"op read x","model":"opus"}' \
  > "$HOME/.claude/settings.json"
out=$(CLAUDE_CONFIG_DIR="$HOME/.claude" "$GUARD" install --agent claude 2>&1)
case $out in *placeholder-not-a-token*|*"op read x"*) bad "install preview prints a secret: $out" ;; *) ok ;; esac
case $out in *"agent-guard"*"hook --agent claude"*) ok ;; *) bad "install preview lacks the hook: $out" ;; esac
grep -q placeholder-not-a-token "$HOME/.claude/settings.json" && ! grep -q agent-guard "$HOME/.claude/settings.json" && ok \
  || bad "install without --apply changed settings.json"
CLAUDE_CONFIG_DIR="$HOME/.claude" "$GUARD" install --agent claude --apply >/dev/null 2>&1
[ "$(jq -r '.env.ANTHROPIC_AUTH_TOKEN' "$HOME/.claude/settings.json")" = placeholder-not-a-token ] && ok \
  || bad "install --apply lost a secret"
jq -e '.hooks.PreToolUse[0].hooks[0].command | contains("agent-guard")' "$HOME/.claude/settings.json" >/dev/null && ok \
  || bad "install --apply did not add the hook"

printf 'agent-guard: %d passed, %d failed\n' "$pass" "$failed"
[ "$failed" -eq 0 ]
