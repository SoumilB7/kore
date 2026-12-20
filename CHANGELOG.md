# Changelog

Notable changes to Kore, newest first. Versions follow [semver](https://semver.org).

## [0.3.15.2] - 2026-12-20

### Fixed
- Box sync stopped at once over Kore's network (the box refused an rsync option).

## [0.3.15.1] - 2026-12-20

### Added
- A box that needs an update has "Update" in its "…" menu in Devices: it installs the latest release, or this Mac's build when that's newer, and the row shows how it's going.

### Fixed
- A box's row in Devices stops saying "needs an update" as soon as the box comes back on the new kore-host, however it was updated.
- A synced box window no longer copies what git ignores: every `.gitignore`, the repo's `.git/info/exclude` and your global excludes, plus node_modules, .venv, venv, __pycache__, .next, dist, build and target unless git tracks files there. Both sides skip the same files and never delete each other's, the file limit counts only what syncs, and "Sync paused · over … files" now names the folder holding most of them.

## [0.3.15] - 2026-12-19

### Added
- Box windows with a synced folder on this Mac have a switch at the top left, "mybox | This Mac", that runs the window on one side at a time. A flip stops everything in the window, copies every chat's conversation and syncs the folder, then hands the window over in one step the box records. Chats carry on in the same conversation on the other side, and a turn cut short by the flip gets "Continue". A flip cut short by a crash or a lost link finishes, or is undone, from where it stopped. Once a window has flipped, only its active side runs chats and terminals.
- Chats in a synced folder are told at start, on this Mac and on the box, that they may be switched between the two often.
- When a side comes back, its catch-up sends chats first and files at half the link's speed, with Pause and Resume.
- Before a flip stops anything, unsaved files are saved on both sides (a file that won't save is named and nothing switches), and both this Mac and the box need 2 GB free. While this Mac holds the window, the folder keeps syncing both ways even with background sync off.
- A flip waits as long as the sync makes progress, and says how many changes are left when it gives up.
- A flip checks each conversation it copies, file by file, before it replaces anything on the other side. A "Continue" it sends goes out once, as the chat whose message started that turn.
- A switch the box was asked to hold, with no Mac coming back for it, ends by itself after 30 minutes.
- While a window runs on the other side, nothing here starts its chats or terminals: phone sends, agents and asks get the same one line as the composer, and a new terminal shows it.
- During a flip, the window's files are read-only, saved again before the flip commits, and a window with an edit that didn't save stays open and says so.
- A flip stuck after the box handed over can be switched back, which undoes it whole.
- A chat stopped while it waited on a question or a plan is asked again on the other side instead of told "Continue". A "Continue" that didn't go through is kept and sent once the chat takes it.
- A flip checks there's room for its chats on the receiving side before it stops anything. It only switches from the folder's own window, and asks you to close windows open inside that folder first.

### Changed
- A table wider than the chat, as it gets after ⌘+, fades at its right edge and shows a scroll bar
  when scrolled, like a code block, so you can tell it scrolls sideways. A pinched chat shows its
  sideways scroll bar while zoomed in.
- Closing a box chat's tab in a local copy only hides it here; switching back no longer closes it on the box.
- Opening the local copy again focuses the one already open instead of starting a second.
- The chat that opened a helper can allow once or deny that helper's cards about deleting or
  overwriting files, and can stop it; no other chat answers those cards. The card's line says who
  answered; the working folder, home and system paths stay yours. Claude and Codex.
- Copying a table keeps its links. Its Copy button and a selection across its cells copy a Markdown
  table (header, separator, links as `[text](url)`, `|` escaped) plus an HTML table with clickable
  links, so Slack, Docs, Sheets, Notes and Mail paste a real table. A whole answer or a selection
  through a table keeps the table's links too. One cell still copies its text.

### Fixed
- ⌘+ and ⌘- keep your place in a chat: the line in the middle of the view stays where it was,
  on Claude and Codex. Before, the text moved 30–100 pt and could land in another message. At the
  end of a chat the end stays in view, as before; pinch zoom is unchanged.
- Scrolling up and then landing at the end by something other than you (a jump or a resize) no
  longer turns following back on, even when the scroll you made wasn't reported in time.
- Resync from a local copy of a box subfolder now flushes the synced folder it belongs to and
  goes through; "Continue on the local copy" shows only when that folder is on this Mac, and a
  folder reached through a symlink is picked up.
- Phone History shows the pins and the amber needs-you point of box chats, and Pin and Unpin
  agree between Home, the window list and History. Box History search matches each word.
- Phone checklists show done (☑) and not done (☐) apart, and TalkBack says which.
- The phone's first update goes on by itself once installs are allowed; a stopped download keeps
  its Install, and an update from a Mac that went away no longer says "Tap to go on".
- The phone asks for notification permission once; a turn that ends while you're in Camera or
  Photos is no longer marked seen.
- Two or more pictures in a box chat's draft are no longer cut to one when the phone opens it.
- Phone: "Earlier conversation" in a long box chat now adds older messages each tap, past 2,000, and stops at the start.
- Updating Kore never leaves you without it: the new copy is made beside the old one and swapped in
  only once complete. Too little free space stops the update before Kore quits, with one line on its
  update cue; a failure after the quit puts the old Kore back and reopens it with the reason there.
- The navigation bench gives its Codex a login of its own, never a link to yours.
- The release gate no longer passes on less than it checked: a rerun that ran or skipped nothing, a
  missing test log, no storylines, storylines that never reported, a selected Android check without
  its tools, or a source copy cut short each count as failures.
- Setting a box up again (or rerunning its install line) no longer leaves its own Kore tailnet refusing to start.
- A box whose restart failed after an update is restarted the next time it's asked, instead of saying it's current on the old version; a restart that couldn't happen says so instead of "Updating…" forever.
- Keeping boxes updated never pushes this Mac's build just because GitHub hasn't answered yet, never starts a Linux build on the Mac by itself, and a box on a pushed build takes the signed release of its version.
- A notebook's Reload now reads the file again and drops your unsaved edits; ⌘S on a notebook
  changed on disk shows the changed notice instead of overwriting it.
- Stop agent control turns Arsenal off on the Mac and its boxes, so services stop sending too;
  the Arsenal button stays (grey) while the Mac has services, so Revoke is one click away. A box
  chat's menu no longer lists the Mac's services.
- Group N Tabs makes the group when the first picked tab is already grouped; chats back from a
  board in a group no longer split the group.
- Moving or cutting a chat whose last row was cut off mid-write no longer always fails.
- Closing a group or a window from the phone, and an agent closing a box window from the Mac,
  keep chats with a card, a draft, files, waiting messages or running commands open, like the Mac.
  A helper alone in its box window can close or archive itself.
- A chat's Stop of another chat ends only its turn: your waiting send and held messages stay, and
  it no longer says "Nothing was running." when they do.
- The resource guard no longer stops a chat's build because the disk is nearly full: a filling disk
  only gets a "running low on disk" line, and a memory stop goes to what grew in memory, not to what
  wrote the most. On a box, the chat hears of a stop once the command has ended. Guard lines in the
  log keep their numbers (margins, growth, what was written), and stall stacks stay readable.
- `kore service allow` on the Mac no longer fails when Touch ID takes more than a few seconds,
  and the phone says a service is allowed only once the box or Mac has kept it.
- A chat asked by another chat replies "Sent." only once its CLI took the message; offline, it
  says it sends when the network is back, and for a box chat whose box can't be reached it says
  so at once and that Kore keeps the message for when the box is back.
- A message resent after a dropped link reaches a box chat once, not twice.
- A Codex turn that fails while it compacts shows as failed, and a background command Kore lost
  sight of shows "ended" until Codex says how it ended, never "exit 0".
- A box sign-in that fails after showing its page ends with its reason instead of waiting.
- A report from a box chat names a chat id the box can read.
- Copying a whole draft in a box chat and pasting it back keeps its box files; Cut clears the
  draft only once the copy is on the clipboard.
- Messages held for a limit reset in a box chat go at the reset even after the chat rested, and
  count as queued on the Mac and phone.
- A message that hasn't reached its CLI when the chat closes, Kore quits or Android ends the phone
  app is kept and sent once the chat is open again; stopped while offline, it goes back to the
  composer. A message kept over a day goes back to the composer instead of being sent late.
- The owner's message into a chat another chat asked no longer hides the report to that chat (it
  says the owner joined), and a turn that failed reports "Failed", not done.
- A board tile's draft is kept like a tab's.
- A box chat's draft of only pictures, and a pasted picture, survive a restart; pressing Return
  right after Done sends the marked-up picture, not the original.
- Opening a large text file (1–2 MB) in a box's explorer no longer disconnects every chat on that
  box: the preview shows the first part, read-only, and any answer too big for the link is refused
  in one line instead of dropping it.
- If Kore's own network helper fails to start at launch, Kore tries again (1, 2, 5, 10, 30 s, or at
  once when a window opens) instead of leaving KoreNet off until a restart.
- After the Mac wakes with a turn running, a chat no longer shows "No response" and Retry while
  its CLI is still retrying: time asleep doesn't count as silence, and the wait follows the CLI's
  own retries. A real stall still shows.
- Retry after a chat paste whose answer was lost no longer makes a second copy of the chat, and it
  no longer puts the old chat back on the clipboard.
