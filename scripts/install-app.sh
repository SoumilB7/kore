#!/bin/zsh
# scripts/install-app.sh <built app> <installed app> <bundle id>
# Puts a built Kore in place of the installed one without ever leaving none: the new copy is made
# beside it first (while the old one still runs), then the two are swapped by rename once the old
# one has quit. A failure after the quit puts the old app back, reopens it and leaves the reason
# in its update-failed file, where Kore shows it on its update cue.
set -u
src=$1; dest=$2; bundle_id=$3
parent=${dest:h}; name=${dest:t}
work="$parent/.kore-install"
staged="$work/$name"; old="$work/$name.old"
failed_note="$HOME/Library/Application Support/${name:r}/update-failed"
margin_kb=$(( ${KORE_INSTALL_MARGIN_MB:-200} * 1024 ))

say_failed() { print -u2 -r -- "✗ $1"; }
running() { pgrep -af "^$dest/Contents/MacOS/" >/dev/null }

need_kb=$(( $(du -sk "$src" | cut -f1) + margin_kb ))
mkdir -p "$parent"
free_kb=$(df -Pk "$parent" | awk 'NR == 2 { print $4 }')
if (( free_kb < need_kb )); then
    say_failed "Not enough free space to install ${name:r}: it needs $(( need_kb / 1024 )) MB, $(( free_kb / 1024 )) MB are free. Nothing was changed."
    exit 1
fi
rm -rf "$work"
if ! mkdir -p "$work" || ! ditto "$src" "$staged"; then
    rm -rf "$work"
    say_failed "Couldn't copy ${name:r} into ${parent} (is the disk full?). Nothing was changed."
    exit 1
fi

was_running=""
if running; then
    was_running=1
    osascript -e "quit app id \"$bundle_id\"" 2>/dev/null || true
    # Kore asks first while chats work: swap only once it has really quit, never under a running
    # app (a cancelled quit would leave it running from a moved bundle).
    for _ in {1..60}; do running || break; sleep 1; done
    if running; then
        rm -rf "$work"
        say_failed "${name:r} is still running (quit cancelled?): nothing was changed."
        exit 1
    fi
fi

# After the quit nothing may leave no app: put the old one back, reopen it, say why there.
undo() {
    [[ -e "$dest" || ! -e "$old" ]] || mv "$old" "$dest"
    local version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$src/Contents/Info.plist" 2>/dev/null)
    mkdir -p "${failed_note:h}" && print -r -- "$version"$'\t'"$1" > "$failed_note"
    [[ -z $was_running || ! -e "$dest" ]] || env $(env | sed -n 's/^\(KORE_[A-Za-z0-9_]*\)=.*/-u \1/p') open "$dest"
    rm -rf "$work"
    say_failed "$1"
    exit 1
}
if [[ -e "$dest" ]]; then mv "$dest" "$old" || undo "Couldn't move the old ${name:r} aside: nothing was changed."; fi
mv "$staged" "$dest" || undo "Couldn't put the new ${name:r} in place: the old one is back."
rm -rf "$work"
rm -f "$failed_note"
print -r -- "installed $dest"
