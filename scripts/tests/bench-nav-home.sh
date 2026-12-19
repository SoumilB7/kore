#!/bin/zsh
# bench-nav's fixture restore, run with a fake HOME: the bench's Codex gets a login of its own,
# never a link to or a copy of the owner's ~/.codex/auth.json.
#
#   scripts/tests/bench-nav-home.sh [path/to/bench-nav.sh]
set -u
bench="${1:-${0:A:h:h}/bench-nav.sh}"
tmp=$(mktemp -d -t kore-bench-home)
trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then print -r -- "✔ $1"; else print -r -- "✘ $1"; fails=$((fails+1)); fi }

HOME="$tmp/home"; home="$tmp/bench"
mkdir -p "$HOME/.codex" "$home/fixtures/codex-1"
print -r -- '{"tokens":{"refresh_token":"owner-secret"}}' > "$HOME/.codex/auth.json"
print -r -- $'x\tcodex\tthread-1\trollout-2026-12-01T10-00-00-thread-1.jsonl' > "$home/fixtures/codex-1/fixture.tsv"
print -r -- '{}' > "$home/fixtures/codex-1/rollout-2026-12-01T10-00-00-thread-1.jsonl"
eval "$(sed -n '/^escape() {/p; /^restore() {/,/^}/p' "$bench")"
restore codex-1
check "the bench's Codex home is its own" '[[ $codex_home == $home/codex-home/codex-1 ]]'
check "its login isn't a link to the owner's" '[[ ! -L $codex_home/auth.json ]]'
check "nor a copy of it" '! grep -q owner-secret "$codex_home/auth.json"'
check "the owner's login is as it was" '[[ $(<$HOME/.codex/auth.json) == *owner-secret* && ! -L $HOME/.codex/auth.json ]]'

(( fails == 0 )) && print "bench-nav-home: all passed" || { print "bench-nav-home: $fails failed"; exit 1; }
