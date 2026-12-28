#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REPOSITORY:-}" == nervouna/real-coffee ]]
[[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${RUNNER_OS:-}" == Linux ]]
[[ -c /dev/kvm ]]
umask 077
work="$(mktemp -d "${RUNNER_TEMP:?}/rc-emulator.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
export HOME="$work"
export ANDROID_USER_HOME="$work/.android"
export ANDROID_AVD_HOME="$ANDROID_USER_HOME/avd"
mkdir -p "$ANDROID_AVD_HOME"
name="coffee-${work##*.}"
printf 'no\n' | ./scripts/deadline 120 -- "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager" \
    create avd --name "$name" --package "${ANDROID_IMAGE:?}" --device pixel_6

kvm_group="$(stat -c %g /dev/kvm)"
if [[ "$kvm_group" == 0 ]]; then
    kvm_group="$(id -g)"
fi

sudo -n /usr/bin/timeout --kill-after=15s 900s \
    /usr/bin/unshare --net --pid --fork --mount-proc --kill-child -- \
    /usr/bin/bash -euc '
        /usr/sbin/ip link set lo up
        exec /usr/bin/setpriv --no-new-privs --pdeathsig keep "$@"
    ' android --reuid "$UID" --regid "$(id -g)" --groups "$kvm_group" -- \
    /usr/bin/env -i HOME="$HOME" ANDROID_HOME="$ANDROID_HOME" ANDROID_USER_HOME="$ANDROID_USER_HOME" \
    ANDROID_AVD_HOME="$ANDROID_AVD_HOME" PATH="$ANDROID_HOME/platform-tools:/usr/bin:/bin" \
    LANG=C.UTF-8 /usr/bin/python3 android/emulator.py "$name"
