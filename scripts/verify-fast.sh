#!/bin/zsh
# scripts/verify-fast.sh <clone> <ref> <base-ref> [out-dir] [--radius] [--shards N]
#
# Run from main's checkout (the gate is the base's, never the ref's under check). z-docs/tools/
# verify-landing.sh's checklist, the same checks on the same files, run side by side:
#   - the Android check, the Swift tests and the release build start together;
#   - the Swift tests build once, then every test target runs at the same time;
#   - after the release build, the 60 s launch check and the storylines run together, the
#     storylines in N shards (default 5, KORE_GATE_SHARDS), each kore-storylines under a name of
#     its own (a link beside it): its own defaults domain and pasteboard, and its own --out (its
#     own Kore folders, KoreFolders); the replays run in shard 1, under the replay lock.
# The heavy phases hold every one-build slot (KoreDev/tools/one-build.sh), so nothing else builds or runs
# beside them; storyline waits run 3× as long before failing (KORE_STORY_WAIT_SCALE: a wait still
# ends at its event). The report has verify-landing.sh's sections in its order (✘ lines count the
# same), and "== times" with each phase's wall time.
#
# --radius: only what the change can reach (gate-radius.py, gate-radius.map): the Swift test
# targets that depend on a changed target, the storylines of the changed UI areas plus a smoke set,
# the Android check only when android/ changed. Shared code (LinkProtocol, src, KoreCore,
# Package.swift, scripts/, Tests/Fixtures) runs the full check. The identity, traces, lint,
# release build, launch check and replays always run. The full check (no --radius) stays the one
# for installs and releases.
# A dev job: it runs as its own to macOS, so its energy is never charged to the Kore whose chat
# started it (scripts/devrun, docs/dev-builds.md).
[[ -n ${KORE_DEVRUN_JOB-} || ! -x ${0:A:h}/devrun ]] || exec ${0:A:h}/devrun --name verify-fast -- /bin/zsh "$0" "$@"
set -u
zmodload zsh/datetime zsh/mathfunc
pos=(); radius=0; plan=0; shards=${KORE_GATE_SHARDS:-}; jobs=${KORE_GATE_JOBS:-}
while (( $# )); do
  case $1 in
    --radius) radius=1 ;;
    --plan) plan=1 ;;
    --shards) shards=$2; shift ;;
    --jobs) jobs=$2; shift ;;
    *) pos+=("$1") ;;
  esac
  shift
done
clone=${pos[1]:?clone}; ref=${pos[2]:?ref}; base=${pos[3]:?base}
sha=$(git -C $clone rev-parse $ref) || exit 1
short=${sha[1,7]}
out=${pos[4]:-${TMPDIR:-/tmp}/verify-$short}
rm -rf $out; mkdir -p $out
tools=${0:A:h}
here="$HOME/Library/Application Support/KoreDev"
cache="$here/verify-cache"
times=$here/tools/storyline-times.tsv
start=$EPOCHREALTIME
typeset -A began ended
phase() { began[$1]=$EPOCHREALTIME }
done_() { ended[$1]=$EPOCHREALTIME }

# The Mac stays awake while the check runs (an idle sleep froze one mid-run); the display may
# sleep. The hold ("Kore Dev: verify-fast") is this script's: it ends by itself when the check ends.
$tools/devrun --hold verify-fast $$ &!

# One check at a time uses the kept build folder (its wait is its own phase: the time another
# gate or an install held it).
phase wait-cache
until mkdir $cache.lock 2>/dev/null; do
  holder=$(cat $cache.lock/pid 2>/dev/null)
  if [[ -z $holder ]] || ! kill -0 $holder 2>/dev/null; then rm -rf $cache.lock; continue; fi
  sleep 5
