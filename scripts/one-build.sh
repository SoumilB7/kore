#!/bin/zsh
# A copy of KoreDev/tools/one-build.sh (the one every build runs, untracked): kept here so its
# changes land with the gate that relies on them.
# Build slots: KORE_BUILD_SLOTS (default 2 until the first mybox window works; owner OK 2026-11-10), then back to 1.
# A dev job: it runs as its own to macOS, so its energy is never charged to the Kore whose chat
# started it (scripts/devrun, docs/dev-builds.md).
[[ -n ${KORE_DEVRUN_JOB-} || ! -x ${0:A:h}/devrun ]] || exec ${0:A:h}/devrun --name one-build -- /bin/zsh "$0" "$@"
slots=${KORE_BUILD_SLOTS:-2}  # owner 2026-11-26: builds in parallel; disk for two at a time now
# First come, first served: only the oldest waiting build tries for a slot.
setopt nullglob; zmodload zsh/datetime
bq=${KORE_BUILD_QUEUE:-/tmp/kore-build-queue}; mkdir -p $bq; me=$bq/$(printf '%.6f' $EPOCHREALTIME)-$$; : > $me
trap 'rm -f $me' EXIT
while :; do
  first=""; for t in ${(o)$(print -l $bq/*)}; do kill -0 ${t##*-} 2>/dev/null && { first=$t; break }; rm -f $t; done
  [[ $first == $me ]] && break; sleep 5
done
# Free disk first: a build takes ~3 GB and swap grows under load (1 GB left on 2026-11-26).
until (( $(df -m /System/Volumes/Data | awk 'END{print $4}') >= ${KORE_BUILD_MIN_MB:-5000} )); do sleep 20; done
locks=${KORE_BUILD_LOCKS:-/tmp/kore-one-build.lock}  # tests use their own
slot_lock() { (( $1 > 1 )) && print $locks$1 || print $locks }
# Builds holding a slot now (a dead holder's lock doesn't count).
held() {
  local n=0 l i
  for i in $(seq 1 $slots); do
    l=$(slot_lock $i)
    [[ -f $l/pid ]] && kill -0 $(cat $l/pid) 2>/dev/null && n=$((n + 1))
  done
  print $n
}
swap_mb() { sysctl -n vm.swapusage | awk '{for (i = 1; i < NF; i++) if ($i == "used") { v = $(i + 2); sub(/M/, "", v); print int(v) }}' }
# A second build starts only when memory is fine: two builds at -j10 on 16 GB filled swap, then the
# disk, and froze the Mac (2026-12-03). memorystatus_level is the kernel's free-memory percentage.
memory_ok() {
  (( $(sysctl -n kern.memorystatus_level) > ${KORE_BUILD_MIN_MEM:-40} )) || return 1
  local before=$(swap_mb); sleep ${KORE_BUILD_SWAP_WAIT:-10}
  (( $(swap_mb) - before < 100 ))
}
while :; do
  if (( $(held) > 0 )) && ! memory_ok; then sleep 15; continue; fi
  for i in $(seq 1 $slots); do
    lock=$(slot_lock $i)
    if mkdir $lock 2>/dev/null; then break 2; fi
    [[ -f $lock/pid ]] && ! kill -0 $(cat $lock/pid) 2>/dev/null && rm -rf $lock
  done
  sleep 15
done
print $$ > $lock/pid
rm -f $me
# With another build running, this one gets its share of the cores (-j ncpu/slots: 5 of 10 here):
# `swift build` and `swift test` run through a shim that adds -j unless the command has one.
shim=""
if (( slots > 1 && $(held) > 1 )); then
  jobs=$(( $(sysctl -n hw.ncpu) / slots )); (( jobs < 1 )) && jobs=1
  real=$(command -v swift)
  shim=$(mktemp -d /tmp/kore-one-build-shim.XXXXXX)
  print -r -- "#!/bin/zsh
case \$1 in build|test) [[ \" \$* \" == *' -j'* || \" \$* \" == *' --jobs'* ]] || exec ${(q)real} \$1 -j $jobs \"\${@:2}\" ;; esac
exec ${(q)real} \"\$@\"" > $shim/swift
  chmod +x $shim/swift
  export PATH=$shim:$PATH KORE_BUILD_JOBS=$jobs
fi
# The Mac stays awake while the slot is held (an idle sleep froze a check mid-run); the display may
# sleep. The hold ("Kore Dev: one-build" in pmset -g assertions) is this holder's: it ends by itself
# when the holder ends.
if [[ -x ${0:A:h}/devrun ]]; then ${0:A:h}/devrun --hold one-build $$ &!; else caffeinate -i -w $$ &!; fi
trap "rm -rf $lock; rm -f $me; [[ -n \$shim ]] && rm -rf \$shim" EXIT INT TERM
"$@"
