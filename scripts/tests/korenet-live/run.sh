#!/bin/zsh
# Every Mac ↔ box interaction against a real box over KoreNet only (the owner's rule: Kore never
# depends on SSH). `korenet-live` is Kore.app's HostClient without its UI: the suite's own tailnet
# node (`korenet-live`, signed in once in a browser: sign-in.py), its own folders and defaults
# domain, fresh each run; never the owner's running Kore or clipboard. No SSH at all: SSHGuard
# refuses every ssh/scp/rsync-over-ssh Kore starts, in every phase, and each one is a failure
# naming its flow and phase. The box is set up and put back by admin steps: sh files written to
# $KORE_LIVE_HOME/admin (setup, enroll, swap, restore, finish), each run there by this harness's
# own ssh over the LAN (KORE_LIVE_ADMIN_HOST, KORE_LIVE_ADMIN_ALIAS; never Kore's BoxSSH), its
# output kept as <name>.out beside it. Files go by Kore's own copy (FileCarry) over a kore pipe.
#
#   scripts/tests/korenet-live/run.sh [case or area,…]       (all when none)
#
# Required: KORE_LIVE_BOX (the box's name in Kore), KORE_LIVE_BOX_FOLDER (a folder it serves),
# KORE_LIVE_ADMIN_HOST and KORE_LIVE_ADMIN_ALIAS (the admin route). KORE_LIVE_HOSTBIN: a Linux kore-host .xz
# for the "this Mac's build" phase (default build/release/kore-host-linux-x86_64.xz when there), and
# KORE_LIVE_TAILNETBIN its kore-tailnet (default build/release/kore-tailnet-linux-x86_64.xz).
# The run's folder: $KORE_LIVE_HOME/run-<id> (summary.md, run.log, no-ssh.jsonl). The box is put
# back at the end, pass or fail: its kore-host and kore-host.prev as they were, this Mac's device,
# the run's folder and files gone (a restore timer there does it should the run die). Builds go through the build slot script (KORE_ONE_BUILD).
set -u
for v in KORE_LIVE_BOX KORE_LIVE_BOX_FOLDER KORE_LIVE_ADMIN_HOST KORE_LIVE_ADMIN_ALIAS; do
  [[ -n ${(P)v:-} ]] || { echo "usage: KORE_LIVE_BOX=<box> KORE_LIVE_BOX_FOLDER=<served folder> KORE_LIVE_ADMIN_HOST=<LAN address> KORE_LIVE_ADMIN_ALIAS=<ssh entry> $0 [case,…]"; exit 2; }
done
here=${0:A:h}
root=${here:h:h:h}
cd "$root" || exit 2
KD="$HOME/Library/Application Support/KoreDev"
export KORE_LIVE_HOME="${KORE_LIVE_HOME:-$KD/korenet-live}"
export KORE_LIVE_RUN="${KORE_LIVE_RUN:-$(date +%m%d-%H%M)}"
onebuild="${KORE_ONE_BUILD:-$KD/tools/one-build.sh}"
[[ -n ${1:-} ]] && export KORE_LIVE_ONLY=$1
run="$KORE_LIVE_HOME/run-$KORE_LIVE_RUN"
mkdir -p "$run" && chmod 700 "$KORE_LIVE_HOME"

if [[ -z ${KORE_LIVE_BUILT:-} ]]; then
  # kore-command beside it: copies over a kore pipe need it (BoxPipe.helper), or R0 can't carry the build.
  "$onebuild" /bin/zsh -c 'nice -n 10 swift build --product korenet-live && nice -n 10 swift build --product kore-command' > "$run/build.log" 2>&1 \
    || { echo "build failed: $run/build.log"; grep -m5 error: "$run/build.log"; exit 2; }
fi
bin="$(swift build --show-bin-path)"
[[ -z ${KORE_LIVE_HOSTBIN:-} && -f build/release/kore-host-linux-x86_64.xz ]] && export KORE_LIVE_HOSTBIN="$root/build/release/kore-host-linux-x86_64.xz"
# Kore's own helper, copied: the suite's node, never the owner's Kore's process. KORE_LIVE_HELPER_FROM
# (this Mac's build: build/release/kore-tailnet-macos-arm64 when there) replaces it each run.
helper="$KORE_LIVE_HOME/kore-tailnet"
[[ -z ${KORE_LIVE_HELPER_FROM:-} && -x build/release/kore-tailnet-macos-arm64 ]] && KORE_LIVE_HELPER_FROM="$root/build/release/kore-tailnet-macos-arm64"
# The scans' node dials any port: a helper from before Kore's port only (0.3.10's), kept aside once.
scan="$KORE_LIVE_HOME/kore-tailnet-scan"
if [[ ! -x $scan ]]; then
  for old in "${KORE_LIVE_SCAN_HELPER_FROM:-}" "$helper" /Applications/Kore.app/Contents/Helpers/kore-tailnet; do
    [[ -x $old ]] && ! "$old" -h 2>&1 | grep -q -- -port && { cp "$old" "$scan"; break; }
  done
fi
[[ -x $scan ]] && export KORE_LIVE_SCAN_HELPER="$scan"
if [[ -n ${KORE_LIVE_HELPER_FROM:-} ]]; then cp -f "$KORE_LIVE_HELPER_FROM" "$helper" || exit 2
else [[ -x $helper ]] || cp /Applications/Kore.app/Contents/Helpers/kore-tailnet "$helper" || exit 2; fi
export KORE_LIVE_HELPER="$helper"
echo "helpers: suite $(shasum -a 256 "$helper" | cut -c1-12) ($("$helper" -h 2>&1 | grep -c -- -port) -port), scans ${KORE_LIVE_SCAN_HELPER:+$(shasum -a 256 "$scan" | cut -c1-12)}"
# The box's kore-tailnet beside this Mac's kore-host build (default build/release's).
[[ -z ${KORE_LIVE_TAILNETBIN:-} && -f build/release/kore-tailnet-linux-x86_64.xz ]] && export KORE_LIVE_TAILNETBIN="$root/build/release/kore-tailnet-linux-x86_64.xz"
[[ -f $KORE_LIVE_HOME/own.key ]] || { echo "the suite's node isn't signed in: python3 -I $here/sign-in.py $helper $KORE_LIVE_HOME"; exit 2; }
export KORE_LIVE_MAC_VERSION="${KORE_LIVE_MAC_VERSION:-$(cat VERSION)}"
# Pushes send the binary itself, as Kore.app's own build for a box is.
if [[ -n ${KORE_LIVE_HOSTBIN:-} ]]; then
  xz -dc "$KORE_LIVE_HOSTBIN" > "$run/kore-host-linux-x86_64" && chmod 755 "$run/kore-host-linux-x86_64" && export KORE_LIVE_HOSTRAW="$run/kore-host-linux-x86_64"
fi
unset KORE_NO_SSH TS_AUTHKEY
"$bin/korenet-live" 2>"$run/stderr.log" | tee "$run/run.log"
code=${pipestatus[1]}
defaults delete korenet-live >/dev/null 2>&1
echo "run folder: $run (exit $code)"
exit $code