done
print $$ > $cache.lock/pid
done_ wait-cache
trap "rm -rf '$cache.lock' 2>/dev/null; pkill -P $$ 2>/dev/null" EXIT
phase sync
mkdir -p $cache/src $out/ref
git -C $clone archive $sha | tar x -C $out/ref
extracted=(${pipestatus[@]})
want_files=$(git -C $clone ls-tree -r $sha | grep -vc '^160000 ')
got_files=$(find $out/ref \( -type f -o -type l \) | wc -l | tr -d ' ')
# A short extract (a full disk) must never become the kept source, stamped as this ref.
if [[ $extracted != "0 0" ]] || (( got_files != want_files )); then
  { print "ref $sha"; print "✘ sync-INCOMPLETE: the ref's source extracted $got_files of $want_files files (archive|tar exit $extracted): nothing kept, nothing checked"
    print "== FAIL: 1 ✘"; print "== done $out" } | tee $out/report.txt
  rm -rf $out/ref
  exit 1
fi
# What the kept folder last held (every gate writes its ref there), and how many files differ now: the release build's
# line says how warm it is.
built_from=$(cat $cache/ref 2>/dev/null); built_from=${built_from:-nothing}
# The Android check's Gradle outputs stay too (android/*/build, .gradle): deleting them each time
# made every Android check start cold.
synced=$(rsync -rlci --delete --exclude /.build --exclude /.build-test --exclude /build \
  --exclude /android/.gradle --exclude '/android/*/build' --exclude /android/build $out/ref/ $cache/src/ | grep -cE '^(>f|\*deleting)')
rm -rf $out/ref
ln -s $cache/src $out/src
print $sha > $cache/ref
done_ sync
tree=$(git -C $clone rev-parse "$sha^{tree}")
# Everything builds and runs in the kept folder by its own path, the same every run: SwiftPM keys
# what it built by the path it was built in, so a per-run path (verify-<sha>/src) builds cold.
src=$cache/src
plugin=(-Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing)

# ---- the head: commits, identity, traces, lint (as verify-landing.sh)
phase head
{
  print "ref $sha"
  print "tree $tree"
  print "base $(git -C $clone rev-parse $base)"
  print "== commits"
  git -C $clone log --format='%h %an <%ae> | %cn <%ce> | %ad | %cd | %s' --date=iso $base..$sha
  # The owner's commit rules, the same as the hooks' (scripts/commit-rules): identity, dates,
  # titles, trailers and agent traces, a ✘ per problem.
  if [[ -x $tools/commit-rules ]]; then
    (cd $clone && $tools/commit-rules check $base..$sha 2>&1)
  else
    print "✘ commit-rules missing: the commits weren't checked"
  fi
  print "== waits"
  (cd $src && [[ -x scripts/check-waits ]] && scripts/check-waits 2>&1 | grep -E '^(✘|waits )' || print "waits: no check in this ref")
  print "== checks"
  (cd $src && [[ -x scripts/check/run ]] && scripts/check/run 2>&1 | grep -E '^(✘|checks:)' || print "checks: none in this ref")
  print "== lint"
  # The base's own count is the bar: a change may not add style literals.
  lint_hits() { (cd $1 && ./scripts/lint-theme.sh 2>&1) | grep -cE '^[^ :]+\.swift:[0-9]+:' }
  mkdir -p $out/base-src && git -C $clone archive $base Sources scripts/lint-theme.sh | tar x -C $out/base-src
  ref_lint=$(lint_hits $src); base_lint=$(lint_hits $out/base-src); rm -rf $out/base-src
  if (( ref_lint > base_lint )); then print "✘ theme-lint $ref_lint (base $base_lint)"; else print "theme-lint $ref_lint (base $base_lint)"; fi
} > $out/r-head.txt 2>&1
done_ head

# ---- the radius (before any build: dump-package takes SwiftPM's lock on .build)
android=1; android_tools=0
[[ -x $src/android/scripts/check.sh && -x $HOME/Library/Android/jdk-17/Contents/Home/bin/java && -d $HOME/Library/Android/sdk/platforms ]] && android_tools=1
all_tests=(${(f)"$(cd $src/Tests && ls -d *Tests(/) 2>/dev/null)"})
test_targets=($all_tests)
story_names=""; all_stories=1
if (( radius )); then
  phase radius
  git -C $clone diff --name-only $base $sha > $out/changed.txt
  (cd $src && swift package dump-package > $out/package.json 2>/dev/null)
  eval "$(python3 -I $tools/gate-radius.py $src $out/changed.txt $out/package.json)"
  {
    print "== radius"
    if (( radius_full )); then
      print "full: $radius_why"
    else
      print "radius: $radius_why"
      print "tests: ${radius_tests:-none}"
      (( radius_all_stories )) && print "storylines: every gate storyline" || print "storylines: ${radius_stories:-smoke}"
      print "android: $( (( radius_android )) && print yes || print no)"
    fi
  } > $out/r-radius.txt
  if (( ! radius_full )); then
    test_targets=(${=radius_tests})
    all_stories=$radius_all_stories
    story_names=$radius_stories
    (( radius_android )) || android=0
  fi
  done_ radius
