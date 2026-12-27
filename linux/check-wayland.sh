#!/usr/bin/env bash
set -euo pipefail
umask 077
ulimit -c 0

: "${XDG_RUNTIME_DIR:?}" "${CARGO_TARGET_DIR:?}" "${DBUS_SESSION_BUS_ADDRESS:?}"
[[ "$GITHUB_ACTIONS" == true && "$RUNNER_ENVIRONMENT" == github-hosted && "$RUNNER_OS" == Linux ]]
[[ "$XDG_RUNTIME_DIR" == "$RUNNER_TEMP"/rc-linux.????????/"$1"/runtime ]]
[[ "${GDK_BACKEND:-}" == wayland && -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" && -z "${WAYLAND_SOCKET:-}" ]]

status=0
WAYLAND_DISPLAY=missing ./scripts/deadline 10 -- "$CARGO_TARGET_DIR/debug/real-coffee-linux" --test-session >/dev/null 2>&1 || status=$?
if [[ "$status" != 69 ]]; then
    echo "Missing Wayland display did not fail as expected"
    exit 1
fi
echo "Missing Wayland display rejected"

case "$1" in
    weston)
        weston --backend=headless --renderer=pixman --shell=kiosk-shell.so --no-config \
            --socket=wayland-1 --idle-time=0 >"$XDG_RUNTIME_DIR/weston.log" 2>&1 &
        ;;
    sway)
        export RC_REQUIRE_KEYBOARD=1
        echo "xwayland disable" >"$XDG_CONFIG_HOME/sway.conf"
        WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=1 WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
            sway -c "$XDG_CONFIG_HOME/sway.conf" >"$XDG_RUNTIME_DIR/sway.log" 2>&1 &
        ;;
    *) exit 2 ;;
esac
compositor=$!
keyboard=""

stop_child() {
    local stopped=0
    kill "$1" || return 1
    wait "$1" || stopped=$?
    [[ "$stopped" == 0 || "$stopped" == 143 ]]
}

finish() {
    local result=$?
    local cleanup=0
    trap - EXIT
    if [[ -n "$keyboard" ]]; then
        stop_child "$keyboard" || cleanup=1
    fi
    stop_child "$compositor" || cleanup=1
    if [[ "$cleanup" == 0 ]]; then
        echo "Headless session stopped"
    fi
    if [[ "$result" != 0 ]]; then
        exit "$result"
    fi
    exit "$cleanup"
}
trap finish EXIT

for _ in {1..100}; do
    kill -0 "$compositor"
    for socket in "$XDG_RUNTIME_DIR"/wayland-*; do
        if [[ -S "$socket" && ! -L "$socket" ]]; then
            export WAYLAND_DISPLAY="${socket##*/}"
            break 2
        fi
    done
    sleep 0.1
done
[[ -n "${WAYLAND_DISPLAY:-}" && -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]]

if [[ "$1" == sway ]]; then
    wtype -s 200000 </dev/null >/dev/null 2>&1 &
    keyboard=$!
    kill -0 "$keyboard"
fi

tests=(
    samples_require_an_explicit_test_session
    core_search_filters_by_login_and_website
    clearing_a_session_rejects_outstanding_results
    wayland_search_selection_lock_close_and_fresh_launch
)
log="$XDG_RUNTIME_DIR/tests.log"
errors="$XDG_RUNTIME_DIR/tests.err"
status=0
./scripts/deadline 180 -- cargo test --manifest-path linux/Cargo.toml --locked -- --test-threads=1 >"$log" 2>"$errors" || status=$?
if [[ "$status" != 0 ]]; then
    for test in "${tests[@]}"; do
        if grep -Fq "test tests::$test ..." "$log" && ! grep -Fxq "test tests::$test ... ok" "$log"; then
            echo "No pass recorded for tests::$test"
        fi
    done
    grep -hEo 'src/(tests|main)\.rs:[0-9]+:[0-9]+|signal: [0-9]+|^Error: "(Wayland startup failed|Registration failed|Window did not reach the expected state|No fixture session|Missing login|Filter returned no row|Missing display|Diagnostic failed|Missing empty state|Missing empty label|No replacement selection|Search focus unavailable|Row focus unavailable|Keyboard seat unavailable)"$' "$log" "$errors" | sort -u || true
    if grep -Eq '^error: (could not compile|linking )' "$errors"; then
        echo "Test build failed"
    fi
    echo "Wayland test run failed with exit $status"
    exit "$status"
fi
if [[ "$1" == sway ]]; then
    kill -0 "$keyboard"
    grep -Fx "Active keyboard focus verified" "$errors"
else
    grep -Ex 'Active keyboard focus verified|Logical focus verified without a keyboard' "$errors"
fi
for test in "${tests[@]}"; do
    grep -Fx "test tests::$test ... ok" "$log"
done
grep -E '^test result: ok\. [1-9][0-9]* passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in [0-9.]+s$' "$log"