- Allowing a new phone removes only the old phone its card names, never another of the same model.
- A box link whose commands stopped answering while bytes still moved shows reconnecting within
  seconds, not minutes, and a network change during the on-screen check gets its retry.
- Pictures, folders, history and usage asked for while the link moves from SSH to KoreNet still
  arrive; jobs and rekeys waiting on the old link end at once instead of hanging.
- A box file's Download shows its progress and done or failed line in the window it was clicked from.
- A failed Codex sub-agent says why; a resumed one that fails no longer shows its old answer.
- Codex errors with JSON anywhere in them read as their message.
- A fresh fork on a box starts with an empty context ring; a woken fork keeps its ring.
- New box… finds a box that uses installed Tailscale.
- Devices no longer says Offline over a working fallback link, and a rename to the box's alias sticks.
- Sync no longer treats a same-size edit made within the same second as unchanged.
- A folder or file list Kore couldn't read pauses sync instead of deleting the files it missed.
- When both sides changed a file, the box's version is kept safely first; a copy that can't be
  kept pauses sync, and a copy never replaces another file on the box.
- A move waits for sync to finish comparing and for a failed round to succeed before it trusts the files.
- The amber needs-you point now also shows on a folded group holding a board, on History rows of
  chats on a board, and for box chats while their link is down (no longer the blue "done" dot).
  A due reminder moves to the other corner instead of covering it.
- A waiting helper's tab says its card is in its chat, and Back to chat finds that chat on a board too.
- Opening a board chat from History shows its tile instead of opening a second copy.
- ⌘P opens recent files from outside the folder, moves through results without ranking them
  again, and a late box answer no longer replaces newer results.
- Folder Info says when it can't read a folder, and "at least" when parts of it can't be read.
- Box windows no longer name shortcuts that don't work there.
- Notebook outputs with only JSON, Vega-Lite or PDF show something, and `\( \)` and `\[ \]` math renders.
- Folding or opening a tab group no longer scrolls the tab strip back to the open tab: the group's
  chip stays where it was and the tabs go on from there.
- A box updates itself only when nothing would be lost: no chat with background commands,
  sub-agents, a card, a plan offer or a held send, and no terminal open on it.
- Keys typed into a box terminal while the box is offline (or too many before the shell opens)
  say "Not sent" under the terminal instead of vanishing.
