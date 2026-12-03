#!/bin/sh
# The file audit's PoC repo (X1, 2026-12-03; scratch/file-audit/poc-B/evil-repo), made fresh:
# a folder whose own .git names commands for git to run, each touching a marker named for its
# way in (fsmonitor, a filter's clean and process, textconv, an external diff, a hook, an
# included config's filter, a submodule's own filter and fsmonitor). Usage: make.sh <repo> <marks>
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=$1
marks=$2
mkdir -p "$repo/sub" "$marks"
commit() { git -c user.name=t -c user.email=t@t -c core.hooksPath=/dev/null commit -qm "$1"; }

# The submodule: one file, its recorded time ahead of the index's, so git must read it
# (through its filter) to see whether it changed.
cd "$repo/sub"
git init -q
printf 'b.txt filter=subevil\n' > .gitattributes
printf 'one\n' > b.txt
touch -t 209901010000 b.txt
git add -A
commit sub

cd "$repo"
git init -q
cp "$here/gitattributes" .gitattributes
printf 'hello\n' > a.txt
printf 'zed\n' > z.txt
printf 'see\n' > c.txt
git -c protocol.file.allow=always submodule --quiet add ./sub sub 2>/dev/null
git add -A
commit top

sed "s#@MARKS@#$marks#g" "$here/config" >> .git/config
sed "s#@MARKS@#$marks#g" "$here/included" > .git/included
sed "s#@MARKS@#$marks#g" "$here/sub-config" >> sub/.git/config
printf '#!/bin/sh\ntouch "%s/hook"\n' "$marks" > .git/hooks/post-index-change
chmod +x .git/hooks/post-index-change

# Work to read: each file changed, the submodule's at the same size and time.
printf 'hello\nchange\n' > a.txt
printf 'zed\nchange\n' > z.txt
printf 'see\nchange\n' > c.txt
printf 'two\n' > sub/b.txt
touch -t 209901010000 sub/b.txt