fi

# The storylines to run and their shards (shards.txt: "<i>\t<names>"), from the release build's list.
plan_shards() {
  # The gate's storylines, by name, and how long each took last time (both variants together).
  $rel/kore-storylines --list 2>/dev/null | grep -E '\[[^]]*\bgate\b' | awk '{print $1}' | sort -u > $out/stories-gate.txt
  if (( ! all_stories )); then
    print -l ${(s:,:)story_names} | sort -u | comm -12 - $out/stories-gate.txt > $out/stories-run.txt
    # A smoke name that isn't a gate storyline (renamed, untagged) is a hole: it says so. (An
    # area's catalogue holds non-gate storylines too; those just don't run.)
    unknown=(${(f)"$(awk -F'\t' '$1 == "smoke" {gsub(/ /, "\n", $2); print $2}' $tools/gate-radius.map | sort -u | comm -23 - $out/stories-gate.txt)"})
    (( ${#unknown} )) && print "✘ radius-unknown-storylines ${(j:,:)unknown}" >> $out/r-radius.txt
  else
    cp $out/stories-gate.txt $out/stories-run.txt
  fi
  # A ref from before its storyline hosts could run side by side runs them in one.
  grep -q 'hasPrefix("kore-storylines")' $src/Sources/KoreCore/KoreLog.swift 2>/dev/null || shards=1
  touch $times
  # Longest first onto the least loaded shard; the replays (one Codex writer at a time) in shard 1.
  python3 -I - $out/stories-run.txt $times $shards > $out/shards.txt <<'PY'
import sys
names = [l.strip() for l in open(sys.argv[1]) if l.strip()]
took = {}
for line in open(sys.argv[2]):
    parts = line.split("\t")
    if len(parts) == 2:
        took[parts[0]] = int(parts[1])
n = max(1, min(int(sys.argv[3]), len(names)))
load = [0] * n
shards = [[] for _ in range(n)]
replays = [s for s in names if s.startswith("ReplayDump")]
for s in replays:
    shards[0].append(s); load[0] += took.get(s, 8000)
for s in sorted((s for s in names if s not in replays), key=lambda s: -took.get(s, 8000)):
    i = load.index(min(load))
    shards[i].append(s); load[i] += took.get(s, 8000)
for i, s in enumerate(shards):
    if s:
        print(f"{i + 1}\t{','.join(s)}")
PY
}

# ---- the heavy phases (builds, tests, storylines) hold every one-build slot
# (KoreDev/tools/one-build.sh's locks): no other build or gate runs beside them, so no load from outside
# skews what they check. A slot held by whoever started this gate (one-build.sh verify-fast.sh …)
# is already ours.
slots=${KORE_BUILD_SLOTS:-2}
held=()
mine=($$ $PPID)
phase wait-slots
for i in $(seq 1 $(( plan ? 0 : slots ))); do
  lock=/tmp/kore-one-build.lock; (( i > 1 )) && lock=$lock$i
  while :; do
    if mkdir $lock 2>/dev/null; then print $$ > $lock/pid; held+=($lock); break; fi
    holder=$(cat $lock/pid 2>/dev/null)
    [[ -n $holder ]] && (( ${mine[(Ie)$holder]} )) && break
    [[ -n $holder ]] && ! kill -0 $holder 2>/dev/null && rm -rf $lock
    sleep 5
  done
done
trap "rm -rf '$cache.lock' ${held[*]} 2>/dev/null; pkill -P $$ 2>/dev/null" EXIT
done_ wait-slots

# ---- how much at once: storyline shards and test targets side by side, from the cores and the
# load as the heavy phases start (fewer with other builds running), unless given (--shards,
# --jobs, KORE_GATE_SHARDS, KORE_GATE_JOBS). What runs is the same whatever they are.
ncpu=$(sysctl -n hw.ncpu); perf=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || print $ncpu)
load=$(sysctl -n vm.loadavg | awk '{print $2}')
others=$(ps -axo %cpu=,command= | awk '$1 > 5 && /swift-build|swift-frontend|GradleDaemon|GradleWorkerMain|kore-storylines/' | wc -l | tr -d ' ')
# Room: the cores half again (test processes wait on I/O and each other), less the load beyond
# what's ours; halved again while other builds run. At least 2 of each, so a busy Mac still
# overlaps the phases; at most 5 shards (what the storylines were proven side by side at).
free=$(( ncpu * 1.5 - load )); (( others )) && free=$(( free / 2 ))
whys=()
if [[ -n $shards ]]; then whys+=("shards given"); else shards=$(( int(rint(free / 2)) )); (( shards < 2 )) && shards=2; (( shards > 5 )) && shards=5; fi
if [[ -n $jobs ]]; then whys+=("jobs given"); else jobs=$(( int(rint(free)) )); (( jobs < 2 )) && jobs=2; fi
(( shards < 1 )) && shards=1; (( shards > 6 )) && shards=6
(( jobs < 1 )) && jobs=1; (( jobs > ${#test_targets} && ${#test_targets} > 0 )) && jobs=${#test_targets}
why=${(j:, :)whys}; [[ -n $why ]] || why="auto"
parallel="shards $shards, jobs $jobs ($why: $ncpu cores, $perf performance, load $load, $( (( others )) && print "$others other builds" || print "no other builds"))"

# --plan: what would run, and on how many shards and jobs, then nothing more (no build: it lists
# the storylines with the kept release build).
if (( plan )); then
  rel=$src/.build/release
  print "parallel: $parallel"
  print "== tests (${#test_targets})"; print -l $test_targets
  plan_shards
  print "== storylines ($(wc -l < $out/stories-run.txt | tr -d ' ') in $(wc -l < $out/shards.txt | tr -d ' ') shards)"
  cat $out/shards.txt
  exit 0
fi

# ---- the Android check: a gate that selected it and can't run it fails
if (( android && ! android_tools )); then
  print "== android\n✘ android-NOT-RUN: the gate selected the Android check, but its check script, JDK 17 or SDK is missing" > $out/r-android.txt
elif (( android )); then
  phase android
  ( { print "== android"; cd $src/android && ./scripts/check.sh 2>&1 | grep -E '^(✔|✘|·|    |android check)' } > $out/r-android.txt 2>&1; print $EPOCHREALTIME > $out/t-android ) &
  android_pid=$!
fi

# ---- the Swift tests: built once in their own scratch folder, then every target at once
if (( ${#test_targets} )); then
  phase tests
  (
    cd $src
    swift build --build-tests --scratch-path .build-test $plugin 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > $out/swift-test-build.log
    built=$pipestatus[1]
    print $EPOCHREALTIME > $out/t-tests-built
    # A test build that failed leaves the last good bundles behind: running them would check old
    # code. It's a failure of its own, and nothing runs.
    if (( built != 0 )) || grep -qE '(^|: )error:' $out/swift-test-build.log; then
      print $built > $out/tests-build-failed
      grep -E 'error:' $out/swift-test-build.log | head -20 > $out/swift-test.log
      print $EPOCHREALTIME > $out/t-tests
      exit 0
    fi
    bins=$(swift build --scratch-path .build-test --show-bin-path 2>/dev/null)
    clt=/Library/Developer/CommandLineTools
    helper=$clt/usr/libexec/swift/pm/swiftpm-testing-helper
    if grep -q 'hasPrefix("swiftpm-testing-helper")' Sources/KoreCore/KoreLog.swift 2>/dev/null; then
      # Each target in its own process under its own name (swiftpm-testing-helper-<target>): its
      # own defaults domain, as when swift test ran them one after another.
      mkdir -p $out/helpers
      # How long one test target may run (KORE_GATE_TEST_LIMIT): the longest takes about a minute.
      test_limit=${KORE_GATE_TEST_LIMIT:-600}
      # `jobs` at a time, the longest-running targets first.
      order=(HostClientTests KoreHostTests KoreNetSystemTests KoreLinkTests KoreUITests KoreCoreTests StorylineTests NetTrustTests)
      queue=(${order:*test_targets} ${test_targets:|order})
      pids=()
      for t in $queue; do
        while (( ${#pids} >= jobs )); do
          pids=(${(f)"$(for p in $pids; do kill -0 $p 2>/dev/null && print $p; done)"})
          (( ${#pids} >= jobs )) && sleep 0.2
        done
        ln -sf $helper $out/helpers/swiftpm-testing-helper-$t
        b=$bins/$t.xctest/Contents/MacOS/$t
        ( log=$out/swift-test-$t.log
          DYLD_FRAMEWORK_PATH=$clt/Library/Developer/Frameworks DYLD_LIBRARY_PATH=$clt/Library/Developer/usr/lib \
            $out/helpers/swiftpm-testing-helper-$t --test-bundle-path $b $b --testing-library swift-testing > $log 2>&1 &
          h=$!
          # A test that waits for good (an await nothing resumes) would hold the check and its
          # slot for hours: past the limit its target is ended, and says which tests never ended.
          ( sleep $test_limit
            if kill -0 $h 2>/dev/null; then
              stuck=$(sed 's/\x1b\[[0-9;]*m//g' $log | awk '/◇ Test .* started/ { sub(/.*◇ Test /, ""); sub(/ started.*/, ""); s[$0] = 1 }
                /[✔✘] Test .* (passed|failed)/ { sub(/.*[✔✘] Test /, ""); sub(/ (passed|failed).*/, ""); delete s[$0] }
                END { for (n in s) printf "%s ", n }')
              print "✘ $t failed: hung past ${test_limit} s, ended; never finished: ${stuck:-?}" >> $log
              kill -9 $h
            fi ) &
          w=$!
          wait $h
          kill $w 2>/dev/null
          defaults delete swiftpm-testing-helper-$t >/dev/null 2>&1 ) &
        pids+=($!)
      done
      wait
      # A failing test on the known-flakes list runs once more, alone: it counts as flaky only if
      # that run passes (scripts/known-flakes.tsv).
      if [[ -f $tools/known-flakes.tsv ]]; then
        mkdir -p $out/reruns
        logs=(); for t in $test_targets; do logs+=("$t=$out/swift-test-$t.log"); done
        for line in ${(f)"$(python3 -I $tools/gate-tests.py --failing $logs)"}; do
          t=${line%%$'\t'*} n=${line#*$'\t'}; n=${n%%\(*}
          awk -F'\t' -v t=$t -v n=$n '$1 == t && $2 == n { found = 1 } END { exit !found }' $tools/known-flakes.tsv || continue
          b=$bins/$t.xctest/Contents/MacOS/$t
          DYLD_FRAMEWORK_PATH=$clt/Library/Developer/Frameworks DYLD_LIBRARY_PATH=$clt/Library/Developer/usr/lib \
            $out/helpers/swiftpm-testing-helper-$t --test-bundle-path $b $b --testing-library swift-testing --filter "/$n\\(" \
            > $out/reruns/$t.$n.log 2>&1
        done
      fi
    else
      # A ref from before its test processes could run side by side: one after another, as swift test does.
      swift test --skip-build --scratch-path .build-test $plugin > $out/swift-test-all.log 2>&1
      test_targets=(all)
    fi
    # In order, so the report reads the same however they finished.
    { grep -E 'error:' $out/swift-test-build.log | head -20; for t in $test_targets; do sed 's/\x1b\[[0-9;]*m//g' $out/swift-test-$t.log; done } > $out/swift-test.log
    print $EPOCHREALTIME > $out/t-tests
  ) &
  tests_pid=$!
fi

# ---- the release build, then the launch check and the storylines together
phase build
# Warm: the kept folder has a release build to go on from (only what changed compiles).
if [[ -x $src/.build/release/Kore ]]; then
  warmth="warm: $synced files changed since the kept build of ${built_from[1,7]}"
else
  warmth="cold: no kept build"
fi
{
  print "== release build"
  (cd $src && swift build -c release > $out/release-build.log 2>&1; print $? > $out/release-built)
  sed 's/\x1b\[[0-9;]*m//g' $out/release-build.log | grep -E 'error:|warning: [^s]|Build complete' | grep -v 'search path' | tail -20
  # A failed build leaves the last good binary behind: the launch check and the storylines would
  # run old code, so they don't run.
  release_ok=1; [[ $(<$out/release-built) == 0 ]] || { release_ok=0; print "✘ release-build failed (exit $(<$out/release-built)): no launch check, no storylines" }
  if (( release_ok )) && [[ -x $src/.build/release/Kore ]]; then
    inits=$(otool -l $src/.build/release/Kore 2>/dev/null | grep -cE '__mod_init_func|__init_offsets')
    if (( inits == 0 )); then print "static-initializers 0"; else print "✘ static-initializers $inits"; fi
  fi
} > $out/r-build.txt 2>&1
done_ build
print "release build: $warmth, $(printf %.1f $(( ended[build] - began[build] ))) s" >> $out/r-build.txt
rel=$src/.build/release
[[ $(<$out/release-built) == 0 ]] || rel=$out/no-release

if [[ -x $rel/Kore ]]; then
  phase launch
  (
    {
      print "== launch"
      cp $rel/Kore $out/KoreLaunch
      defaults delete KoreLaunch >/dev/null 2>&1
      mkdir -p $out/launch-logs
      KORE_LOG_DIR=$out/launch-logs $out/KoreLaunch >/dev/null 2>&1 &
      app=$!
      alive=0
      for i in {1..60}; do sleep 1; kill -0 $app 2>/dev/null || break; alive=$i; done
      if kill -0 $app 2>/dev/null; then
        socks=$(lsof -a -p $app -U 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
        if (( socks <= 1 )); then print "launch-unix-sockets $socks"; else print "✘ launch-unix-sockets $socks"; fi
        print "launch-threads $(ps -M -p $app | tail -n +2 | wc -l | tr -d ' ')"
      fi
      if (( alive >= 60 )); then print "launch: alive at 60 s"; kill $app 2>/dev/null; else print "✘ launch: died after $alive s"; fi
      wait $app 2>/dev/null
      defaults delete KoreLaunch >/dev/null 2>&1
      rm -f $out/KoreLaunch
    } > $out/r-launch.txt 2>&1
    print $EPOCHREALTIME > $out/t-launch
  ) &
  launch_pid=$!
fi

fixtures=${KORE_VERIFY_FIXTURES:-}
if [[ -n $fixtures && -x $rel/kore-storylines ]]; then
  phase storylines
  print "== replays" > $out/r-stories.txt
  print "== storylines (gate)" >> $out/r-stories.txt
  plan_shards
  lock=/private/tmp/kore-verify-replay.lock
  spids=()
  for line in ${(f)"$(<$out/shards.txt)"}; do
    i=${line%%$'\t'*}; names=${line#*$'\t'}
    # Shard i runs as kore-storylines-i (a link beside the binary): its own defaults domain and
    # pasteboard, shard 1 too, so a `scripts/storylines.sh` run elsewhere never touches a shard's.
    # (A ref whose hosts can't run under another name keeps the plain one, in its single shard.)
    if grep -q 'hasPrefix("kore-storylines")' $src/Sources/KoreCore/KoreLog.swift 2>/dev/null; then
      bin=$rel/kore-storylines-$i; ln -sf kore-storylines $bin
    else
      bin=$rel/kore-storylines
    fi
    domain=${bin:t}
    sout=$out/storylines/s$i
    mkdir -p $sout
    (
      defaults delete $domain >/dev/null 2>&1
      args=(--tag gate --name $names --cassettes $src/Tests/Fixtures/cassettes --out $sout)
      if (( i == 1 )); then
        # One replay at a time across every verifier (a Codex thread takes one writer).
        until mkdir $lock 2>/dev/null; do
          holder=$(cat $lock/pid 2>/dev/null)
          if [[ -z $holder ]] || ! kill -0 $holder 2>/dev/null; then rm -rf $lock; continue; fi
          sleep 2
        done
        print $$ > $lock/pid
        (cd $src && KORE_STORY_WAIT_SCALE=3 $bin $args --replay "$fixtures" > $sout/stdout.log 2> $sout/stderr.log)
        rm -rf $lock
      else
        (cd $src && KORE_STORY_WAIT_SCALE=3 $bin $args > $sout/stdout.log 2> $sout/stderr.log)
      fi
      defaults delete $domain >/dev/null 2>&1
    ) &
    spids+=($!)
  done
  wait $spids
  for f in ${(s:;:)fixtures}; do name=${f%%|*}; cp $out/storylines/s1/$name.dump $out/$name.dump 2>/dev/null; done
  # Every shard's failures, then one total, as one run's report reads; the times kept for next time.
  python3 -I - $out/storylines $times $out/stories-run.txt >> $out/r-stories.txt <<'PY'
import glob, json, os, sys
root, times, wanted = sys.argv[1], sys.argv[2], sys.argv[3]
want = {l.strip() for l in open(wanted) if l.strip()} if os.path.exists(wanted) else set()
seen = set()
passed = failed = skipped = 0
names = []
lines, took = [], {}
for path in sorted(glob.glob(os.path.join(root, "s*", "report.json")), key=lambda p: int(p.split("/s")[-1].split("/")[0])):
    for story in json.load(open(path)).get("stories", []):
        took[story["name"]] = took.get(story["name"], 0) + int(story.get("ms", 0))
        seen.add(story["name"])
        steps = [s.get("outcome") for s in story.get("steps", [])]
        if any(o == "fail" for o in steps):
            failed += 1
            names.append(story["name"])
        elif all(o == "skip" for o in steps):
            skipped += 1
        else:
            passed += 1
    text = os.path.join(os.path.dirname(path), "report.txt")
    if os.path.exists(text):
        lines += [l.rstrip("\n") for l in open(text) if "✗" in l or l.startswith("FAIL")]
shards = len(glob.glob(os.path.join(root, "s*")))
reports = len(glob.glob(os.path.join(root, "s*", "report.json")))
for l in lines[-19:]:
    print(l)
print(f"{passed} passed, {failed} failed" + (f", {skipped} skipped" if skipped else ""))
# Each failed storyline is a ✘ of its own, so one ✘ count over the report covers storylines too.
for name in names:
    print(f"✘ storyline {name}")
if reports < shards:
    print(f"✘ storylines-INCOMPLETE: {reports} of {shards} shards reported")
if not want:
    print("✘ storylines-NONE: no gate storyline was selected (an empty --list?)")
missing = sorted(want - seen)
if missing:
    print(f"✘ storylines-MISSING: {len(missing)} of {len(want)} never reported: {', '.join(missing[:20])}")
old = {}
if os.path.exists(times):
    for line in open(times):
        k, _, v = line.rstrip("\n").partition("\t")
        if v:
            old[k] = v
old.update({k: str(v) for k, v in took.items()})
with open(times, "w") as f:
    for k in sorted(old):
        f.write(f"{k}\t{old[k]}\n")
PY
  # A failed storyline on the known-flakes list (target "storyline") runs once more, alone, in a
  # host of its own: it counts as flaky only if that run passes.
  if [[ -f $tools/known-flakes.tsv ]]; then
    for name in ${(f)"$(sed -n 's/^✘ storyline //p' $out/r-stories.txt)"}; do
      why=$(awk -F'\t' -v n=$name '$1 == "storyline" && $2 == n { print $3 }' $tools/known-flakes.tsv)
      [[ -n $why ]] || continue
      bin=$rel/kore-storylines-rerun; ln -sf kore-storylines $bin
      rout=$out/storylines/rerun-$name; mkdir -p $rout
      (cd $src && defaults delete ${bin:t} >/dev/null 2>&1; KORE_STORY_WAIT_SCALE=3 $bin --tag gate --name $name --cassettes $src/Tests/Fixtures/cassettes --out $rout > $rout/stdout.log 2>&1; defaults delete ${bin:t} >/dev/null 2>&1)
      if python3 -I $tools/gate-stories.py rerun-passed $rout/report.json $out/storylines $name 2>/dev/null; then
        sed -i '' "s/^✘ storyline $name\$/flaky storyline $name: failed, passed on its rerun alone ($why)/" $out/r-stories.txt
      else
        sed -i '' "s/^✘ storyline $name\$/✘ storyline $name [known flaky: failed on its rerun too]/" $out/r-stories.txt
      fi
    done
  fi
  for f in ${(s:;:)fixtures}; do
    name=${f%%|*}
    print "$name $(wc -l < $out/$name.dump 2>/dev/null | tr -d ' ') rows, sha $(cut -d'|' -f1-4 $out/$name.dump 2>/dev/null | shasum | cut -c1-12)" >> $out/r-stories.txt
  done
  done_ storylines
fi

[[ -n ${launch_pid:-} ]] && { wait $launch_pid; ended[launch]=$(<$out/t-launch) }
[[ -n ${android_pid:-} ]] && { wait $android_pid; ended[android]=$(<$out/t-android) }
if [[ -n ${tests_pid:-} ]]; then
  wait $tests_pid
  ended[tests]=$(<$out/t-tests)
  {
    print "== swift test"
    if [[ -f $out/tests-build-failed ]]; then
      print "✘ swift-test-build failed (exit $(<$out/tests-build-failed)): no tests ran"
      sed 's/^/    /' $out/swift-test.log
    else
      grep -E '(^|: )error:' $out/swift-test-build.log | head -20
      logs=(); for t in $test_targets; do logs+=("$t=$out/swift-test-$t.log"); done
      flaky=(); [[ -f $tools/known-flakes.tsv ]] && flaky=(--flakes $tools/known-flakes.tsv --reruns $out/reruns)
      python3 -I $tools/gate-tests.py $flaky $logs || print "✘ gate-tests: the test logs couldn't be read (exit $?)"
    fi
  } > $out/r-tests.txt 2>&1
fi
# The heavy phases are over: the slots go back.
(( ${#held} )) && rm -rf $held

r=$out/report.txt
: > $r
{
  cat $out/r-head.txt
  print "parallel: $parallel"
  [[ -f $out/r-radius.txt ]] && cat $out/r-radius.txt
  [[ -f $out/r-android.txt ]] && cat $out/r-android.txt
  cat $out/r-build.txt
  [[ -f $out/r-launch.txt ]] && cat $out/r-launch.txt
  [[ -f $out/r-stories.txt ]] && cat $out/r-stories.txt
  [[ -f $out/r-tests.txt ]] && cat $out/r-tests.txt
  print "== times"
  for p in wait-cache sync head radius wait-slots android tests build launch storylines; do
    [[ -n ${began[$p]:-} && -n ${ended[$p]:-} ]] && printf "%-11s %6.1f s  (from %5.1f s)\n" $p $(( ended[$p] - began[$p] )) $(( began[$p] - start ))
  done
  [[ -f $out/t-tests-built ]] && printf "%-11s %6.1f s\n" tests-built $(( $(<$out/t-tests-built) - began[tests] ))
  printf "release build: %s, %.1f s\n" $warmth $(( ended[build] - began[build] ))
  [[ -f $out/shards.txt ]] && print "storyline shards $(wc -l < $out/shards.txt | tr -d ' '), stories $(wc -l < $out/stories-run.txt | tr -d ' ')"
  total=$(( EPOCHREALTIME - start )); queued=$(( ended[wait-slots] - began[wait-slots] + ended[wait-cache] - began[wait-cache] ))
  printf "total       %6.1f s: %.1f s queued (kept build folder, build slots), %.1f s the gate's own\n" $total $queued $(( total - queued ))
} >> $r 2>&1
{
  [[ -n $fixtures ]] || print "✘ storylines-SKIPPED: KORE_VERIFY_FIXTURES isn't set"
  if [[ -f $out/r-android.txt ]] && ! grep -qE '^android check: .*passed|android-NOT-RUN' $out/r-android.txt; then
    print "✘ android-INCOMPLETE: the check ended without its passed line"
  fi
} >> $r
crosses=$(grep -c '✘' $r)
{ (( crosses )) && print "== FAIL: $crosses ✘" || print "== PASS"; print "== done $out" } >> $r
cat $r
(( crosses == 0 ))
