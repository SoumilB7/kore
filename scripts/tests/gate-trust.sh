#!/bin/zsh
# What the gate may count as a pass, on synthetic logs and reports, with verify-fast.sh's own
# blocks cut out of it: no gate, build or storyline runs.
#
#   scripts/tests/gate-trust.sh [scripts dir]
set -u
tools="${1:-${0:A:h:h}}"
tmp=$(mktemp -d -t kore-gate-trust)
trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then print -r -- "✔ $1"; else print -r -- "✘ $1"; print -r -- "${out:-}" | sed 's/^/    /'; fails=$((fails+1)); fi }
block() { awk -v a="$1" -v b="$2" '!p && index($0, a) { p = NR } p { print } p && NR > p && ($0 == b || index($0, b)) { exit }' "$tools/verify-fast.sh" }

# ---- gate-tests.py: a missing log, and known-flake reruns
fail_log=$'◇ Test resumeSendsOnlyTheTickedChats() started.\n✘ Test resumeSendsOnlyTheTickedChats() recorded an issue at ResumeAfterCloseTests.swift:202:9: Expectation failed\n✘ Test resumeSendsOnlyTheTickedChats() failed after 0.014 seconds with 1 issue.\n✘ Test run with 10 tests in 2 suites failed after 1.0 seconds with 1 issue.'
other_log=$'✘ Test otherThing() failed after 0.1 seconds with 1 issue.\n✘ Test run with 3 tests in 1 suite failed after 0.2 seconds with 1 issue.'
print -r -- "$fail_log" > $tmp/ui.log; print -r -- "$other_log" > $tmp/core.log
print -r -- $'KoreUITests\tresumeSendsOnlyTheTickedChats\tc09 resume' > $tmp/flakes.tsv
mkdir -p $tmp/reruns
gate() { out=$(python3 -I $tools/gate-tests.py "$@" 2>&1); code=$? }

gate KoreUITests=$tmp/ui.log KoreCoreTests=$tmp/core.log KoreHostTests=$tmp/missing.log
check "a missing log is its own ✘" '[[ $out == *"✘ KoreHostTests: no log"* ]]'
check "and every other target's ✘ still shows" '[[ $out == *"✘ test KoreUITests resumeSendsOnlyTheTickedChats()"* && $out == *"✘ test KoreCoreTests otherThing()"* && $code == 0 ]]'

rerun=$tmp/reruns/KoreUITests.resumeSendsOnlyTheTickedChats.log
print -r -- "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds." > $rerun
gate --flakes $tmp/flakes.tsv --reruns $tmp/reruns KoreUITests=$tmp/ui.log
check "a rerun that ran no test doesn't clear the failure" '[[ $out == *"✘ test KoreUITests resumeSendsOnlyTheTickedChats()"* && $out != *"flaky KoreUITests"* ]]'
print -r -- $'➜ Test resumeSendsOnlyTheTickedChats() skipped.\n✔ Test run with 1 test in 1 suite passed after 0.001 seconds.' > $rerun
gate --flakes $tmp/flakes.tsv --reruns $tmp/reruns KoreUITests=$tmp/ui.log
check "nor one that skipped it" '[[ $out == *"✘ test KoreUITests resumeSendsOnlyTheTickedChats()"* ]]'
print -r -- $'✔ Test otherTest() passed after 0.01 seconds.\n✔ Test run with 1 test in 1 suite passed after 0.01 seconds.' > $rerun
gate --flakes $tmp/flakes.tsv --reruns $tmp/reruns KoreUITests=$tmp/ui.log
check "nor one that ran another test" '[[ $out == *"✘ test KoreUITests resumeSendsOnlyTheTickedChats()"* ]]'
print -r -- $'✔ Test resumeSendsOnlyTheTickedChats() passed after 0.01 seconds.\n✔ Test run with 1 test in 1 suite passed after 0.01 seconds.' > $rerun
gate --flakes $tmp/flakes.tsv --reruns $tmp/reruns KoreUITests=$tmp/ui.log
check "a rerun that passed that test counts it flaky" '[[ $out == *"flaky KoreUITests resumeSendsOnlyTheTickedChats()"* && $out != *"✘ test KoreUITests"* ]]'

