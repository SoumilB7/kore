#!/bin/zsh
# scripts/one-build.sh's share of the Mac: alone, a build runs as asked; beside another build it
# gets -j ncpu/slots (swift build and swift test, unless they name -j), and the second build waits
# while memory is low. Own queue, locks and a fake `swift`: never a real build slot.
cd "${0:A:h}/../.."
fails=0
check() { if eval "$2"; then print "✔ $1"; else print "✘ $1"; fails=$((fails + 1)); fi }
tmp=$(mktemp -d)
trap 'kill $holder 2>/dev/null; rm -rf $tmp' EXIT
mkdir -p $tmp/bin $tmp/tool
cp scripts/one-build.sh $tmp/tool/one-build.sh  # no devrun beside it: runs in place
print -r -- '#!/bin/zsh
print -r -- "swift $*" >> '$tmp'/calls' > $tmp/bin/swift
chmod +x $tmp/bin/swift
export PATH=$tmp/bin:$PATH KORE_BUILD_QUEUE=$tmp/queue KORE_BUILD_LOCKS=$tmp/lock KORE_BUILD_SLOTS=2 \
  KORE_BUILD_MIN_MB=0 KORE_BUILD_SWAP_WAIT=0 KORE_DEVRUN_JOB=1
ob() { /bin/zsh $tmp/tool/one-build.sh "$@" }
jobs=$(( $(sysctl -n hw.ncpu) / 2 ))

ob swift build --product a
check "alone: as asked" '[[ $(tail -1 $tmp/calls) == "swift build --product a" ]]'

sleep 60 & holder=$!
mkdir $tmp/lock && print $holder > $tmp/lock/pid
KORE_BUILD_MIN_MEM=0 ob nice -n 10 swift build --product b
check "beside another: -j $jobs" '[[ $(tail -1 $tmp/calls) == "swift build -j $jobs --product b" ]]'
KORE_BUILD_MIN_MEM=0 ob swift test --skip-build --filter X
check "tests too" '[[ $(tail -1 $tmp/calls) == "swift test -j $jobs --skip-build --filter X" ]]'
KORE_BUILD_MIN_MEM=0 ob swift build -j 3
check "a named -j stays" '[[ $(tail -1 $tmp/calls) == "swift build -j 3" ]]'
KORE_BUILD_MIN_MEM=0 ob swift package resolve
check "other commands untouched" '[[ $(tail -1 $tmp/calls) == "swift package resolve" ]]'
shims=(/tmp/kore-one-build-shim.*/swift(N))
check "slot and shim gone after" '[[ ! -e $tmp/lock2 ]] && { (( ${#shims} == 0 )) || ! grep -qs -- "$tmp/bin" $shims }'

before=$(wc -l < $tmp/calls)
KORE_BUILD_MIN_MEM=100 ob swift build --product c & waiting=$!
sleep 3
check "low memory: the second build waits" '[[ $(wc -l < $tmp/calls) == $before ]] && kill -0 $waiting'
kill $waiting 2>/dev/null; wait $waiting 2>/dev/null
kill $holder 2>/dev/null; wait $holder 2>/dev/null; rm -rf $tmp/lock
ob swift build --product d
check "alone again: as asked" '[[ $(tail -1 $tmp/calls) == "swift build --product d" ]]'

(( fails == 0 )) && print "one-build: all passed" || print "one-build: $fails failed"
exit $fails
