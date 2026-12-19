#!/bin/zsh
# scripts/hooks/install on clones whose paths hold spaces (as KoreDev's "Application Support"
# does): given as arguments, and by default from inside the clone.
cd "${0:A:h}/../.."
fails=0
check() { if eval "$2"; then print "✔ $1"; else print "✘ $1"; fails=$((fails + 1)); fi }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
here=$PWD
for name in "one clone" "two clone"; do
  git init -q "$tmp/with space/$name"
  mkdir -p "$tmp/with space/$name/scripts/hooks"
  cp scripts/hooks/install "$tmp/with space/$name/scripts/hooks/"
done
check "both named on the command line" '"$here/scripts/hooks/install" "$tmp/with space/one clone" "$tmp/with space/two clone" >/dev/null'
check "the first has the hooks" '[[ $(git -C "$tmp/with space/one clone" config core.hooksPath) == scripts/hooks ]]'
check "the second has the hooks" '[[ $(git -C "$tmp/with space/two clone" config core.hooksPath) == scripts/hooks ]]'
git -C "$tmp/with space/one clone" config --unset core.hooksPath
check "from inside, with no argument" '(cd "$tmp/with space/one clone" && scripts/hooks/install >/dev/null)'
check "it has the hooks again" '[[ $(git -C "$tmp/with space/one clone" config core.hooksPath) == scripts/hooks ]]'
check "a path that isn't a clone fails" '! "$here/scripts/hooks/install" "$tmp/no such clone" >/dev/null 2>&1'
(( fails == 0 )) && print "hooks-install: passed" || print "hooks-install: $fails failed"
exit $(( fails > 0 ))
