#!/bin/zsh
# scripts/install-app.sh on fake folders: an install never leaves no app, refuses low disk before
# anything changes, and a failed swap puts the old app back with its reason in update-failed. No
# app quits or opens (nothing runs from the fake folders) and the real /Applications is untouched.
#
#   scripts/tests/app-install.sh [path/to/install-app.sh]
set -u
installer="${1:-${0:A:h:h}/install-app.sh}"
tmp=$(mktemp -d -t kore-app-install)
trap 'chflags -R nouchg "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
fails=0
check() { # name, condition
    if eval "$2"; then print -r -- "✔ $1"; else print -r -- "✘ $1"; print -r -- "${out:-}" | sed 's/^/    /'; fails=$((fails+1)); fi
}
fake_app() { # path, version, marker
    mkdir -p "$1/Contents"
    print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>CFBundleShortVersionString</key><string>$2</string></dict></plist>" > "$1/Contents/Info.plist"
    print -r -- "$3" > "$1/Contents/marker"
}
fresh() { # a case's folders: built new app, installed old app, home
    rm -rf "$tmp/case"; mkdir -p "$tmp/case/home"
    fake_app "$tmp/case/build/Kore.app" 9.9.9 new
    fake_app "$tmp/case/Applications/Kore.app" 1.0.0 old
}
installed() { cat "$tmp/case/Applications/Kore.app/Contents/marker" 2>/dev/null || print none }
note="$tmp/case/home/Library/Application Support/Kore/update-failed"
run() { out=$(cd "$tmp" && HOME="$tmp/case/home" PATH="${fakebin:+$fakebin:}$PATH" "$installer" "$tmp/case/build/Kore.app" "$tmp/case/Applications/Kore.app" dev.kore.test.none "$@" 2>&1); code=$? }

fresh; fakebin=""; run
check "an install swaps the new app in" '[[ $code == 0 && $(installed) == new ]]'
check "and leaves no staging behind" '[[ ! -e "$tmp/case/Applications/.kore-install" ]]'
check "and no failure note" '[[ ! -e "$note" ]]'

fresh; KORE_INSTALL_MARGIN_MB=100000000 run
check "low disk is refused" '[[ $code == 1 && $out == *"Not enough free space to install Kore"* ]]'
check "before anything changed" '[[ $(installed) == old && ! -e "$tmp/case/Applications/.kore-install" ]]'

fresh; chflags uchg "$tmp/case/Applications/Kore.app"; run; chflags nouchg "$tmp/case/Applications/Kore.app"
check "an old app that can't be moved aside stays" '[[ $code == 1 && $(installed) == old ]]'
check "with its reason in update-failed" '[[ $(cut -f1 "$note" 2>/dev/null) == 9.9.9 && $(cut -f2 "$note" 2>/dev/null) == *"move the old Kore aside"* ]]'

fresh; fakebin="$tmp/fakebin"; mkdir -p "$fakebin"
print -r -- '#!/bin/zsh
[[ $1 == */.kore-install/Kore.app ]] && { print -u2 "mv: disk full"; exit 1; }
exec /bin/mv "$@"' > "$fakebin/mv"; chmod +x "$fakebin/mv"
run; fakebin=""
check "a new app that can't be put in place brings the old one back" '[[ $code == 1 && $(installed) == old ]]'
check "and says so in update-failed" '[[ $(cut -f2 "$note" 2>/dev/null) == *"the old one is back"* ]]'
check "with nothing left over" '[[ ! -e "$tmp/case/Applications/.kore-install" ]]'

(( fails == 0 )) && print "app-install: all passed" || { print "app-install: $fails failed"; exit 1; }