- Pressing Ctrl-` twice, or closing the window, while a box lists its terminals no longer ends
  them; a ninth terminal never ends one that is running something.
- A box terminal shown twice (a stale copy or a nested window) keeps its output and its end.
- A login whose move back to the Mac never finished is usable on the box again after 10 minutes.
- The move sheet says why a box won't watch the folder instead of waiting forever.
- A reminder set on the Mac fires on the box when its chat moves back there.
- A move whose original changed after it was copied keeps both instead of trashing the newer one,
  and a Replace that can't finish puts the original back.
- A chat that was being moved when kore-host stopped is usable again after it starts; a lost reply
  to the hand-over no longer leaves a chat usable nowhere; "Moving to" names the device.
- "Stop and move" acts only on the chat it was shown for.
- Restored tabs and their drafts stay when a history list is incomplete or the CLI's folder is missing.
- Archiving a working chat asks first, and a failed archive keeps the chat and its draft.
- A board section's Colour and Merge into work from the phone, on Mac and box boards, and the phone shows the section's colour.
- Another chat can no longer set a chat to Full access, or start or reopen one in it, even from a
  chat in Full access: other chats stop at Auto, and a mode set by another chat no longer raises
  the chat's own mode limit.
- "Allow commands in Plan" now allows only commands. File edits, extra permissions, web and MCP
  tools and messages from other sessions show their card, and a command Codex's reviewer stopped
  is never run again without you.
- Revoking an agent's Always rule holds: it stays taken back after many more rules, a revoke that
  can't change the settings file says so, and a rule an agent kept twice is removed like one it
  kept once.
- A message sent by another chat takes the same width as yours; its tag sits beside a short one and above a long one instead of squeezing it into a narrow column.
- A long Codex chat no longer opens blank when Codex is still rebuilding its local history (after an update or on a fresh start): Kore asks for its newest turns again once the chat is back.
- Huge tool outputs read back from a chat's history are kept as their last part, like live output, so a chat with megabytes of tool output stays light.
- A chat whose turn was cut by a closed window or quit, while it worked on another chat's message, continues as that chat's message on resume: same sender tag, and the sender still hears when it ends.
- A tab left at the end comes back at the end with the reply that arrived while it was away.
- A chat that blanks twice while you read mid-chat keeps your place instead of jumping to the end.
- Scrolling right after clicking a rail mark no longer snaps back to the mark.
- A History search row for the chat already in front now jumps to the match at once.
- History search finds words in chats it had dropped from memory, and ignores case beyond
  plain English letters (École, ΣΟΦΙΑ).
- Reopening a box window, or a second view of the same box folder, shows its Git colours again.
- Closing a box file tab while it saves still saves the newest text; a save that fails after the tab closed says so.
- Save no longer overwrites a file that changed elsewhere; the changed bar's Keep Mine still does.
- A plan card on the phone shows the plan, and a stale Approve or Implement tap is refused instead of answering a newer plan.
- Messages queued for a chat now go once its turn ends after Kore stopped a runaway command, also when it stopped one mid-send, and after a turn the CLI started by itself; only your own Stop holds them.
- Stopping a turn no longer restarts the CLI 5 s later under a message that went out after the stop.
- Stop pressed before the turn started keeps queued messages held when that turn starts late.
- A notebook picture output opens and copies as its own type, so a PDF output is saved as .pdf, not .png.
- A box link that closed while it was reading can no longer crash Kore.

## [0.3.14.1] - 2026-12-18

### Fixed
- Kore no longer crashes when macOS reports an impossible memory or disk figure for a process: the
  resource guard skips that reading instead of trapping.

## [0.3.14] - 2026-12-12

### Added
- Arsenal's popup lists the Always rules other chats' agents kept that a chat follows: the line,
  who kept it, at what tier and when, with Revoke. Kore keeps that record beside Claude's
  `.claude/settings.local.json` (in `.claude/kore-agent-rules.json`) without changing the settings;
  Revoke takes the rule out of them when the agent's Always put it there. A box chat's are the
  box's, revoked on the box.
- A box owns its own layout now: its windows, tabs, groups, boards and reminders live on the box,
  and the Mac and the phone show and change them there. The first time a Mac links a box after the
  update, it hands the box its layout (a dry run first, then a commit you can roll back). The Mac
  keeps its old copy for 30 days, then saves a backup and drops it. Needs the box updated.
- A box chat can ask another chat on the same box, and the answer comes back to it, with or
  without the Mac linked. A box chat's waiting, finished and failed states show on the Mac's tabs.

### Changed
- Syncing a folder with a box compares hash trees first and sends only the files that differ.
  Files over 256 MB and folders over 50,000 entries are compared as before.
- A fork or a copy of a chat keeps its context ring, auto-compact limit, model, thinking, and mode,
  on the Mac and on a box.
- Dragging a file or folder under another folder in the explorer moves it again; before, the drop
  did nothing. Rows of a folder opened through a link move too, instead of being copied.
- A report from a box chat reaches the chat that asked for it. If that chat is closed or its
  Arsenal is off, the report waits up to a day and a dot on its tab says so.
- A streaming chat's updates follow the link: up to 30 a second on a good one, 4 on a slow one,
  2 on a flaky one. After a drop, a box sends only what changed since the revision you had.
- A box window no longer runs its on-screen check while the box is already talking.
- Kore wakes less often while idle, and its stall check no longer runs on the main thread. A stall
  after Kore comes forward now records the whole stack, including system frames.
- Arsenal commands work the same on a box as on the Mac: both now share one set, and a box with no
  Mac linked says why when a command needs the Mac.
- Resizing a window is lighter with several chats open: only the chat on screen lays out again
  (about a quarter less work with three tabs), and the History clock no longer redraws the window
  as it moves. Dragging the explorer's edge saves its width once, as you let go; the explorer's
  rows and the box's file tree take right-clicks without a view per row; a tab switch no longer
  rebuilds the menu bar; a compacted chat's earlier messages are read once, not on each switch.
- Moving a box's link from SSH to KoreNet no longer drops it: KoreNet is dialled beside the
  working SSH link and used only once it answers, chats streaming on as they were. If KoreNet
  doesn't answer, SSH carries on untouched and KoreNet is tried again later, a little later each
  time, so the link no longer flips back and forth after a network change. Needs the box updated.
- A box that moves to another tailnet node while Kore is still dialling its old one is dialled
  again at once on the new node, instead of KoreNet waiting 30 s.
- A picture you paste or attach in a chat's composer shows in that chat's composer on your phone
  too, and one you add on the phone shows on the Mac, for the Mac's chats and a box's. Each
  picture crosses the network once (the phone gets a small thumbnail of yours), and removing one
  anywhere removes it everywhere.
- Your phone can raise a chat all the way to Full access (Claude's bypass mode, Codex's Full
  access) with your fingerprint, on the Mac and on a box. Reopening such a chat from the phone
  keeps it in Full access. Arsenal's Device still needs Touch ID on the Mac.
- Your phone lays out a box's windows as the Mac does (moving tabs, groups, boards, reopening a
  closed window) and sets a box chat's reminder, a dot on the chat's row when it comes. While the
  box is out of reach, a message waits for it a day; a layout change or a close is refused at once.
- A box chat's Finished or Failed alert on your phone goes once you've seen the chat on any
  device, and opening it on the phone counts as seen everywhere. A board closes from your phone
  too: long-press its title.
- Your phone uses less data coming back to Kore: it takes the chat you're looking at, and each
  other open chat only when you look at it, with just what changed meanwhile.
- The link to a box and to the phone sends large frames deflated (raw DEFLATE over 2 KB, only
  when smaller): a reconnect's welcome and snapshot and a streaming chat's events cost a fraction
  of the bytes on a slow or flaky network. Both ends say they read it first; a box, Mac or phone
  from before gets plain frames as ever.
- A box keeps its own list of devices. A phone you allowed keeps working there however long your
  Mac is away; it no longer drops to read-only after three days without the Mac. A device
  removed on the box stays out until you allow it again: Devices on the Mac says "removed on
  <box> · Allow again" (Touch ID), or run `kore-host devices allow <code>` on the box. An older
  Mac's push no longer undoes what the box learned about a device, such as a Mac's new key.
- Every later use of an agent's Always rule is checked again: a command it matches that removes or
  overwrites the working folder, a home folder, a system path or a disk, or whose target Kore
  can't read, is asked about again, as is one whose agent's Arsenal tier has dropped since or that
  you took back. Codex's are Kore's: it allows that chat's later card for the line only after the
  same checks.
- An agent's Always allow is kept only for a chat on its own device; across devices it allows once.
- What an agent never allows in another chat's card now covers destruction without `rm`: `rsync
  --delete`, `mv`, `dd` or a redirect onto a disk, `truncate`, `shred` and `git clean` reaching the
  working folder or above, a home folder or a system path, and an interpreter's one-line removal
  (`python3 -c`, `perl -e`, `node -e`, …).
- A box you rename on the Mac goes by that name on your phone too, even while the Mac is away:
  the box keeps the name the Mac sent it.

## [0.3.13] - 2026-12-08

### Added
- Services: a program that isn't a chat (a watcher, a cron job) sends messages into chats with a
  pass of its own, with no chat in the middle: `allow <name> --service [--to <chat id>]
  [--from <program>]`, then `send --as <name> <chat id> "message"`, the same words with `kore` on
  the Mac and `kore-host` on a box. Only your Allow makes or replaces one: a card on the Mac (a
  box's asks your linked Macs and phones), signed with a key that needs you there (Touch ID or the
  Mac's password after Allow, the phone's fingerprint, once a Mac vouched for that phone at Touch
  ID) and checked at every send; a revoked pass never comes back. It sends and nothing else, into its own machine's chats, 10 a minute (30 for all),
  shows the service's tag from Kore's record, and is listed under Services in Arsenal's popup on
  the Mac, with Revoke.
- The phone shows a service's Allow card, from a box or from your Mac (so you can allow a Mac's
  service while away): what it sends into, from what program, where, and whether it replaces one.
  Deny is the default; Allow takes your fingerprint. The first answer on any of your devices wins
  and the others' cards close. Off screen, the phone notifies you.

### Changed
- Update every Mac you use with a box to 0.3.13. A Mac still on 0.3.12 can put back which
  chat opened a box chat after the box cleared it, which gives that chat its reach over it again.
- A chat at any Arsenal Act tier (Window, Workspace, Device) answers any card in a chat it
  reaches, as you would: Allow a command or a file change once, Always allow, approve a plan,
  answer a question, or deny, in a chat it opened too and from any mode. The chat's line says
  who answered ("Allowed by “Kore-main” (10ea5a9b) · Run ls"). Sign-ins, secret questions, an
  `rm` or `find` removal of the working folder, a home folder or a system path (on any card), a
  removal whose target Kore can't read (`$(…)`, an unset variable, `xargs`), and an Always rule
  wider than the one line stay yours. An Always rule kept in a folder marks every Claude chat
  there.
- Arsenal's Stop all, and its switch turned off, reach every box: a box chat with no tab on this
  Mac is turned off too, and a box not linked hears it once it links (even after it moved to
  KoreNet): then every chat there stops but one you turned on again on this Mac since, if Kore
  stayed open in between.
- A box chat closed or archived on the box (or from a phone, or another Mac) closes its tab on
  this Mac too.
- A box's shells run on when Kore quits; opening the terminal in that box window again brings
  them back with their output. A device removed from the box (or paused) has its shells ended
  there at once.
- Boards are for Mac windows for now: a box window's + menu says so.
- A box removed and added again starts clean on this Mac, except a Stop all it's owed: what
  this Mac kept for its chats (reminders, openers, groups, Arsenal tiers, sync toggles) goes with
  it, and moves with it when it moves to KoreNet. The box keeps its own chats' tiers.
- A box chat's Arsenal opens, wakes, forks, archives and puts back the box's own chats, and
  closes the box's windows (Device), on the box itself, with or without a Mac linked: "Kore isn't
  connected" no longer stops a box chat reopening one from its History. Each call is judged by
  that chat's own tier and mode: what it opens starts no freer than it, never above Auto, Arsenal
  off; archived chats are put back first; nothing is closed that would lose work. Every call is
  one line in the box's journal, saying who answered it. A Mac on an older version shows the
  chats a box chat opens at the end of the window, ungrouped.
- Those calls are judged again at the moment they act, not only when asked: a chat lowered,
  closed or archived while the box lists its History opens nothing, and a viewer's and an
  agent's open of one chat at once make one chat. What a box chat opens or forks starts in a mode
  no freer than the caller's exactly (Codex's Read only stays Read only; a sleeping chat planning
  with "Allow commands in Plan" counts as Auto), with its Arsenal off and its opener written in
  the same save, so a restart in between can't bring back its old tier. A send that can't go
  closes again what it opened. A window's close waits for a command running in one of its
  terminals.
- A box chat's tier and opener are kept by the box alone: a Mac shows the box's and says only a
  change made on it, on the version it saw. A message, a reopened tab or an old Mac's memory no
  longer brings back a tier the box lowered (Device's end, Stop all, a phone's, a chat it opened
  with Arsenal off).
- A box chat's message to another box chat carries its sender tag, and the sender hears once the
  work ends, as on the Mac. Its answer comes once the chat took the message.
- A box chat at Device lists every chat on the box. With no Mac linked, a chat name nothing on
  the box matches says so, and a reminder says it needs Kore on the Mac for now. Box chats are
  no longer told they run "on the user's Mac".
- The box's journal line for each call has a request id, the tier it was judged by and which Mac
  answered.
- Arsenal's Device tier sees every chat Kore holds, whatever its folder or Arsenal switch: it
  lists, reads and acts on them all. Below Device, a chat acts only on chats on its own device,
  whether it opened them or not, and another device's windows are listed without their folders.
- A box chat's new chat on the Mac (Device) opens in the Mac window its `folder` names or the
  one its folder syncs with, and the answer says which; otherwise it's refused with the Mac's
  open windows, never put in the front window. Minimised windows are listed, marked so, and
  their chats reached like any.
- A box chat gets Arsenal's Device tier only on the Mac, with Touch ID, and for 24 hours; then
  it's back at Window, its tab and Arsenal's popup saying "Device ended · give again". The box
  ends it at that time itself, by its own clock and across restarts, with or without a Mac
  linked. A phone or a move never gives it. Mac chats' Device is as before.
- A chat whose Arsenal is off says so when another device's chat reads it (at most hourly), and
  closing or archiving it from another device asks you on a card first.
- An open box window is what keeps its link dialling: opening the window (its Welcome, History
  or logins too) or anything that needs the box (a copy, a move, an Arsenal call, a phone's ask)
  dials at once, and a box nothing needs waits quietly, "offline · reconnects when opened" in
  Devices. Opening a window also restarts Kore's network helper if it had stopped.
- The transfer row has its own buttons: Pause, Resume ("try now" while it waits to reconnect)
  and Cancel, which offers Keep partial or Remove partial on the row itself, no popup.
- Copies wait their turn instead of failing: two at a time per box, the rest "Waiting · N copies
  ahead" and starting as slots free, sync rounds and box-to-box sends included. A box restarting
  mid-copy shows "Paused · mybox restarting", then "Resuming", and picks up where it was.
- A device's page on the phone lists only that device's windows and chats: a box window the Mac
  has open shows under the box, never under the Mac.

### Fixed
- When a box comes back online and the Mac's first dial is refused (its side isn't listening yet),
  the Mac tries again within seconds instead of waiting 120 s.
- A link working over SSH no longer flips back to KoreNet on every status read while the box's
  KoreNet node is dead: it waits out the growing hold, and tries count against the redial cap.
- A box window rides out a short Wi-Fi dip: after a network change the Mac asks the box again
  (5, then 10, then 20 s; once while the window is on screen) before dropping the link, instead of
  dropping it after 5 s.
- Reconnecting after the Wi-Fi comes back takes seconds, not minutes: a network change retries
  every few seconds for about a minute instead of one try and a 120 s wait. On Wi-Fi that keeps
  dropping, retries are capped, and a failed move to KoreNet waits longer before the next one
  instead of flipping every 30 s.
- A reconnect sends a few KB instead of about 140 KB: the box sends its CLIs' details and each
  slash-command list once per link, and a returning Mac or phone says which it already holds.
  Sync rounds are compressed.
- The title row's command count and a tab's ">_" mark now agree: a scheduled job no longer counts
  as running. An open tab group keeps its name while there's room.
- Right after signing in to a box's Claude account (by the code or the browser), its row no
  longer shows "Signed out" for a second under "Still the same account.".
- A phone's reopen of a box chat last run at Full access starts it at Auto, and a phone's close
  never loses a draft, a card or waiting messages, forced or not.
- While kore-host runs, `kore-host devices allow` and the other device changes are refused from
  a Kore chat's own commands on the box, and whenever kore-host can't tell or doesn't answer.
  It isn't a wall: with kore-host stopped they go through, and a chat with Full access can
  still reach your files another way.
- A device removed on the box itself (`kore-host devices remove`, say a lost phone while the Mac
  is away) stays removed when your Mac links again, until you allow it again on the Mac; Devices
  on the Mac says "removed on <box>".
- A box chat opened again keeps its place among the open tabs after kore-host restarts.
- Add device stops searching once the phone has joined, and closes by itself.
- kore-host no longer keeps every byte it passes during a copy: a 7.5 GB copy grew it to 1.5 GB
  and the box's memory guard killed it mid-copy. Its children stop when asked, and the service
  stops within 15 s instead of 90.
- `kore pipe` no longer spins a CPU core while a copy waits for room to send.
- A copy's staging on the box outlives a dropped link long enough to be resumed, a resend after
  a drop is answered once, and "Try now" never retries twice.
- Heavy copies no longer make the Mac think the box has gone.
- Transfer rows never draw over each other.
- A phone on a slow mobile link is let in: the box waits 10 s for its hello, and a known device
  reconnecting doesn't use up its tries. One device can hold at most 2 handshakes at once, so it
  can't lock the others out.
- A copy over KoreNet that loses its link says so, never "over SSH".

## [0.3.12] - 2026-12-04

### Added
- Jupyter notebooks, as in VS Code: run cells on a Python kernel through Jupyter's own server,
  with every kind of output (text, tables, pictures, HTML, LaTeX, tracebacks, progress bars), a
  kernel picker that also connects to an existing Jupyter server, and "Cell In[n], line k" links.
  Math is typeset natively. Notebooks on a box open read-only. Kore ends the kernels it started
  when it quits, never yours or a server it joined.
- Queued sending, held by Kore: ⌘↩ queues a message until the chat's work has really ended
  (turn, background commands, cards, compaction); Return still sends now. The queue is kept with
  the chat, so it survives closing the tab, quitting Kore or a CLI restart, and a message the CLI
  dropped is held instead of put back in the composer. Queued rows offer Send now, Edit and
  Delete. Chats choose too: `kore_send` / `kore send` take queue (the default) or now.
- Delete archived chats: Delete on an archived chat, and Delete all, remove the chat's own
  transcript files and Kore's record for good after one confirm that names the space it frees.
  Only you can delete; a chat that's open, working or read by an open fork is kept and named.
- Folder trust: a folder new to Kore asks once, Trust or Restricted. In a restricted folder chats
  still work, but the folder's own Claude and Codex settings and hooks, its git config and its
  Python environments stay off, and notebooks don't run ("This folder is restricted · Trust to
  run"). Folders already in Kore count as trusted.
- Resource guard: when the Mac is minutes from running out of memory, Kore ends only the command
  that is growing, stops that chat's turn and marks its tab ⚠ with one line saying what it
  stopped and why; the chat is told on its next message. Your own Kore terminals are covered;
  Docker containers are only named. A box guards itself the same way through kore-host, and the
  Mac only shows what the box reports. A normal heavy build is never stopped.
- Arsenal can close windows (`kore_close_window`, `kore window close <name|folder>`). At Device
  a chat can close any window, on this Mac or a box. At Window and Workspace it can close a
  window whose tabs it opened, and closing or archiving the last of them takes the window with it.
  A window isn't closed while any chat in it works, a card waits, or a draft, file or terminal
  would be lost, and never the chat's own window or Kore's last.
- Folder Info: right-click a folder for its size on disk, what it holds, its three biggest items and
  its last change, counted as you watch; a box counts its own.
- Find in a chat (⌘F), as in VS Code: matches fill as you type ("3 of 12"), Enter / ⌘G and ⇧⌘G
  go round them, Match Case, Whole Word and Regex (click, or ⌥⌘C / ⌥⌘W / ⌥⌘R), a bad regex said
  as VS Code says it, and ⌘F with text selected fills the bar. It searches the whole conversation:
  folded steps and tool outputs open when a match is in them, and turns no longer in memory are
  searched from the chat's history, off the main thread; going to one loads only its section
  (with a "turns not loaded" row under it) and the chat's end, never the whole chat.
- Hovering a sub-agent's name (its card, the "Worked for" fold, the agent map) says how it
  started: "Fork · knows this chat" or "Fresh · starts from its brief", on Claude and Codex.
- Last work: a folder's right-click menu says which chat last edited a file in it ("Last work —
  MENA Arabic UI · 2h ago"); a click opens that chat. Only an agent's file edits count. Each device
  keeps its own small record; a box answers for its folders.

### Changed
- Arsenal's tiers are now Read, Window, Workspace and Device. Window does everything in its own
  window: opens, forks and starts chats, sends (queued or now), stops, closes, opens from History,
  archives and unarchives; changes other chats' model, effort, mode, compaction and Allow commands
  in Plan; asks and replies between chats in the window; answers cards; fetches from its window's
  folder; shows tabs and arranges them. Workspace does the same in every window, and Device across
  your devices. Every mode rule stays: a chat reaches only chats no freer than itself. Chats keep
  the tier they had, under its new name.
- Each Arsenal tier has its own blue, on the chat's logo, its working spinner and ">_", and the
  Arsenal button: lighter for Read, deeper as a tier reaches further, a royal blue for Device.
- A chat can fold or open any tab group in its window, yours too (`kore_arrange`, `kore group
  fold|open`); renaming, ungrouping or moving your groups still needs your ask.
- Rename fields open with the name selected, so typing replaces it; a file's extension is left out
  of the selection.
- "Allow commands while planning" follows Auto's rails: commands Auto would stop for still raise
  its card ("Plan asks"); the rest run without asking. An Arsenal chat at Auto or above may turn
  it on (`kore_set_plan_allow`, `kore planallow`).
- Links open safely everywhere (chat, Markdown, notebooks, PDFs, HTML): web and mail links open
  as usual, files in the folder open in Kore, and anything else (an app, a script, another
  scheme) asks first and never launches on its own. HTML pages and notebook outputs run scripts
  only after "Run scripts", with no WebRTC; an SVG never runs scripts.
- The Mac asks a box's kore-host for box work (deletes, installs, upgrades, sync deletes) instead
  of running it over ssh; ssh is used only to put kore-host on a box.
- A chat that another chat opened gets one ground rule with each message it's sent: "If anything
  is unclear, or something can't be undone (deleting, overwriting), ask before doing it." It's
  hidden in the transcript, where the message reads as sent.
- A Claude chat that another chat opened asks you before it deletes files or replaces a file
  whole (rm, git clean, find -delete, cp or mv over a file, `>`, tee…), in any mode; in-place edits
  don't ask. This holds for helpers on a box too. The card names what would go, and only you can
  allow it.
  Once you send the chat a message yourself, it's yours and behaves as before.
- After a chat stops on a card, the chat that sent the work is told again once the work really
  ends.
- Claude's Full access is Claude's own bypass mode and switches on at once, mid-turn too, without
  starting Claude again. A box running as root still can't use it, as Claude refuses it there.

### Security
- The Mac's KoreNet identity key lives in the Secure Enclave, so it can't be copied off the Mac,
  and Kore's secrets and tailnet state are kept out of Time Machine. Boxes and the phone take the
  move to the new key once, from the old file key; any later key change needs you on the box
  (`kore-host devices rekey`), and every key change is shown on all your devices: "MacBook's key
  changed at 14:05. If this wasn't you, remove it."
- A box caps every device by kind, whoever added it: another box can only read, a phone read and
  ask, and a Mac added without `--owner` read and ask.
- Removing a device reaches every box, and Devices says "box not told yet" until it does; a lost
  Mac can be removed from your boxes from the phone (fingerprint). A box no Mac has reached for 3
  days lets phones in read-only.
- Claiming a new box needs the 10-digit code `kore-host join` prints, tied to the box's own key;
  Allow cards show a key print and refuse lookalike names; an SSH host key change says first that
  it could be an attack.
- Kore's SSH links never forward your SSH agent or ports; updates install only when signed.
- On a box, kore-host knows which chat calls it from the calling process (no pass in a chat's
  environment), its memory can't be read by other processes, a key replaced over SSH needs a live
  grant and is shown on the box line, and its KoreNet helper is checked before it starts.
- Arsenal's file fetch refuses CLI logins and token files (Claude and Codex credentials, git,
  npm, Docker, cloud and Kubernetes configs).
- The phone hides chats from screenshots and the app switcher by default, and asks "Open <host>?"
  with the link's real host before opening a link.

### Fixed
- kore-host no longer grows without bound while terminals flood a slow connection (it reached
  1.5 GB in a minute; now it stays flat), and a paused terminal resumes as soon as its link drains.
  The Mac's link queues let go of sent bytes the same way.
- Terminals, kernels and helpers Kore starts no longer inherit a chat's agent credentials; only
  that chat's own CLI holds them.
- A chat that keeps working after its report (a background task's own follow-up turn) reports once
  more when that work ends.
- Kore could freeze or quit while switching or closing tabs when a chat following its end kept
  re-measuring a long message (since 0.3.10).
- Git never runs commands from a folder's own git config (fsmonitor, filters, textconv, hooks), on
  the Mac or a box, and a send no longer waits to hash big untracked files.
- Usage bookkeeping no longer stalls the window (it held it for up to minutes with a large week).
- Pictures are decoded only as big as they're shown, so a small file claiming a huge size can't
  exhaust memory; the image viewer opens at once.
- Saving keeps hard links, permissions and symlinks (the link stays, its target changes), keeps a
  UTF-16 file's byte order and follows the file's own line endings.
- Folder watching ignores build output and node_modules unless you're looking at them.
- The tab name's reminder tint has even padding in a narrow window.
- A chat that sent work no longer gets an empty "ended its turn" report when the other chat's turn
  closes with no work done, or just before Kore continues it after a compaction.
- Codex chats' short ids are unique: chats started close together no longer share one, and an
  older id that matches several chats is refused with each one listed.
- A file bigger than its kind allows is never read into memory whole: text over 5 MB opens to its
  "too large" view, and Open Anyway shows up to its first 16 MB, read-only (it stops where binary
  starts, or at a line past 10 KB). Pictures over 64 MB, PDFs over
  256 MB, and attachments past their limits aren't read; a picture over 100 megapixels gets no
  thumbnail. Files are read, and their lines found, off the main thread, so opening, reloading or
  saving one never stalls the window; a pasted screenshot is saved and thumbnailed off it too. A FIFO, device or socket is refused instead of hanging, and a link's size is its
  target's.
- A turn's git snapshot leaves out untracked files over 10 MB, and git's output and file hashes
  are bounded or streamed.
- What lands on this Mac from a box is quarantined (macOS checks it before it opens as an app or a
  script); a copy brings no link leading out of it and no special files; a box reads served files
  without following a link swapped in. The phone decodes thumbnails at their shown size.
- A chat copied or moved from History, with its tab closed, keeps its model, effort and mode.
- KoreNet comes back by itself: when Kore's own tailnet helper stops, Kore starts it again (and a box's
  kore-host its own), with "KoreNet's helper keeps stopping · Restart" in Devices if it can't; a box
  link no longer flips between SSH and KoreNet while KoreNet is down. Before, a stopped helper left
  the phone unable to reach the Mac until Kore was restarted.
- A message queued while Kore compacted a chat could have its turn ended early by Claude's own
  "compaction done" reply; that reply now ends only the compaction.
- A chat compacts early only at the point set on its context dial. Claude's CLI could compact a
  resumed chat at about half its real size (a chat copied to a box compacted at 542k of 967k); its
  own early and idle compaction are now off, Kore counts the real context, and the CLI's own
  compaction is only a backstop at the real limit. A turn that still overflows compacts and goes on
  once. Codex chats get the same pin.

## [0.3.11] - 2026-12-02

### Added
- Arsenal: a chat can archive and unarchive chats (`kore_archive`, `kore_unarchive`, and
  `kore archive [--undo]` in a terminal). At Window it can archive itself and the chats it
  opened. At Workspace it can archive any chat, by id, whose mode is no freer than its own, and a
  chat on another device needs Device. A chat that's working, waiting on a card, or holding an
  unsent draft or unsent files isn't archived.

### Changed
- Reports from other chats are no longer shown as your messages. When a chat finishes the work
  another chat sent it, the report reaches that chat with its next Kore tool answer. Only a chat
  that's idle is woken, by one message, and that message shows as a small line in the transcript,
  not a message box. Reports stay out of the message rail, ↑ recall, the "your message" header,
  rollback points, titles and search. Each says how the work ended: ended its turn (with its last
  line), stopped, waiting on a card, or its CLI ended.
- A report waits until that chat's background work is finished (background commands, sub-agents,
  Codex background terminals). Before, a chat that ended its turn while its tests still ran
  reported done too early, and its real finish was never reported.
- A message another chat sent shows a small tag with that chat's name after its first line, in
  place of the grey "Arsenal · sent by" row. Hovering the tag shows the time, and clicking it shows
  that chat. A sender on another device is named with it ("Kore-main · Mac", "Deploy · mybox"). The
  phone shows the same tags and lines. Senders are kept in Kore's own record, so they survive a
  restart and compaction.
- The reminder control is an hourglass in a square beside the composer, styled like "/". It stays
  level with + and / at any composer height, and in a narrow window it moves inside the composer's
  bottom row. While a reminder waits, the hourglass shows the time left (1h, 10m) in faint red; when
  it's due, a red dot shows on its corner. Its popups open upward.
- Reopening a window after Kore closed with chats still working shows one centred popup listing
  them, each with what it was doing and a tick, with All · None, Not now and Resume. It shows once,
  and replaces the line beside the tabs.

- Closing the tab you're on takes you back to the tab you were on before it, as a browser does:
  open a file from a chat, close it, and you're back in that chat. If that tab has closed or is in
  a folded group, the tab beside it is chosen, as before.

### Removed
- The "Set a timer" button after an answer that estimates how long something will take.

### Fixed
- A CLI whose sign-in lapsed (Codex's refresh token revoked or expired, or Claude's login dropped
  after a failed refresh) shows "Codex is signed out." with Sign in, in the account and usage popups
  and on box chats, instead of the CLI's own sentence. Sign in starts Kore's own sign-in. Other
  account errors show one short line.
- Arsenal box chats: a new box chat's id comes back at once, and its window opens straight away in
  the window's own Space. Box chats can be listed, shown, waited on, read, sent to, stopped and
  closed by id, and their files fetched. A box chat starts with the model, effort and mode asked
  for, within what the asking chat may set, and its cards show in `kore_pending`. Box windows are
  named for the box and folder, and their opening is logged.

## [0.3.10] - 2026-12-01

### Added
- Chat reminders: the clock just left of the composer sets a time to come back to a chat (1 minute
  to 7 days). While it waits, the clock and the tab show the time left (10m, 1h, 3h) in a faint
  red, the tab in place of the Claude or Codex icon, and the chat shows a see-through line, "Back
  to this at 5:30 PM · Clear", that doesn't block anything. When it's due, a red dot shows on the
  tab, the clock and the chat's right side until you clear it. Reminders survive a restart.
- After a chat answers a question about how long something will take, one "Set a timer" button
  sends it your message asking it to set its own reminder.
- Arsenal: a chat can set, list and clear reminders (`kore_remind`, `kore_reminders`,
  `kore_remind_clear`, and `kore remind` in a terminal). Its own reminder works at any Arsenal
  level, Off included. Another chat's needs Workspace, and a chat on another device needs Device
  . One reminder per chat; a reminder you set yourself is never replaced.
- Arsenal: when a chat finishes the turn another chat's message started, and that message was
  the last one sent to it, the chat that sent it is told: done, stopped, waiting on a card, or its
  CLI ended. The sender can turn this off per message.

- Arsenal manages the tabs it opens like its own helpers: a new chat opens beside the chat that
  opened it (several for one task share a group named for it), the user's own tabs and groups stay
  as they are, and a helper's tab is closed once its work is done and read. Its list of chats shows
  which tabs each chat opened; typing in one, or moving it into your own group, makes it yours.
- Rolling a chat back can put the files back too: "Restore files too · N files" lists what changes
  and asks once. Files it replaces go to the Trash, and a file edited since is left alone and
  listed. Copies are kept per chat (at most 50 MB, the last 20 turns) and go when the tab closes.
  Box chats restore on the box.
- Copy and paste a chat: Copy or Cut on a tab's right-click or a History row, then Paste Chat (or
  ⌘V outside a text field) in any window, on this Mac or a box. The phone can do it too: Copy on a
  chat or a History row, Paste chat on a window of any device; the Mac makes the copy. A copy the
  phone asked for starts at Manual at most, with Arsenal and Plan's allow switch off, and stays
  there through restarts and moves until you pick a higher mode on the Mac.
- Resume after a close: chats that were working when Kore quit or crashed are offered once, in
  one quiet line, when their window opens again. Resume sends each picked chat a short note to
  carry on ("Resume with sub-agents" when some were running).
- File copies and sync with a box run over KoreNet with `kore pipe`, so a box needs no SSH for
  them; with Tailscale gone, box SSH and sync follow Kore's tailnet.
- Phone: long-press a chat to Pin it; pins are the phone's own and sit at the top of that
  device's list.
- Arsenal arranges tabs: a chat can group, move, fold, rename and show the tabs in its own window
  (`kore_arrange`, `kore_show_tab`), and its list of chats shows each window's tab order, front
  tab and groups. Your own groups stay unless you asked for the change.
- Arsenal sets a chat's auto-compact point (50 to 90 %, or off), as the context wheel does
  (`kore_set_compact`).
- Box chats add Claude accounts on the box itself, each signed in its own folder there; a box's
  Codex keeps its one login.
- Terminal keys work as in Terminal.app: ⌘←/⌘→ to the line's start and end, ⌘⌫ deletes to the
  line's start, ⌘K clears, ⌥-click moves the cursor on the prompt's line, and ⌥ types what the
  keyboard layout puts on a key. ⌘C copies the selection as shown. Text typed or pasted while a
  shell is still starting waits for its prompt instead of echoing twice. A program in the terminal
  can't read your clipboard.
- Box host keys in Set up: a new key shows its fingerprint with Trust · Copy · Check again; a
  changed key says it could be an attack and offers no Trust; an alias that now points at a new
  address says so.
- Claude: "Reset ↗" in the usage popup and on a session-limit notice opens claude.ai's usage page,
  for accounts on a plan.

### Changed
- KoreNet carries Kore's traffic only. Kore's tailnet helper listens and dials on Kore's port
  alone, the box no longer forwards its tailnet SSH port, and the tailnet extras Kore never used
  are left out of the helper. A phone can't open terminals, pipes, raw chat calls, box updates or
  jobs on another device, so one device can't be used to reach into the others.
- Box setup, updates, agent installs and copies run over KoreNet when the box is linked there, with
  no SSH. A box whose kore-host is too old for a copy says it needs a kore-host update instead of
  falling back to SSH.
- A box's status updates live in every window, not only the one that checked it.
- Arsenal can stop, close and lower the mode of chats that were set to Always allow.
- The usage popup shows only the limits the CLI reports, and a session window that hasn't started
  yet says so instead of showing a stale bar.
- A narrow window's chat name and »N list have the same right-click menu as a tab.
- The message rail stays clear of the text in windows narrower than about 850 pt.
- Kore asks its questions in its own card over the window (unsaved files, closing a busy tab,
  removing things), and hover tips are Kore's own; no more macOS alerts.
- A chat left idle for 10 minutes rests its CLI and gives its memory back; the next message or a
  key typed in its composer starts it again on the same session, transcript kept.
- A box's name is your Devices rename, else the box's own name, never its SSH alias. Its row
  shows the route in use ("· Kore's tailnet", "· Tailscale" or "· SSH (alias)"); the hover shows
  the node and address, and ⋯ can Forget the SSH route.
- Devices has one +: Add a box or Add a phone (which turns KoreNet on first if it's off). Kore's
  tailnet and "Update boxes automatically" sit at the pane's foot.
- The agent map lists one line per agent, with counts of running and done ones, and a failed
  agent says why at its end. Clicking a tab closes the map.
- New tabs open after the front tab's group instead of splitting it; a group stays whole.
- History marks the chat the current tab shows. A usage window not begun yet keeps its row at 0 %,
  "Starts with your next message".
- A background command's output in the terminal is shown whole and only grows, instead of
  redrawing from the top.
- A code block's Copy is always there, faint until you point at the block.
- Phone: question cards show whole, with a scrollbar instead of fades; hold an option to read it
  in full.
- Phone: links stay up for a few minutes while the app is off screen, so coming back is instant.
- Arsenal's list says when a chat can't be driven because it was told Always allow and the caller
  wasn't.

### Fixed
- A phone closing a Mac window closes it. A window with unsaved files or a busy terminal answers
  the phone with why it stayed open, instead of beeping and saying it closed.
- An update to a box running kore-host under systemd restarts it cleanly, and the box's own tailnet
  comes back by itself after it stops.
- A box that comes back online is linked again at once; a box Kore couldn't reach is tried again
  every 2 minutes without its card flickering "Reconnecting".
- Box chats start only in a folder the box serves, say why when they can't, and a refused message
  no longer shows as sent or empties the composer. Arsenal can read box chats.
- A box folder opens without walking all of its files first, and `~` means the box user's home.
- A box with a full disk says "the box's disk is full · nothing changed" instead of a raw error.
- A box job (setup, update, agent install) runs in its own process group, so stopping it stops its
  children too.
- kore-host closes each link it hands over exactly once; a late close could cut a different, live
  link that had reused the same number.
- The usage popup no longer spins forever on an account with no breakdown to show.
- Quoting a selection works after scrolling the chat.
- Rolling back a chat that opened helper chats unlinks the helpers opened in the cut turns, offers
  "N chats it opened are still working · Stop them · Keep", cancels their pending asks, and names
  what the cut turns did that can't be undone ("Still done: 2 commits, 3 messages to other chats").
  Background commands the cut turns started end before the chat starts again.
- The phone shows each Mac window once, in the order they opened, and follows renames, new tabs
  and moved tabs in windows opened after it connected. A phone closing a busy window gets Stop and
  close.
- A box stopped mid-answer (an update's restart) keeps the text it had already streamed.
- A connection that breaks while Kore or kore-host reads it ends the link with a reason instead of
  quitting the app, and a write to a connection the other end just closed no longer can either.
- A device that isn't Kore connecting to a Kore node hears nothing past the first handshake line,
  and every request a device isn't allowed is answered and written to the box's log.
- Past box sessions opened from History show their history at once, not an empty chat until a
  send.
- Arsenal opening a chat, or a box chat landing on this Mac, can no longer come up in a freer
  mode than its history or the chat that asked for it.
- Long chats jump less while you read and while an answer streams, and the message rail lights
  the message you're on after a send.
- A trackpad pinch no longer snaps the page back, and the editor keeps its sideways scroll when
  zoomed.
- Numbered lists that start past 1 ("5.", "6.") stay lists, on the Mac and the phone.
- Panes floating over a narrow window close on a click elsewhere, and their icon's first press
  opens them.
- "Always ask for these in my settings" with an added Claude login writes to the settings that
  login reads, and no longer parts its linked settings file from the main one.
- Right-clicking the empty end of the tab strip opens its menu again.
- A box host key is compared by the key itself, so a reordered or hashed known_hosts no longer
  looks like a new key.
- A dead SSH link to a box ends with a line saying so instead of waiting.
- Checking a box's link keeps its own status line; looking up the machine beside it no longer
  writes over it.
- While Kore asks a question, the window's keys are the question's: arrows, Esc and shortcuts no
  longer move the tabs, lists, picture viewer, agent map or chat card behind it, and Esc over an
  open popup cancels the question. Return held with ⌘, ⇧, ⌥ or ⌃ no longer answers it.
- A question no longer waits unseen in a window that closed; it comes up in the front window, and
  a window put away in the Dock comes back to show it.
- Pasting a cut chat twice quickly moves it once instead of copying it.
- Closing an unsaved tab twice asks once, and quitting asks only about files still unsaved.
- The Welcome window opens with nothing lit from last time.
- A box checking its GitHub sign-in no longer holds up its other work while it waits.
- After a crash, a chat waits for the last Kore's Claude or Codex to end before it starts again on
  the same session, and only while one is still there; Resume no longer waits a fixed time first.
- The first scroll after a jump (End, the message rail, the scroll bar) stays where you scrolled
  instead of snapping back. Loading earlier conversation keeps the message you're reading in place
  however long it takes, and while you scroll on. A long jump that lands on a blank page fills in
  sooner.
- ⌘+ or ⌘- at the end of a chat keeps the end in view, and text can be selected again after a
  blank chat is redrawn.
- In a short chat, VoiceOver finds an answer's rows where they're shown, so its Copy on a code
  block works.
- A box restarting, as an update does, tells the Mac before it goes, and the Mac links again
  on KoreNet within seconds instead of going through SSH for half a minute.
- Upgrading a box onto KoreNet tries once more when the box timed out or the line closed before it
  answered; a box that can't be reached isn't waited on twice.
- Check again on a box that's on KoreNet asks it over KoreNet first, so an SSH address nothing
  answers (an old LAN one) isn't waited on. Host key, Trust and Set up lines still check over SSH.
- Copying part of the composer's text (⌘C, Edit ▸ Copy or right-click Copy) works after the keys
  were elsewhere, such as text selected in the chat: a press in the composer gives it the keys.

## [0.3.9] - 2026-11-24

### Changed
- Kore's own tailnet and your boxes stay connected whatever happens to Tailscale or SSH:
  - a box tells the Mac every node it has, and the Mac tries them all, online ones first;
  - when a box's Tailscale stops, the Mac follows it onto Kore's tailnet in seconds and back
    when Tailscale returns;
  - a link that stops answering is noticed in about 15 s while its window is open, then SSH
    takes over;
  - SSH itself rides Kore's tailnet when Tailscale is gone, so plain SSH, Tailscale IPs,
    MagicDNS, Tailscale SSH, jump hosts and other ports all keep working;
  - "Reconnecting…" says which route it's trying, and stops with "Can't reach <box> · tried the
    tailnet and SSH" instead of spinning.
- Kore's tailnet sign-in shows on the first page (Welcome and the title row) with Sign in right
  there, and the network icon gets a dot while a device needs it. A sign-in that's removed or
  expires says so within seconds.
- Arsenal on shows the chat's logo, spinner and `>_` in Arsenal blue again (not tab corners), in
  History too, closed chats included.

### Fixed
- Setting up a box no longer hangs on boxes where kore-host's start inherited a socket, and
  kore-host keeps running on boxes without systemd linger.
- A box starting before its Tailscale waits for it instead of starting a second node.
- Phone: box chats render Markdown (tables, bold, lists, code, links) and links open on a tap.
- Phone: taking a photo or picking a file no longer drops the link, and the attachment is never
  lost, even if Android closes the app meanwhile.
- Phone: a box that changes tailnets is redialled at once, not after minutes.

## [0.3.8] - 2026-11-23

### Added
- Right-click a Recent folder on the Welcome screen: Remove from Recent (this Mac and boxes).
- `scripts/live-check.sh`: a short look at every screen, the network paths and a box, one line each.

### Changed
- New box… on a box without Tailscale: `kore-host join` prints Kore's tailnet sign-in page and
  waits for it, then the claim code; on the Mac the box's row follows it to "Ready · Kore's
  tailnet: signed in as …", opening the page here if the box asks.
- Kore's own tailnet is the main connection on your Mac and boxes; Tailscale takes over only while
  it runs. Kore's tailnet signs in once (during box setup, or "Sign in to Kore's tailnet" on the
  Mac), then waits stopped while Tailscale runs, so a quit switches with no sign-in. One node each,
  named "<host>-kore".
- Kore's tailnet shows its state everywhere: a box's row, its card and this Mac's row say "signed
  in as …", or "signed out · Sign in" the moment it signs out or its key expires.
- Arsenal on marks the tab with blue corners, like option popups; the logo, spinner and `>_` keep
  their own colours.
- The message rail is 0.3.6's again: a short run of ticks around the message you read, the same
  size in any window, never lighting the last message while you read further up; a tick for
  earlier history lands on that message.
- Copying part of one paragraph, point or cell gives just the text you selected: no list number,
  no `**`, backticks or link address. Across two or more points or blocks it's Markdown. Links copy
  as their text everywhere, tables included.
- A box's Recent lists its folders, one row each, like this Mac's.
- A box's card counts only what Fix does; a newer CLI on the box, skills, MCP servers and default
  models are quiet notes. Downloads time out with one line saying why.

### Fixed
- Files on a box open like files here: spreadsheets, documents, slides, PDFs, video and large
  images preview instead of "This file is binary" (a box needs kore-host 0.3.8). Over 50 MB, the
  tab offers Download. Box images near 1 MB no longer drop the link.
- A message rail click no longer snaps back to the end while an answer streams after a send, and
  a jump to a far message lands on it instead of short of it.
- A box whose Tailscale stops moves to Kore's tailnet instead of waiting.
- After a key change, a box that doesn't know this Mac's new key keeps the link on SSH, takes the
  key there, then moves back to the tailnet, instead of dropping it.
- Tabs, tab groups and some settings weren't saved after Kore was installed or updated (it took
  itself for a dev build); groups on box windows are kept too.
- Adding a box over SSH no longer says "try again" once before it goes through.
- A box's card checks again after an install, and says why it couldn't read a CLI's account.
- The Welcome "+" list no longer flickers or covers "This Mac"; the first Recent row isn't cut off.

## [0.3.7] - 2026-11-22

### Added
- Shift-click selects a run of tabs, Cmd-click picks single ones; right-click groups them ("Group
  N Tabs", "Add N Tabs to Group"), closes them (Cmd-W, Cmd-Shift-T brings all back) or drags them together.
- `kore new --folder <path>` (Arsenal's Device tier) opens a chat in another folder or box folder,
  and `--silent` opens or wakes a chat without moving your focus; the chat picks which from what you asked.
- Chats with Arsenal on show their CLI logo, working spinner and terminal cue in Arsenal's blue.
- Claude chats have Full access, as Codex chats do: edits and every command without asking (Claude's
  bypass permissions). Only you put a chat in it: phones and links stop at Auto, and Arsenal never
  raises a chat past the one asking. Picking it starts Claude again in it, between turns.
- Your Mac (full control of a box) can put box chats in Full access; phones and other chats stop
  at Auto. A box running kore-host as root says Full access can't run there.
- Builds and tests run by chats count as "Kore Dev", not Kore, in Battery and Activity Monitor;
  a dev build of the app is "Kore Dev" with its own settings, chats and keys.

### Changed
- When the installed Tailscale quits or signs out, Kore and kore-host move to their own tailnet
  beside it, and back when it returns; boxes and phones follow without a new Allow.
- Kore makes no Keychain call at all. KoreNet's identity and tailnet keys live in files only you
  can read, in Kore's own support folder; this Mac gets a new identity key, never reading the old one. Boxes
  set up over SSH take the new key by themselves; phones show "Key changed · Pair again" and
  pair again through Add device.
- A Claude API key typed in Kore goes to a file only you can read, which Claude's helper prints. A key saved by
  an older Kore asks once: "Enter your API key again: Kore no longer uses the Keychain".
- Claude logins aren't copied between devices any more: "Sign in on mybox" runs Claude's own
  sign-in on the box, its page opened here; "Sign in here" brings a moved one back the same
  way. Nothing is logged out. Codex logins move as before.
- Update a box before its Mac: a box on 0.3.6 can't take the Mac's new key; its row says "update
  kore-host on <box>". A box claimed over the tailnet with no SSH says what to run there.
- Kore's own tailnet needs signing in again after the key change (its old state can't be opened);
  the Devices line says so, and the old node stays in the Tailscale admin console until removed.
- "Sign in on mybox" signs in to an account of its own on the box, never the box's main login.
- Full access is never remembered as the default mode for new chats; Auto and the rest still are.
- Auto no longer holds a chat on Kore's own list: Claude's own check decides; if a chat stops because a command was refused, a card offers Run once / Always allow.

### Fixed
- The message rail maps the whole chat: its ticks follow where each message is, so the right
  side no longer jumps or bunches while you scroll a long chat.
- A fork is named "<chat> (fork)", then "(fork 2)", "(fork 3)"…, and keeps that name.
- A phone whose Mac moved between Tailscale and Kore's own tailnet dials the node that's online,
  not "Asleep".
- Set up on a box again no longer locks its Mac out: the box keeps the grant tied to that Mac, and
  takes the Mac's new key on a grant issued again.
- A phone whose Mac's key changed shows "Key changed · Pair again" instead of retrying forever.
- Two Kore processes making a key at once agree on one; a secrets file others can read names its fix.
- `/rename <name>` is in Claude chats' command menu on the Mac, a box and the phone, and renames
  the chat in Kore and Claude together, without waking a sleeping box chat.
- Auto asks you before more of what it shouldn't run alone: removals of the working folder or a
  parent, removals by path, `env`, `xargs`, `find -delete`, subshells and `sh -c`, downloads into a
  shell by any route, and removals of files Kore can't see (from `$(…)`). Those used to end as an
  "Auto stopped" card with only OK; now you get Run once. Always allow keeps the exact line for
  sudo, shells and interpreters, never `sudo bash *`.
- A chat can't allow commands in a chat it started. Chats made from the phone or by another chat
  never start in Full access, and a Full access chat moved to a box runs there in Auto.
- Picking a lower mode while Full access restarts Claude sticks, and the pill shows the real mode.
- Box chats: a rollback from the Mac no longer loses a message the phone sent at that moment; a
  message held during a rollback isn't shown twice; a rename while the CLI sleeps isn't undone
  when it starts; settings changed on a chat this Mac holds wait for it.
- A turn that ended before the chat showed anything no longer crashes Kore or kore-host.
- Phone: a failed send keeps your text and files (uploads again when they expired); selecting text
  while output streams holds still; a timed-out action is never sent later; the folder browser
  retries; "Not connected" before the first welcome.
- The table Copy button sits beside the table's corner, never over a cell; a tab's "Stop turn?"
  shows at once and Stop works on the first click; an empty `/rename` leaves "/rename " to finish.
- "/" commands: `/config` and `/heapdump` refused from the phone and boxes; Codex `/plan` from the
  link checked like the plan switch; typed `/model`, `/effort`, `/fast` move Kore's pickers; `/clear`
  starts a fresh chat on Claude's new session; Codex gains `/review`, `/init`, `/goal clear`; commands
  that don't work in Kore are no longer listed; the phone sends Codex skills as `$name`.
- Usage bars show "outside Kore" only when the plan rose with no Kore request from that login on
  this Mac, a box or a paired Mac.
- A chat in a window you can't see no longer draws while it streams: several streaming chats cost
  about twice one, not nine times.

## [0.3.6] - 2026-11-21

### Added
- Tables get a Copy button in their corner while you hover; it copies what selecting the table
  copies, and takes no room.

### Fixed
- Switching tabs no longer redraws every chat kept open in the background; switches are a
  little faster.
- Always allow works in box chats: the rule lands in the box project's settings and the box
  stops asking for that kind of command. Not for removals of the folder, home or system paths.

## [0.3.5] - 2026-11-21

### Added
- Arsenal has a Device tier: a chat can fetch files from another of your devices.
- A box answers its own chats' Arsenal calls, without the Mac; the tier is kept on both sides.
- Phone: create a folder on a box from New → Window, open History from +, upload files to box
  chats, and see their images, diffs and earlier messages.
- Phone: select part of a message, answer, code block or table cell; Message… opens the menu.
- ⌘+ and ⌘− scale the whole window, file explorer included.
- `kore send` reaches a closed chat in its folder: it reopens the chat, then sends.
- Arsenal can answer another chat's Auto asks card: Run once or Always allow, from a chat at Auto
  with Workspace or above. Removing the working folder, a home or system path stays yours.

### Changed
- Allowing a command on the phone is a plain tap; the fingerprint is only for raising a mode
  or an Arsenal tier.
- Older releases stay on GitHub when a new one is published.
- The same action has the same words on the Mac, the box and the phone.
- Copies, moves and forks keep the chat's settings: model, effort, mode, fast, plan, auto-compact
  point, login and Arsenal tier; a move takes the draft too.

### Fixed
- Auto asks far less often. A script a chat only writes (heredoc text) no longer counts, and a
  removal whose path the same command sets, or that sits under `$HOME` or `$TMPDIR`, is judged as
  the path it is. Your home folder, system paths and unknown variables still ask.
- Queued messages are sent in the order you queued them.
- `/rename` renames the chat in Kore too, on every device, and a chat never shows an empty title.
- A rollback reaches every device showing the chat, and a moved or copied chat resumes from it.
- "On mybox" shows only for a login Kore actually moved there.
- Box chats show the context meter, copied ones too.
- Box chats keep model, effort, mode, plan and fast mode in step on every device, through
  restarts; queued messages come back to you when a box chat closes or the box restarts, and
  stale cards clear.
- Slash commands work in a box chat whose CLI is asleep.
- Box cards follow Auto's asks as the Mac's do.
- The phone follows new output to the end, with ↓ New when you've scrolled up.
- The phone shows the reason when something is refused, and no Group or Board in box windows.

## [0.3.4] - 2026-11-20

### Changed
- Always allow on an Auto asks card keeps the kind of command (`sudo apt install …`) in the
  project's `.claude/settings.local.json`, and Auto stops asking about it in every chat there.
  Removing the working folder, home or system folders is never covered.

### Fixed
- Kore no longer asks for your login keychain password over and over. It reads a Claude login
  from the Keychain only when you click Move, Move back or Keep; usage and switching go through
  Claude as before. Seeing the same login on two devices now goes by its account, not its token.
- A question with one answer holds one pick: choosing an option after Other clears Other, and
  Other's words are sent only when Other is the pick. On the phone too.

## [0.3.3] - 2026-11-19

### Added
- Auto asks before a risky command (rm -r/-f on a variable, home or system path, sudo, Keychain
  reads, curl into a shell): Run once, Deny, Always allow this command, or Always ask for these in
  your settings. Only you can run it; a chat can only deny. Removals Auto never runs say why.
- A message another chat sent that Claude held shows as a card: Let it in or Deny.
- Move a Codex login between your Mac and a box, and move logins between two Macs once they pair
  with an Allow card.
- Phone: account usage per login (5 h and week) on each device and in a chat's sheet.
- Phone: close windows and tabs, open a chat from History in this window, tap an image to see it,
  pick several photos at once, and see a chat's current step while it works.
- A chat running only a background command shows `>_` in its CLI's colour.
- Box chats get the `kore` command, and can ask a Mac chat a question.

### Fixed
- A box listens for your phone after a reboot, without waiting on Tailscale.
- Box chats' Kore tools answer as a Mac chat's do: same waits, same errors.
- Copy, Fork and Revert work while zoomed in, and a code block's Copy stays in view.
- A tab comes back where you left it; a window resize keeps your place.
- The message ticks stay put as the box you type in grows.
- Tab names keep at least four characters before the overflow menu takes over.
- Rolling back keeps the context meter.
- Chats you can't see do far less work while they stream.
- A phone reconnecting to a box gets its welcome before anything else.

## [0.3.2] - 2026-11-17

### Added
- Move a Claude login between your Mac and a box from the account popup: ⋯ › Move to the box, and
  Move back here. A login is moved, never copied: the box checks the file it got, and only then
  is the Mac's copy deleted. Nothing is run on a login while two copies exist.
- The same login on your Mac and a box shows an amber point, with Keep here or Keep on the box.
  The copy that refreshed last is kept.
- Arsenal: at Workspace, a chat can ask another chat a question and get its reply, or fetch a
  file from it, without you in between. Asks and fetches are rate-limited, and secret files are
  refused.
- Phone: a new look across every screen, with landscape and accessibility support. A chat's background
  agents and commands show as symbols on its row.

### Fixed
- Box chats get Kore's tools whatever their Arsenal tier. The tools act once Arsenal is on.
- The message ticks on a chat's right edge light the message you're reading, in chats full of
  messages from other chats and after a compaction.
- Box links and terminals no longer mix up connections after one closes, and a closing link's
  goodbye reaches a client that's still sending.
- Phone: leaving KoreNet is logged, and its tailnet sign-in is kept across updates.

## [0.3.1] - 2026-11-17

### Fixed
- Phone: no more crash right after connecting, when the new chat sheet opened.
- Phone: a permission card shows the command it asks to run.
- Chats open at their end, and nothing is clipped on the left.
- The install line runs on the Mac's built-in bash again. 0.3.0's stopped at "unbound variable".
- Phone: the bar's buttons sit on the bar row, not under the title.

### Added
- Phone: type by voice, and paste files into a message.
- Phone: send while a chat is working; the message waits in line, and the Mac holds it while the
  chat compacts.
- Phone: Revert to here, and tables that fit the screen without cutting a word.
- Phone: close a box window.
- Phone logs, kept for a day: Kore on the Mac gets them with Get logs, and `kore-host devices logs`
  does the same on a box.
- Arsenal: `kore_close` closes a chat by its id, and refuses while closing it would lose work.

### Changed
- Phone: lighter on battery and data. The tailnet carries less, and drafts reach the Mac every 2 s.

## [0.3.0] - 2026-11-15

### Added
- Boxes: Claude and Codex chats on a Linux server or another Mac, with kore-host. A box window
  has the box's files, terminals, git and Arsenal, and its folders sync two ways with a Mac folder.
- KoreNet: your Mac, your boxes and your phone on one private tailnet. A new device waits on an
  Allow card, and the network icon lists them all.
- Kore for Android: your Mac's and boxes' chats on your phone over KoreNet. Approvals and
  questions wait for you there too.
- Arsenal: a chat can open, message, fork and wait on other Kore chats, up to the tier you allow.
- Copy, cut and paste chats and files across windows and boxes. A transfer bar shows each one and
  can cancel it.
- Roll a chat back to any message, in place.
- Signed releases: every file a release carries is in a SHA256SUMS signed with Kore's release key,
  and the installers and updates check it. Boxes keep themselves on the latest release unless you
  turn off Keep boxes updated.

### Changed
- Chats out of sight keep only their newest turns in memory; transcripts scroll and resize
  lighter.
- Usage shows this Mac and your boxes in one line.
- ⌘Q takes two presses or a hold.

## [0.2.3] - 2026-11-01

### Added
- Tab groups: hold a tab over another to group them; each group has a name, a colour and a
  chip that folds it. Close or ungroup a whole group from its menu.
- Remote control: "/" → Remote control turns on the claude or codex CLI's own remote control
  for a chat, with a Remote chip while it's on. It ends on an account switch.
- File tree: ⌘- and ⇧-click multi-select; cut, copy, paste and duplicate; undo and redo for
  file changes; Open in Terminal; Find in Folder; the open file is revealed in the tree.
- A usage mark from 80% of a plan limit, stepping every 5%, that can be dismissed until the
  next step or reset.
- Click a command's box to scroll and select its full input and output.
- A local link that lets an app you allow, once per run, follow and act on your chats.

### Changed
- Plain URLs in replies are links.
- A window follows its folder when the folder is renamed, and offers Locate… if it's gone.
- A sub-agent tab's prompt scrolls with its timeline and folds when long.
- Live agents get distinct shapes; usage rows name the folder a chat belongs to.

## [0.1.1] - 2026-10-25

### Fixed
- In full screen, the tab bar moves down with the title bar when it slides in at the top, so
  tabs stay visible and clickable. Window chrome is checked again after entering or leaving
  full screen and when a display changes.

## [0.1.0] - 2026-10-25

First release.

### Chats
- Claude and Codex chats in tabs, one window per folder; a folder's tabs reopen as they were left.
- The history clock lists every chat the CLIs have for a folder, with search, rename and archive.
- Streaming answers, thinking, tool calls with diffs, and a per-turn summary of changed files.
- Approvals, questions, plan mode and plan approval, in each CLI's own wording.
- Modes, models, effort and fast mode; slash commands.
- Queued messages while a turn runs, retry for failed turns, fork from any message, compaction.
- Unsent drafts and attachments survive closing a tab or quitting; ⇧⌘T reopens closed tabs.
- Continue a chat in the other CLI: Claude to Codex and Codex to Claude.

### Agents and commands
- A live map of sub-agents, with each agent's own transcript.
- Background commands with their output; send a long command to the background, or stop it.

### Files
- Explorer with git status, drag-to-move, and quick open (⌘P) with go to line (⌃G).
- Editor with syntax colour, find, folding, change bars, and autosave that respects edits made
  elsewhere.
- Viewers for Markdown, JSON, CSV/TSV, notebooks, Mermaid, PDF, images, audio/video and hex.
- Folder-wide text search (⇧⌘F).

### Workspace
- Boards: chats, files and terminals split side by side in one window.
- Built-in terminal (⌃\`).
- Accounts: sign in, sign out and switch accounts for both CLIs.
- Usage: plan limits and reset times, read without spending a turn.
- Attachments by paste, drop or `+`, with an image editor for markup.
- Install a missing `claude` or `codex` CLI from a new tab.
- Stay-awake while chats work; a notice when the network drops.
- The `kore` command: `kore <folder>` opens a folder, `kore setup` installs missing CLIs.
