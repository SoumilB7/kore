# kore-host: Kore's chats on a box

kore-host runs Kore's chats on another machine, a "box": a Linux server, a workstation, a cloud
VM, a container or another Mac, anything you reach with `ssh`. A Kore window on your Mac shows a box folder's chats, while
the claude and codex CLIs run on the box, in its files. The Mac talks to it over your own SSH:
`ssh <box> ~/.local/bin/kore-host attach --as <grant>`. Nothing on the box listens on the
network, and nothing runs there while it's idle except one small daemon waiting on its Unix sockets.

The protocol is in [link-1.4-box.md](link-1.4-box.md).

## What a box needs

Only an SSH login from the Mac with a key (Kore's ssh never asks for a password). Kore finds the
rest itself and says what's missing.

| Machine | kore-host | Kept running by |
|---|---|---|
| Linux on x86_64 or arm64 (aarch64), any distribution | a static binary | a systemd user service, with linger |
| Linux without a systemd user session (containers, WSL, some VPSes) | the same | nothing: started on demand (below) |
| macOS 15 or later on arm64 or x86_64 | a macOS build | a LaunchAgent |

- **Started on demand.** Where there's no service manager, `kore-host attach` starts `kore-host
  run` itself (under `nohup`, in its own session) when no daemon answers, and it keeps running
  after. Its socket, pid and lock are in `~/.local/state/kore-host/run/`, its lines in
  `~/.local/state/kore-host/kore-host.log`. It behaves the same as the service, except that
  after the machine restarts it starts at the next connect.
- **Tools.** `rsync` for two-way sync and `git` for the CLIs. When one is missing, the box's line
  says so in one line ("rsync isn't on mybox · sync needs it") with the command that adds it:
  Kore runs it itself only where it needs no password (Homebrew on a Mac), and otherwise copies it
  for you to run (`sudo apt-get install -y rsync`, `sudo dnf …`, `sudo apk add …`).
- **The CLIs.** Set up agents installs them (below).

## Setting it up from Kore

1. In a new window (⌘N), the switcher at the top reads **This Mac | <boxes> | +**; click **+**
   (Add a box…). A window is either a folder on this Mac or a folder on a box, chosen when it
   opens. Type a host from your SSH config
   (it's suggested as you type), or any destination as `user@host` or `user@host:port`. A typed
   destination is kept in Kore's own list, never written into `~/.ssh/config`. Only letters,
   digits, `.`, `_` and `-` make a name, and none starts with `-`; ssh gets the host as one word
   after `--`, and the user and port as options.
2. Kore checks the machine over one ssh session that only reads (`uname`, `/etc/os-release`,
   `command -v` for the tools it uses, the CLIs' `--version`, `$SHELL`, `$HOME`, free room, the git
   identity). It keeps what it found for that box. It checks again only on Set up, Update, Set up
   agents or Check again.
3. The new window now stands on the box: its name as the title, and under it "Not set up on
   <box> · Set up". **Set up** runs, a line at a time:
   - **Checking** the machine, and stopping with one line if Kore can't run there (another CPU,
     macOS before 15, under 150 MB free);
   - **Getting** the right kore-host (Linux x86_64 or aarch64, or macOS): built on this Mac the
     first time, from the source Kore was built from, then kept (see
     [How Set up gets kore-host](#how-set-up-gets-kore-host));
   - **Copying** it to `~/.local/bin/kore-host.new`, running its `--version` there, and only then
     moving it over the old one (a running copy isn't disturbed, and one that can't run there
     never replaces one that can);
   - **Starting** it: `kore-host install-service` picks systemd, launchd or on demand;
   - **Letting this Mac in**: `kore-host allow <this Mac's name> --control full`;
   - **Connecting**.
4. Choose **Open Folder…**: a browser of the box's folders opens at its home. ↑ ↓ light a
   folder, Return goes into it, ⌫ or ← go up, ⌘⇧. shows dotfiles, and a path typed or pasted in
   its field goes there (`~` is the box's home). **New Folder** makes one; **Open** adds the lit
   folder (else the one shown, else the path typed) to what the box serves and opens its window.

The new window switches between this Mac and a box with the switcher, or with the box button in
its title row (it toggles between This Mac and the last box shown). On a box, the list under
Open Folder… holds the box's folders and the chats open in them; a chat's row opens its folder's
window with that chat in front.

Each failure is one line with the one action that fixes it:

| Line | Action |
|---|---|
| Can't reach <box> | Try again |
| Can't find <box> · check the name | Try again |
| <box> needs a key · ssh-copy-id <box> | Copy (run it in Terminal) |
| <box>'s host key is new · ssh <box> once in Terminal | Copy |
| <box>'s host key changed · check it, then ssh-keygen -R <host> | Copy |
| Not set up on <box> | Set up |
| Stopped on <box> | Start (`kore-host start`) |
| <box> doesn't know this Mac | Set up (grants this Mac again) |
| <box> needs an update | Update (copies this Kore's kore-host and restarts it) |
| rsync isn't on <box> · sync needs it | Copy, or Install where no password is needed |
| No agents on <box> yet | Set up agents |
| N differences from this Mac | Fix |
| Building kore-host needs Swift's Linux kit (about 2 GB) | Install (once, then Set up again) |
| Couldn't build kore-host | Show log |
| Couldn't install Swift's Linux kit | Show log |

These lines show under the box's name in the new window, one at a time, only when there's
something to do; with nothing else to say, a GitHub line shows while `gh` isn't signed in there.

An update restarts the daemon, which ends any turn that is running on the box; Kore asks first
when a chat there is working. Nothing dials until the new window stands on a box (or a box
window opens), and nothing polls.

## Updates

A box runs the latest release without anyone logging in to it:
- **Keep boxes updated** is on by default on the Mac. When a box is on an older kore-host than
  the latest release the Mac found, and no chat is working there, the Mac asks it to update.
- The box downloads its own binary from the release and checks it as `kore-host update` does. It
  swaps it in and restarts; the Mac and phones reconnect by themselves.
- If the box can't reach GitHub, the Mac downloads the release itself, checks it, and the box
  pulls the three files over the link. The box checks them the same way.
- Devices shows `Updating mybox…`, then `updated to 0.3.0` for a moment.
- A box on the same version or newer (a dev build) is never asked, and the box refuses a
  downgrade anyway.
- The box writes a journal line, and `kore-host status` says what happened:
  `updated  to 0.3.0 by Soumil's MacBook Air, 5 min ago`.

On the box itself:

```
$ kore-host update
kore-host 0.2.3 → 0.3.0
  ✓ found 0.3.0 (github.com/SoumilB7/kore, released 2 days ago)
  ✓ downloaded kore-host-linux-x86_64 (23 MB)
  ✓ signature checks out (SoumilB7 release key)
  ✓ 2 chats idle, safe to restart
  ✓ swapped, restarting… phones and Macs reconnect by themselves
kore-host 0.3.0 is running
```

- While a chat is working it stops before downloading: `1 chat is working · run again when they
  finish, or --now`.
- Offline, it says so and names the three files to copy over for `kore-host update --file`.
- A signature or hash that doesn't check out is refused in one line, and nothing changes.
- `kore-host update --check` prints one line (`0.3.0 is out (you have 0.2.3) · kore-host
  update`) and downloads no binary.
- Piped, `update` prints `key: value` lines.

`kore-host status` shows its `update` line from what it already knows (the last check, or the Mac
that keeps the box current) and never goes online.

To remove a box, right-click it in the switcher and choose **Remove**. Kore forgets the box on this Mac and
changes nothing on the box.

## Set up agents

**Set up agents** (the box's line in the new window, or its right-click menu in the switcher) opens one popup with a line per
agent:
- **claude**: installed with its own installer (`curl -fsSL https://claude.ai/install.sh`, into
  `~/.local/bin`);
- **codex**: its npm package under `~/.npm-global` when `npm` is there, else its standalone
  binary from its GitHub release into `~/.local/bin`;
- **gh**: its release binary into `~/.local/bin`.

All of them go under your home without sudo, where the box's service looks (its PATH has
`~/.local/bin` and `~/.npm-global/bin`). An installer that needs a tool the box lacks says which,
with the command that adds it. Once installed, each line signs in on the box through its
no-browser flow: the page opens in this Mac's browser, the code has Copy, and claude takes the
code back in a field. The login stays on the box. Kore never copies this Mac's logins, keys or
settings to a box.

In a box chat, the Account popup is the same as a local chat's, with the box's login for that
chat's CLI: its sign-in (no browser on the box, no key) and the account it shows are the box's.
Kore never signs anyone out on a box: a CLI's sign-out ends the login on every machine.

Claude can have more than one account on a box: the default (`~/.claude`) and each folder of
`~/.config/claude-accounts`, a config folder you signed in there yourself
(`CLAUDE_CONFIG_DIR=~/.config/claude-accounts/<name> claude auth login`). With more than one, a box
chat's Account popup lists them, each with its usage when hovered, and the chat's own checked.
Picking another moves that chat: its CLI starts again on the same session as that account, and
new chats in its folder start on it too. Before a chat or a usage read runs in an account's
folder, the default's chats, settings and skills are linked into it where it has none of its own;
its login files are never touched. A login you moved to a box this way (its sign-in deleted from
this Mac) shows in this Mac's own list as on that box, never as signed out, and Kore doesn't
switch to it, read it or sign it out here. Codex keeps one login per box for now.

## A box window

A box window's left panel is the box folder's files, with the Files explorer's buttons, keys and
menus: New File, New Folder, Rename (Return or F2), Move to Trash (⌘⌫, with the same question;
it goes to the box's trash, `~/.local/share/Trash` or `~/.Trash`, never deleted for good), ⌘X ⌘V
and drag to move, Copy Path and Copy Relative Path, Find in Folder…, Search (⇧⌘F) and Go to
File (⌘P) over the box's files (`rg` there when it has it). A drop from Finder copies files of up
to 12 MB onto the box. Changes show at once; one the box refuses goes back, with a line saying
why. Files open in Kore's editor and previews (Markdown, HTML, images, CSV, diagrams) and save
back to the box; a file changed on the box since it was opened isn't overwritten: the editor
says so (Compare, Reload, Keep Mine). Files over 2 MB open read-only, their first 2 MB.

The box watches only the folders open in a box window's explorer (inotify on Linux), and only
while it shows them; their changes, and those of open files, show by themselves. Where it can't
watch, a turn's end lists them again. Nothing polls, and an idle box window sends nothing.

Not on a box from here: Open with Default App, Reveal in Finder, Compress, and Copy, Duplicate or
Paste of copies (a box file moves; it isn't copied from this Mac).

When the link drops for more than 2 seconds, one card over the window says
"<box> disconnected · last update 14:32", with Reconnecting… and **Try again**, or the action
that fixes it (Start, Set up, Update). The chats stay readable under it, and a message typed
meanwhile waits: "Sends when <box> is back". The card goes once the link is back.

Under the agents, the popup lists what else differs from this Mac, so box chats behave the same:
- each CLI's presence and version (claude, codex, gh, git, node, rsync), when the major or minor
  version differs, with **Update** for the agents;
- each CLI's login: not signed in, or signed in as someone else;
- the git identity, with **Use mine** (`git config --global user.name` and `user.email` there);
- claude's user MCP servers, skills, plugins and agents, and codex's MCP servers, by name, and
  each CLI's default model. These are listed only, never copied: a server's entry can carry a
  secret. `kore-host facts` reads them on the box, names only.

The compare is kept with the box and runs again only on Set up, Update, Set up agents or **Check
again**.

## How Set up gets kore-host

Kore's release carries no binaries: Kore itself is built from source on your Mac, and so is
kore-host, the first time a box needs it. Set up and Update look, in order, for:

1. the `koreHostBinary` setting (`defaults write dev.kore.Kore koreHostBinary <path>`): a file,
   or a folder holding `kore-host-<platform>[.xz]`, for development;
2. the cache: `~/Library/Application Support/Kore/kore-host/<version>-<commit>-<platform>`
   (`linux-x86_64`, `linux-aarch64`, `macos-arm64`, `macos-x86_64`), what an earlier Set up
   built;
3. for a Mac box like this Mac, the `kore-host` built beside Kore (a development build);
4. a build, now.

A build uses the source at the commit Kore was built from (Info.plist's `KoreSourceCommit`): the
checkout Kore was compiled in when it's still there at that commit, else a shallow fetch of that
commit from github.com/SoumilB7/kore into `~/Library/Application Support/Kore/kore-host-src`
(a build without the key fetches its version's tag). The box's line says each step ("Getting
Kore's source…", "Building kore-host for Linux arm64… 3 min"); builds run at low priority, and
two boxes that need the same build share one.

- **A Mac box** builds with this Mac's own Swift (`swift build -c release --product kore-host
  --arch arm64|x86_64`). Nothing to install.
- **A Linux box** needs Swift's Linux kit: the open-source Swift toolchain this source pins
  (6.4.2) and its Static Linux SDK, about 2 GB in all. When either is missing, the box's line asks
  once: "Building kore-host needs Swift's Linux kit (about 2 GB) · Install". Install puts it in
  your home, without sudo:
  - swiftly, from swift.org's installer (`installer -pkg swiftly.pkg -target
    CurrentUserHomeDirectory`, used only when it's signed by Swift Open Source), then
    `swiftly init --no-modify-profile --skip-install`, so your shell profile is left alone;
  - the toolchain: `swiftly install 6.4.2`, into `~/Library/Developer/Toolchains`;
  - the SDK: `swift sdk install <url> --checksum <checksum>`, the address and checksum from
    swift.org's release list (`/api/v1/install/releases.json`); swift checks the download
    against the checksum.

  The build is then `swift build --swift-sdk <arch>-swift-linux-musl -c release --product
  kore-host -Xlinker --strip-all`: a static binary that runs on any distribution.

A failure is one line: "Couldn't build kore-host · Show log" (the log is
`<version>-<commit>-<platform>.log` beside the cache), or "Couldn't install Swift's Linux kit ·
Show log" (`linux-kit.log`). A new version's first build removes what older versions left in the
cache; the scratch folders (`.build-linux`, `.build-macos`) stay, so its build is incremental.
Whatever the source, the box runs the new binary's `--version` before it replaces the old one.

## Setting it up by hand

From a release, on the box, once a release carries `kore-host.sh` (none does yet: until then
Kore's Use SSH… puts this Mac's own build of kore-host there instead). Kore offers this line
(New box…, in Devices' Add a box and the Welcome's "+") only after the latest release's assets
name `kore-host.sh`, asked once a run when those choices open:

```sh
curl -fsSL https://github.com/SoumilB7/kore/releases/latest/download/kore-host.sh | sh
```

It downloads the box's kore-host (x86_64 or aarch64), checks it against the release's
`SHA256SUMS` and that file's Ed25519 signature (`SHA256SUMS.sig`, Kore's release key, with
OpenSSL 3; where openssl can't, kore-host checks it), puts it in `~/.local/bin` and runs
`install-service`. `kore-host update` does the same later; `kore-host verify SHA256SUMS` checks a
downloaded release.
The release's `kore-tailnet` (Kore's own tailnet, for a box without Tailscale) goes beside it,
checked the same way (by openssl, else by the kore-host just installed); when nothing there can
check its signature it's skipped with one line, never failing the install.

Or build kore-host from a checkout of Kore with the same toolchain and SDK (see above), or take the
one Set up kept in `~/Library/Application Support/Kore/kore-host/`.

```sh
# On the Mac, in a checkout of Kore
swift=~/Library/Developer/Toolchains/swift-6.4.2-RELEASE.xctoolchain/usr/bin/swift
$swift build --swift-sdk x86_64-swift-linux-musl -c release --product kore-host -Xlinker --strip-all
cp "$($swift build --swift-sdk x86_64-swift-linux-musl -c release --show-bin-path)/kore-host" kore-host
ssh box mkdir -p .local/bin
scp kore-host box:.local/bin/kore-host.new
ssh box 'chmod 755 .local/bin/kore-host.new && mv -f .local/bin/kore-host.new .local/bin/kore-host'

# On the box
~/.local/bin/kore-host install-service
~/.local/bin/kore-host allow <this Mac's name> --control full
~/.local/bin/kore-host status
```

On the Mac, `scutil --get LocalHostName` prints the name Kore uses for its grant. If you want a
different name, set it with `defaults write dev.kore.Kore boxGrant.<box> <name>`.

`install-service` picks how kore-host keeps running: launchd on a Mac, systemd where a user
manager answers (`systemctl --user`), and otherwise on demand. `KORE_HOST_SERVICE=systemd`,
`launchd` or `on-demand` picks one by hand. On a Mac it writes
`~/Library/LaunchAgents/dev.kore.kore-host.plist` (`KeepAlive` on failure, the CLIs' folders and
Homebrew's on PATH) and loads it into the desktop session, or the user's own when you're only
logged in over ssh; if launchd refuses, it falls back to on demand. On demand, it remembers that
in `~/.local/state/kore-host/service` and starts the daemon now.

With systemd, `install-service` does four things:
- writes `~/.config/systemd/user/kore-host.service` with the binary's real path, and with a
  PATH that includes `~/.local/bin`, `~/.npm-global/bin`, `~/.bun/bin`, `/usr/local/bin` and
  `/usr/bin`;
- turns on linger (`loginctl enable-linger`), so the service keeps running after you log out.
  If it can't, it prints the `sudo` command that does;
- enables the service;
- (re)starts it.

Run it again after replacing the binary.

## Two-way sync

A box folder lives on the box, and its chats work on the box's files. To also have those files on
the Mac, pair the box folder with a Mac folder: click the Sync button in the box window's title
row (beside the panel button) and pick or make a folder in the open panel. Kore then:
- refuses a Mac folder that already syncs, or sits inside or around one that does, and a box
  folder inside or around a synced one (its Sync button says "Inside <folder>, synced"), naming
  the pair in the way;
- looks at both folders. When the box folder is empty, the Mac's files go to the box; when the
  Mac folder is empty, the box's files come to the Mac. When both have files it asks once, "Both
  have files · Merge (keeps both on conflicts)": a file on one side only goes to the other, and a
  file on both that differs is kept twice (see below);
- asks once before carrying more than 1 GB or 20,000 files, and refuses when the other side hasn't
  the room;
- keeps the pair (the box, the box folder and the Mac folder) in Kore's settings. The Sync
  button's popup then says "Synced locally to ~/Desktop/app", and the window's folder name shows
  the same on hover.

While the box folder's window is open, Kore keeps both sides the same with rsync over your SSH
login. The Mac watches its side with FSEvents; kore-host watches the box's with inotify and only
says what changed. Nothing polls, and nothing syncs while the window is closed: the next open
catches up. The Sync button's dot is accent while in sync, pulses while files move, and is grey
while the sync is paused.
- Both ends leave out `.git/`, `.build/`, `node_modules/`, `.DS_Store` and what each folder's
  `.gitignore` names. Only regular files are carried.
- Edits, new files and deletes go both ways: a file deleted on one side is deleted on the other.
- A file changed on both sides since the last sync is kept twice: the Mac's in place, and the
  box's beside it as `<name> (<box>).<ext>`. The Sync button's popup says so.
- A side that is missing or empty, or a round that would delete more than half of what was agreed
  (10 files or more), pauses the sync; the Sync button's popup asks before such a delete.
- When a sync can't run (the box is offline, or rsync is missing), the Sync button's popup says
  "Sync paused", and the next change tries again.

To stop, click the Sync button and choose **Stop syncing**; **Open <folder>** shows the Mac
folder in Finder. It ends the sync and forgets the pair;
no file is deleted on either side.

What both sides last agreed on (each file's size and mtime) is kept in
`~/Library/Application Support/Kore/hosts/<box>/sync/`, and goes with the pair.

## Commands

| Command | |
|---|---|
| `kore-host status` | Shows the version, whether the daemon runs, the service and linger, updates (`update`, and `updated` after a Mac's), grants, folders (missing ones marked), and where claude and codex were found. Offline: it reads only what's kept. |
| `kore-host allow <name> [--control watch\|act\|full]` | Grants a client. `allow` again issues a new secret. |
| `kore-host allow <name> --service [--to <chat id>] [--from <program>]` | Asks you to allow a service on this box (a watcher, a cron job): messages into its chats, with no chat in the middle, once you Allow it on your Mac or phone. `--to` keeps it to one chat, `--from` to one program. See [Services](#services). |
| `kore-host revoke <name>` | Removes a grant, a service's too. Its connection ends at its next command; a service's next send is refused. |
| `kore-host grants` | Lists the grants and their control, and the services: the chat each sends to, its program, and the device that allowed it (or "ignored"). |
| `kore-host run` | Runs the daemon (what the service runs). A second one exits and leaves the first alone. |
| `kore-host install-service` | Installs and (re)starts it: the systemd user service, the LaunchAgent, or on demand. |
| `kore-host start` | Starts the daemon as it was installed. |
| `kore-host facts` | Prints the CLIs' MCP servers, skills, plugins, agents and default models, by name only, as JSON. |
| `kore-host uninstall [--purge]` | Stops and removes the service, the LaunchAgent or the on-demand daemon. `--purge` also removes the state, grants and config. |
| `kore-host update [--check \| --file <kore-host-linux-ARCH.xz>] [--now] [--force]` | Takes the latest release (or that file, with `SHA256SUMS` and `SHA256SUMS.sig` beside it): checks the signature, the hash and the new binary's version, refuses an older one without `--force`, waits for working chats unless `--now`, swaps it in with one rename and restarts the daemon. A failure leaves the old binary. `--check` only says whether a newer one is out. See [Updates](#updates). |
| `kore-host verify <file>` | Checks `SHA256SUMS` beside the file against its signature, then the file (or, for `SHA256SUMS`, every listed file beside it). |
| `kore-host upgrade [--want <version>] [--grant <name>]` | Puts the box on KoreNet, each step only when it isn't done: updates to the latest release when older than `--want`, installs or starts the service, turns `net on` and makes `<name>`'s grant (full) when it's missing. Prints `key: value` lines (`version`, `link`, `update`, `service`, `linger`, `device`, `code`, `mac`, `net`, `tailscale`, `node`, `login`, `listen`, `error`, `action`, `state`). Exits 0 when done, 2 when a person is needed (`error: tailscale stopped\|tailscale signed out\|tailscale absent\|no sudo\|port held`, with the line to run in `action`), 1 on a failure. Running it again changes nothing. Kore runs it over SSH by itself while KoreNet is on. |
| `kore-host --version` | Prints the version and the link version. |
| `kore-host mcp` | The `kore_app` MCP server a chat's CLI starts with while its Arsenal is on. kore-host runs it; it isn't run by hand. |

The control levels:
- `watch` reads only.
- `act` also sends, stops, answers, sets the mode, plan and model, makes chats and adds folders.
- `full` also gets the model pickers and context, may raise a chat's mode, and signs the box's
  CLIs and `gh` in.

## Files

| Path | |
|---|---|
| `~/.local/bin/kore-host` | the binary |
| `~/.config/kore-host/config.json` | `{"folders": ["/home/you/Code", "~/other"]}` (0600) |
| `~/.local/state/kore-host/grants/<name>.json` | one per grant, with its secret (0600) |
| `~/.local/state/kore-host/chats/<id>/` | each chat's record and log |
| `~/.local/state/kore-host/models.json` | each CLI's models, as it last listed them |
| `$XDG_RUNTIME_DIR/kore-host/` | `link.sock`, `agent.sock`, `run.lock` and `kore-host.pid` (`/run/user/<uid>` without `XDG_RUNTIME_DIR`) |
| `~/.config/systemd/user/kore-host.service` | the systemd service |
| `~/Library/LaunchAgents/dev.kore.kore-host.plist` | the LaunchAgent, on a Mac |
| `~/.local/state/kore-host/service` | `launchd` or `on-demand`, when kore-host isn't a systemd service |
| `~/.local/state/kore-host/kore-host.log` | the on-demand daemon's and the LaunchAgent's lines |

On a Mac box, the state and the socket live in `~/Library/Application Support/kore-host/` unless
the XDG variables are set. On demand, the socket, pid and lock are in
`~/.local/state/kore-host/run/`.

How the box handles its files:
- `XDG_CONFIG_HOME` and `XDG_STATE_HOME` move these, as usual.
- Paths in `config.json` must be absolute or start with `~`.
- If `config.json` can't be read, it's kept as it is, the journal says why, and nothing saves
  over it. Fix it, then restart the service.
- A folder that's gone stays listed as missing.
- kore-host's own log lines go to the journal: `journalctl --user -u kore-host`. They cover
  start, stop, connections, refusals, CLI starts and stops, and failed writes. They never hold
  a secret or anything said in a chat.

## Arsenal

A box chat's agent can use Kore's own tools (new tabs, other chats, this chat's model), as a chat
on the Mac can, once you turn Arsenal on for it: right-click its tab, or ⌥⌘K. The tier is kept in
the chat's record on the box, with the same rules and limits as on the Mac.
- The box is the tier's and the opener's one writer. A Mac or phone shows the box's word, and says
  a change made on it (`chat.setArsenal`) with the version it last saw (`arsenalRev` in the chat's
  meta). A lower tier always goes; a higher one, or Device for longer, only on the current
  version, or from an older Kore that names none, only when the box didn't set or lower it since.
  The tier a message or a follow carries isn't taken. A Mac takes the box's opener and says one
  only when it opens or takes over a chat itself.
- While Arsenal is on, kore-host starts the chat's CLI with `kore-host mcp`, the `kore_app` MCP
  server. Turned on or off, the CLI starts again at its next message.
- Each tool call goes to the daemon on `agent.sock` with the chat's id and a secret the daemon gave
  that CLI alone. A call about the box's own chats, History and windows kore-host answers itself,
  a Mac linked or not, judged by the calling chat's tier and mode (never a link's grant): open a
  past chat, send to a closed one, fork, close, archive and put back, new chats here, close one
  of the box's windows (Device). Calls about the Mac's chats, windows and files go to the Mac.
- Opened, woken or forked by a chat, a chat starts no freer than that chat and never above Auto,
  with its Arsenal off, counted against that chat's new chats, and recorded as its helper. Its
  mode is held to the caller's exactly (`modeMost`, through its history's replay too), not only
  under a level, and all of that is written in the save that opens it. An archived chat is put
  back first, and only by the chat that opened it (else from History). A window closes only with
  nothing in it to lose (a command running in one of its terminals included), never forced, and
  never the caller's own; its chats close together, then History's keeping applies once.
- Every open of a past chat, a viewer's History, a phone's or an agent's, is one operation done
  after any wait for the CLI's list, by what the box holds then: the caller's tier, reach and
  budget, and the chat open, closed, archived or moved. Two at once make one chat; only the one
  that opened it sets what it starts with. A sleeping chat ranks by its kept mode, "Allow commands
  in Plan" and Always allow, as it will start. A phone's open, or a grant's without full control,
  starts no freer than Auto.
- A message from a box chat carries its sender and report-to: the sender's next tool result (or
  one wake, idle) says when the work ended. The answer comes once the chat took it.
- `kore_show_tab` needs a screen: the Mac's; with none linked it isn't connected.
- Every call is one journal line as it ends: a request id, the chat, the command, the tier it was
  judged by, who answered it (`box`, `mac` with which Mac, or `none`) and how it ended, never what
  it said; a refusal repeated is written once a minute. A call the Mac had no chat for that the box
  answers is one `tool route` line, then its outcome.
- The tier is a field in the chat's record: code running as the box user can change it, but such
  code can already act as you with `kore-host attach --as`, so it gains nothing new.
- A chat's Device comes from the Mac with its end time (Touch ID there, 24 hours): kore-host
  keeps both in the chat's record and ends it itself at that time, by the box's clock, with or
  without a Mac linked, and after a restart. Device with no end (a phone's, an older Mac's) is
  Window here.
- New chats open on the same box and folder; `place: "mac"` (Device) opens one in a window on the
  Mac: the one `folder` names, else the synced folder's; else it's refused, listing the Mac's open
  windows.
- `folder` (`kore new --folder F`, Device) opens a new chat in another folder: one this box
  serves opens here, as the Mac would; any other goes to the Mac, which opens that folder's window
  if none is open (an existing folder; a box's as `box:path`, only on a box Kore has and is
  connected to). Below Device: "A chat in another folder needs Arsenal's Device tier".
- `silent` (`--silent` on `kore new`, `kore open`, `kore send`) leaves the tab in front where it
  is: the new or opened tab isn't selected, its window isn't brought forward (a new one opens
  behind) and Kore isn't activated. The chat decides from what the user asked.
- `kore_send` (`kore send`) to a chat that isn't open opens it from the folder's History first,
  as `kore_open_chat` does, then sends; every refusal is checked before anything opens.
- A call that needs the Mac, with no Mac connected, says "Kore isn't connected to <box> right now";
  one naming a chat nothing on the box matches says no chat matches; a reminder says it needs Kore
  on the Mac for now.
- At Device a box chat sees every chat on the box.
- `kore-host devices allow|remove|rekey|forget-approval` are refused from a Kore chat's own
  commands (its `KORE_CHAT`, the running box's word on its ancestry, or a process still in
  kore-host's systemd service, detached or not), from a process the box can't trace, and when
  the running box doesn't answer; each is journaled. It stops a chat's CLI from running them, not
  a chat set on getting round it (moved out with `systemd-run`, `ssh localhost`, or the files
  edited directly): a chat with Full access acts as you.
- The box's device list is its own (welcome cap `box-trust`). A Mac's push proposes each
  device: what the box learned or decided itself about a device it knows (a Mac's key after its
  handover, the enclave mark, the approval key, node keys seen here, when it was last seen)
  stays the box's.
- A device removed on the box (`kore-host devices remove`, or a phone's removal of a lost Mac) is
  kept out (`devices/revoked.json`), ordered by the box's own revocation epoch, never by a Mac's
  clock: no push brings it back, from any Mac, whatever it says. The box names it in its answer,
  with the epoch, and Devices on the Mac shows "<device> removed on <box> · Allow again". Allow
  again asks for Touch ID and sends a re-allow signed with that Mac's approval key, naming the
  box, the device and that epoch; the box takes it once, and the Mac's next push brings the
  device back. A re-allow of an older removal is refused. On the box itself, `kore-host devices
  allow <code>` lets one back; `kore-host devices` lists those kept out.
- An allowed phone keeps what it was allowed however long its Mac is away: the box no longer
  lets phones only read when no Mac has vouched for its list lately. A removal takes effect
  when the Mac (it pushes removals as soon as it reaches the box) or the box's console does it.
- The box's name is the one you gave it on the Mac (Devices ⋯ Rename): the Mac sends it with its
  pushes, the box keeps it (`name.json`) and says it in its welcome (`host.named`) and, when it
  changes, as `box.named` to every link, so phones show it while the Mac is away. Until a Mac
  sends one the box says its host name, as before; it never names itself.

## Services

A process on the box that isn't a chat (an always-on watcher, a cron job) can send messages into
the box's chats with a pass of its own, so no chat has to stay open to relay them. Only you make
one, on an owner device.
- `kore-host allow <name> --service [--to <chat id>] [--from <program>]` asks for it: the box
  shows an Allow card on each of your Macs (and phones) linked to it over KoreNet, and waits up to
  100 s. Only Allow makes it, or gives an existing one a new pass; the old pass stops then. With
  none of your devices connected it says so and makes nothing.
- What you allowed is signed by the device you allowed it on, with a key that needs you there
  for each signature: a Mac's service-approval key (a Secure Enclave key that asks for Touch ID
  or the Mac's password after Allow; Kore refuses a kept key that asks for anything else, such as
  an app password), a phone's fingerprint key. Never a Mac's identity key. The
  box learns a Mac's approval key with that Mac's first Allow, vouched for by the Secure Enclave
  identity key it holds for the Mac (not an older file key: that Mac links again first), and
  keeps it: the Mac's card says the box will learn it, with the key's print, and the box's answer
  and journal show the same print. A devices push from the Mac never sets or changes it.
  `kore-host devices forget-approval <Mac>` forgets it (a Mac set up again; journaled), after
  which that Mac's earlier approvals stop and its next card says the box learns a key again.
- A phone allows services once a Mac of yours vouched for it: the Mac asks "Let <phone> allow
  services?" (once, when you use services) and signs the phone's fingerprint key with its
  approval key, at Touch ID. A Mac takes a phone's Allow only with its own vouch; a box, once it
  holds that Mac's approval key, only with that Mac's vouch.
- The approval is kept with the pass in `grants/services/<name>.json` (0600), apart from the
  link's grants. At every send the box checks the signature against its device book, and that it
  was made for this box. A file without a good signature is ignored and journaled once
  (`audit service ignored`), whoever wrote it. A pass revoked or replaced here is listed by its
  hash (`grants/services/.revoked`, the newest 1024), and each name keeps when its newest revoked
  pass was made (`.floors`), so a copy of its file put back, or an older one, sends nothing.
- `--to` is resolved to one chat when you allow it and matched exactly after. `--from` keeps it
  to one program: a full path (the process that runs `kore-host kore send` must be that
  executable; not a shell, an interpreter, a package runner like `npx` or `uv`, or a launcher like
  `tmux` or `ssh`, which run anything, by its name, its code signature on a Mac, or the same
  bytes as one installed here), or a systemd unit
  (`slack-watch.service`: the sender must run in that unit's own cgroup under your user manager).
  Without `--from`, the card says so: any program running as you can use the pass.
- The service sends with `kore-host kore send --as <name> <chat id> "message" [--now]`, which
  reads the pass from that file and asks the daemon on `agent.sock`. Nothing else goes over
  the network: the box answers it itself, whether or not a Mac is connected.
- It does one thing: a message into a chat, named by its id (never its title), queued until the
  chat's work ends unless `--now`. A closed chat is opened first (2 a minute); an archived one
  isn't. No reads, no modes, no cards, no other commands. A "!" line is refused, as for chats.
  Kore holds 20 of its messages for one chat at most.
- The chat's CLI reads it as "From service <name>: …", and Kore shows the service's tag (a gear
  and its name) from the chat's record of who sent each message, kept on the box and carried to
  the Mac and the phone; never from the text. Another sender's message that starts "From
  service" is refused.
- Each send counts once, sent or refused: 10 a minute per service, 30 for all of them together;
  32 services at most. A try without a good pass counts against the process that tried (10 a
  minute), never against a service. A sender whose parent processes can't be read, or one under a chat's CLI,
  is refused. A Mac's services send only into the Mac's own chats.
- `kore-host revoke <name>` ends it at its next send, from the box's console; `kore-host grants`
  lists it, with the device that allowed it or "ignored". Each send is one journal line
  (`service send`, with the service, the chat, the result and the size); a burst of refusals is
  one line a minute, with how many more.
- What this doesn't stop: a program of your user on the box can read a pass and send with it,
  unless `--from` names the program; and one running that same executable, injecting code into
  it, or moving itself into the unit's cgroup, still can. A program of your user can also delete
  the list of revoked passes, or a pass (the Mac's Services list says "removed" when one goes),
  and edit the box's device book, including the approval key it holds.

## Uninstalling

```sh
~/.local/bin/kore-host uninstall --purge
rm ~/.local/bin/kore-host
```

Linger stays on: turn it off with `loginctl disable-linger` if nothing else needs it. On the
Mac, remove the box's row.

## Security

- The box opens no port. The Mac reaches it only through your SSH login, as you.
- The socket is yours alone (0600 in a 0700 folder), and the daemon checks the peer's uid.
- A grant's secret never leaves the box. `attach` answers the daemon's challenge with an HMAC of
  it, so a connection proves it holds a grant.
- A grant's control bounds what its client can do. Box chats follow Kore's own rules: `!` shell
  lines, Always allow and API keys stay refused, and only a full grant may raise a chat's mode,
  up to Auto.
- `revoke` (or `allow` again) ends that grant's live connection at its next command.
- Arsenal's tool calls that need the Mac go only to a full grant's connection, and each is checked
  on the Mac against that chat's tier there; the box's own are checked on the box. `agent.sock` is yours alone, as `link.sock` is, and a call names its chat
  by a secret that only that chat's running CLI has; it never leaves the box.