# ---- gate-stories.py: a known-flaky storyline's rerun
first=$tmp/stories; mkdir -p $first/s1
print -r -- '{"stories":[{"name":"Pinch","variant":"claude","steps":[{"outcome":"fail"}]},{"name":"Pinch","variant":"codex","steps":[{"outcome":"pass"}]}]}' > $first/s1/report.json
again() { print -r -- "$1" > $tmp/rerun.json; python3 -I $tools/gate-stories.py rerun-passed $tmp/rerun.json $first Pinch }
again '{"stories":[]}'; check "an empty rerun report isn't a pass" '(( $? != 0 ))'
again '{"stories":[{"name":"Pinch","variant":"claude","steps":[{"outcome":"pass"}]}]}'; check "nor one missing a variant" '(( $? != 0 ))'
again '{"stories":[{"name":"Pinch","variant":"claude","steps":[{"outcome":"skip"}]},{"name":"Pinch","variant":"codex","steps":[{"outcome":"pass"}]}]}'; check "nor one with a skipped variant" '(( $? != 0 ))'
again '{"stories":[{"name":"Other","variant":"claude","steps":[{"outcome":"pass"}]},{"name":"Other","variant":"codex","steps":[{"outcome":"pass"}]}]}'; check "nor another storyline" '(( $? != 0 ))'
again '{"stories":[{"name":"Pinch","variant":"claude","steps":[{"outcome":"pass"}]},{"name":"Pinch","variant":"codex","steps":[{"outcome":"pass"},{"outcome":"skip"}]}]}'; check "every variant passing is" '(( $? == 0 ))'

# ---- the storyline total: nothing selected, or selected and never reported
block "python3 -I - \$out/storylines \$times \$out/stories-run.txt" "PY" | sed '1d;$d' > $tmp/aggregate.py
mkdir -p $tmp/agg/storylines/s1; : > $tmp/agg/times.tsv
print -r -- '{"stories":[{"name":"A","variant":"claude","steps":[{"outcome":"pass"}]}]}' > $tmp/agg/storylines/s1/report.json
: > $tmp/agg/run.txt
out=$(python3 -I $tmp/aggregate.py $tmp/agg/storylines $tmp/agg/times.tsv $tmp/agg/run.txt 2>&1)
check "no storyline selected is a ✘" '[[ $out == *"✘ storylines-NONE"* ]]'
print -l A B C > $tmp/agg/run.txt
out=$(python3 -I $tmp/aggregate.py $tmp/agg/storylines $tmp/agg/times.tsv $tmp/agg/run.txt 2>&1)
check "selected storylines that never reported are a ✘" '[[ $out == *"✘ storylines-MISSING: 2 of 3 never reported: B, C"* ]]'
print -l A > $tmp/agg/run.txt
out=$(python3 -I $tmp/aggregate.py $tmp/agg/storylines $tmp/agg/times.tsv $tmp/agg/run.txt 2>&1)
check "all of them reporting is no ✘" '[[ $out != *"✘"* ]]'

# ---- the source extract: a short one is never kept
repo=$tmp/repo; mkdir -p $repo; git -C $repo init -q
for i in {1..40}; do head -c 2000 /dev/urandom | base64 > $repo/f$i.txt; done
git -C $repo add . && git -C $repo -c user.name=t -c user.email=t@t commit -qm t
cut_short=$(block 'git -C $clone archive $sha | tar x -C $out/ref' '  exit 1')$'\nfi'
extract() { # 1: how many bytes of the archive get through ("" = all)
  out=$(clone=$repo sha=$(git -C $repo rev-parse HEAD) zsh -c '
    out='$tmp/x'; rm -rf $out; mkdir -p $out/ref
    git() { if [[ $3 == archive && -n "'$1'" ]]; then command git "$@" | head -c '${1:-0}'; else command git "$@"; fi }
    '"$cut_short"'
    print WENT-ON' 2>&1); code=$?
}
extract 30000
check "a truncated extract stops the gate" '[[ $code == 1 && $out == *"✘ sync-INCOMPLETE"* && $out != *WENT-ON* ]]'
extract ""
check "a whole one goes on" '[[ $code == 0 && $out == *WENT-ON* ]]'

# ---- Android: selected and not runnable is a ✘, once
android_block=$(block '# ---- the Android check' 'elif (( android )); then' | sed '$d')$'\nfi'
android_out() { out=$(android=$1 android_tools=$2 zsh -c "out=$tmp; rm -f $tmp/r-android.txt; ${android_block}; cat $tmp/r-android.txt 2>/dev/null"); }
android_out 1 0; check "a selected Android check without its tools is a ✘" '[[ $out == *"✘ android-NOT-RUN"* ]]'
android_out 0 0; check "an unselected one says nothing" '[[ -z $out ]]'

(( fails == 0 )) && print "gate-trust: all passed" || { print "gate-trust: $fails failed"; exit 1; }
