# Link 1.4 to 1.12: the box (`kore-host`)

A box is a headless machine running `kore-host`: the Mac reaches it with
`ssh <box> ~/.local/bin/kore-host attach --as <grant>`. Everything in link 1.0–1.3 holds unless this page says
otherwise. All additions are optional fields or new command types, so a 1.3 peer ignores them.

## Grants

- `kore-host allow <name> [--control watch|act|full]` writes
  `${XDG_STATE_HOME:-~/.local/state}/kore-host/grants/<name>.json` (folder 0700, file 0600):
  `{"v":1,"name","socket","secret":"<base64, 32 bytes>","control","created":<unix s>}`.
  On macOS the folder is `~/Library/Application Support/kore-host/grants/` unless `XDG_STATE_HOME` is set.
- `revoke <name>` deletes it. The daemon reads a connection's grant again on each command: once
  the file is gone or holds a new secret (`allow` again), the connection ends with `bye auth`; a
  lowered `--control` holds from the next command.
  `grants` lists names and control, never secrets.
- Control: `watch` reads only (every `cmd` is `denied.control`); `act` sends, stops, answers,
  sets mode, plan, model, makes chats and adds folders; `full` adds the `account.*` commands.

## Socket and handshake

- `$XDG_RUNTIME_DIR/kore-host/link.sock` (folder 0700, socket 0600; `/run/user/<uid>` when
  `XDG_RUNTIME_DIR` isn't set), listening while the daemon runs. One daemon per folder: it holds
  `run.lock` there, and a second `run` exits without touching the socket. The peer's uid must be
  the host's. Several grants may be connected at once. A newer proven connection for a grant
  already connected takes over: the older one gets `bye replaced` (a link that died while the Mac
  slept never locks it out). A client told `replaced` doesn't dial again.
- Writes to a client never block the daemon: each connection queues what its peer hasn't read,
  and one more than 8 MiB behind is closed (a 1.5 follower catches up by `seq` when it's back; a
  `tx` client gets a fresh page).
- Framing, `challenge` and `hello` are as in link 1.0, with `hello.grant: "<name>"`. The proof is
  `HMAC-SHA256(grant secret, "kore-link/1|" + nonce)`. Unknown grant or bad proof: `bye auth`.
- `attach --as <name>` reads the grant, passes frames between stdin/stdout and the socket, and
  fills in `grant` and `proof` on the client's first `hello` (send it with `"proof": ""`).
- `attach` exits 3 when no daemon listens, 4 when there's no such grant, 5 when there's no
  runtime folder, 2 on bad arguments; over ssh, 255 is ssh's own failure and 126/127 the shell's
  (kore-host can't run there, or isn't there).
- `welcome`: `proto {1,11}`, `host {name, koreVersion (kore-host's version), kind: "box"}`,
  `policy {sendMaxLevel: 4, control: "full"|"standard"}` (`full` for a full grant),
  `caps ["tx","attn","commands","control","box"]`, plus `"stream"` and `"live"` (a follow's catch-up marks its end) for a full grant (1.5), `"move"`
  for a full grant (1.10) and
  `"history"` for an act or full grant (1.9). For a
  full grant each of `providers[]` carries `calls`: the `chat.call` types the box takes for that
  CLI. Then `snapshot` and an empty `attn.state`.
- There is no link ping: the Mac's `ssh` notices a dead link itself (`-o ServerAliveInterval=15
  -o ServerAliveCountMax=2`), so the box never wakes to answer one.

## State

- Windows are the box's folders: `{id: "w_<hash of path>", name, path ("~/…"), tabs, activeTabId}`.
  Tabs are the folder's chats, `{id: "t_<chatId>", kind: "chat", title, chatId}`.
- `ChatMeta` as in link 1.0, with no `rescue` or `arsenal`. A chat's meta goes out only when it changed.
  A chat whose mode isn't one its CLI lists counts as Danger. `state` is `needsYou`, `working` or `idle`.
- With a `full` grant, `ChatMeta.controls` as in link 1.2: `{modelId, effort, fast, fastOffered,
  planAllow, contextPct, autoCompactAt, compacting, remote}`, plus two 1.4 fields,
  `contextUsed` (tokens in context) and `contextWindow` (what they're measured against), both
  absent until the CLI says. `contextPct` is `contextUsed * 100 / contextWindow`, at most 100.
  While a chat's CLI is stopped, its controls are as the live chat last had them (kept in its
  `meta.json`), with `compacting: false`; a chat that never ran has the `modelId` and `effort`
  it will start on. `act` and `watch` grants get no `controls`.
- 0.3.5: the box keeps a chat's model, effort, mode, Codex's Plan switch, fast mode and Allow
  commands in Plan with it, set from any client or while its CLI is stopped, and its next CLI
  starts on them. The chat's meta goes out whenever one changes, so a Mac's tab and a phone show
  what another client set (the claude CLI says no event for a model or an effort change). A model
  change that leaves the effort one the model doesn't offer takes the nearest level below, on the
  box too. A mode or Plan set while the CLI is stopped starts no CLI. A rename while it's stopped
  reaches the CLI's session once it next starts. An account switch is said whether or not the
  chat's CLI runs.
- With a `full` grant, the `snapshot` carries `clis: [{provider, models: [{id, name, efforts,
  fast, auto}], effortScale}]` (no `account`): each CLI's models as the box's own CLI listed
  them, `effortScale` every effort its models offer, lowest first. Only CLIs that have listed
  are there; with none, `clis` is absent. A new list goes to full grants as a `delta` with
  `clis` (the whole array) and nothing else.
- The lists come only from a CLI already running: the list its session starts with, and a turn's
  end asking it again (the claude CLI's `list_models` control request, the codex CLI's `model/list`) at most
  once per 10 minutes per CLI. No CLI starts for a list and nothing polls. The last lists are
  kept in `${XDG_STATE_HOME:-~/.local/state}/kore-host/models.json` (0600), so a connection
  gets them in its snapshot before any CLI runs.
- Cards: a plan card's `plan` is absent; the plan's markdown is in `body` (4 KiB cut,
  `card.more` for the rest). The digest is as in link 1.0.

## Transcripts

- As in link 1.0, with no rendering on the box: answers, plans and summaries carry `text`, never `doc`.
  The client renders markdown.
- `tx.open` never starts a CLI; it answers from the chat's log at once, a restarted box included.
- When a chat's CLI resumes (its first send after a restart or an idle stop), the log keeps what
  it had and goes on from there: the history the CLI reads in is neither sent again nor cut to
  the CLI's page of it. A rollback or a corrected history replaces the log (`tx.reset`, then a
  page with new ids). Streaming text goes to the log once it's done; a torn last line is skipped
  on reading. A page's frame stays under 900 KiB: fewer of the newest entries when they don't fit.
- `entry.more` reads from the live chat only; for a chat whose CLI is stopped it answers
  `result {id, ok: false, code: "gone.chat"}`.
- No `tx.earlier`, `diff.get` or `blob.get` on the box; `history.*` from 1.9 (below). A `tx` client's `chat.send`
  with `blobs` is `invalid`; a 1.5 full grant uploads with `blob.put.*` (see Calls below).

## Commands (1.4 additions)

| `type` | fields | |
|---|---|---|
| `chat.new` | `folder, provider, modelId?, mode?, level?, title?, sessionId?, entryId?` | `folder` (an absolute path the box serves) in place of `windowId`; `windowId` still works. Result: `chatId`, `windowId`. 1.5: `mode` and `level` (effort) to start on, and a fork's start (`sessionId` and the message `entryId`). A `mode` above Manual (`act`) or above Auto (`full`), or one the CLI doesn't list, is `denied.raiseMode`. A fork may also say its original's `settings` (`ChatSettings`, below "How a paste goes"); an Arsenal tier, a login or `planAllow: true` in them needs a full grant (`denied.control`). |
| `chat.close` | `chatId` | The tab closed: the chat leaves the box's windows (`delta` with `removed`) and its CLI ends. Its record and logs stay on disk, marked closed. 1.5 clients close through `chat.call close`. |
| `chat.setModel` | `chatId, modelId` | Also for an `act` grant. A chat whose CLI isn't running starts on that model. The model must be one the box's CLI listed (or, before any list, a plain id of letters, digits and `._:[]-`, at most 128); `invalid` otherwise. |
| `chat.setEffort` | `chatId, level` | Also for an `act` grant. A running CLI switches; a stopped one starts on it. `invalid` when the chat's models offer no such level. |
| `chat.setFast` | `chatId, on` | Also for an `act` grant. A running CLI that has said fast mode switches it, `invalid` when its model has none; a stopped one keeps it and starts on it (`invalid` when the CLI listed its model without fast mode). |
| `chat.setPlanAllow` | `chatId, on` | Allow commands in Plan, kept by the box with the chat: its chat answers each permission while planning, and `controls.planAllow` says it to every client. Off for an `act` grant; on for `full` only. |
| `chat.setMode`, `chat.setPlan`, `chat.planReady`, `chat.answer approvePlanAcceptEdits` | as in link 1.0 | A `full` grant is full control, which may raise a chat's mode up to Auto (Auto, Approve for me, leaving plan, approving with auto-accept edits), the same rule as the Mac's link under full control (1.2). Full access (Claude's and Codex's) is refused to every client but a Mac with full control (`fullAccess`) and, since 0.3.14 (D13), a phone's `raise` its fingerprint signed; unknown modes stay refused; `watch` and `act` stay lower-only (`denied.raiseMode`). A phone's `raise` to `arsenal.device` is refused: Device is given at a Mac, with Touch ID. Under full control `ChatMeta.allowedModeIds` lists every mode up to Auto, and a plan card's `approvePlanAcceptEdits` isn't marked `refused`. Always allow and `!` lines stay refused. |
| `folders.list` | | Result: `folders: [{windowId, path, missing?}]`; `missing: true` for a served folder that isn't there any more. |
| `folder.add` | `path` | An existing folder, by absolute path or under `~` (the box's home); it's added to `config.json`. Result: `folders`, and (0.3.5) `windowId`, its window. `gone.folder` otherwise. An act grant (a phone's Open here) adds only an absolute folder inside the home with no hidden name on the way, its links resolved inside the home (`denied.path` otherwise); each add is journalled `audit folder add device=… control=… path=… ok=…`. |
| `account.refresh` | `provider, chatId?, login?` | Result `message`: "Signed in as …" / "… isn't signed in.". With `chatId` (or `login`), Claude's status in that chat's (or that) account's folder. |
| `account.list` | `provider, chatId?, folder?` | Claude only. Result `accounts: [{id, email?, organization?, plan?, signedIn?}]`: the default (`id: "main"`, `~/.claude`) and each folder of the box's `~/.config/claude-accounts` by name, each read with `claude auth status` there when asked (a list read in the last 30 s is answered as it is); `signedIn` absent when it couldn't be read. `login`: the account `chatId` runs on; `folderLogin`: the one new chats in `folder` (or the chat's) start on. |
| `account.switch` | `provider, login, chatId?, folder?` | Claude only. The chat runs on `login` from now on (its work stops, its CLI starts again on its session with `CLAUDE_CONFIG_DIR` at that account's folder), and its folder's new chats start on it; with `folder` alone, only the folder's default. `gone.login` for an account that isn't there. |
| `account.usage` | `provider, login?` | With `login`: result `reading`, that account's plan and limits (Claude's: `get_usage` on a message-less `claude -p` there; Codex's one login, `main`: `account/rateLimits/read` on a short-lived `codex app-server`); a full grant's. Without `login` (1.14, any grant that acts, a phone): result `ok`, and each of the CLI's logins not read in the last minute is read, one at a time; what they say comes in `clis[].usage`. |
| `account.signIn` | `provider, method?` | Result `message`: the page to open (and `code …` for a device code), space-separated. When the sign-in ends: `result {id: "<id>:done", ok, message}`. |
| `account.submit` | `provider, serial, input` | The code from the page. |
| `account.cancel` | `provider` | |
| `account.signOut` | `provider` | Always `invalid`: Kore never signs anyone out on a box (a CLI's sign-out ends the login on every machine that holds it). |
| `auth.gh` | | `gh auth login --web` on the box. Result: `url` and `authCode` (the one-time code to type at `url`; `code` stays the error field). When it ends: `result {id: "<id>:done", ok}`, `gh auth setup-git` run, and a `delta` with `ghSignedIn`. |

Every control command goes through the box's rule table (`LinkPolicy.checkBox`); all other
1.2/1.3 commands are `invalid` on the box. `account.*` and `auth.gh` need a `full` grant, but
`account.usage` without a login.

1.14: `clis[]` (act and full grants) carries `usage` per CLI: each login (`login`, `"main"` first,
then each account folder), its `email` always masked (`ku••••@••il.com`), `active` (the default),
its `plan` ("Max", "Pro") and `limits`: `{kind: "5h"|"7d", used, resetsAt?}`, whole percent and ms.
They are what the box hears (a turn's windows, a read), pushed as a `delta` when they change and
only to a client on screen. A Claude chat's `controls.login` names the account it runs on.
`account.signIn` takes only the box's no-browser flows, and uses them without `method`: Codex's
device code (`chatgptDeviceCode`: open `url`, type the code) and Claude's page (`claudeai`: open
the page, then send the code it shows with `account.submit`). No message carries a key.

Answering a plan card into the chat's own mode, or "Implement this plan?" through `chat.answer`,
leaves plan: it follows `chat.planReady`'s rule (only where tools still ask, or up to Auto with
full control).

## Two-way sync

A Mac folder can have a copy on the box that the Mac keeps in sync both ways while that copy's
window is open. The Mac moves the files with rsync over SSH; the box only says what changed.

| `type` | fields | |
|---|---|---|
| `sync.watch` | `folder` | An absolute folder the box serves (or one inside it); `act` or `full` grant; at most 4 per connection (`busy` past that). Result: `ok`. Then the folder's whole list follows as `sync.changed` with `all: true` (in pieces of at most 2000, `more: true` on all but the last, each sent once the socket has drained), then its changes while this connection lasts. Sent again, it lists again. |
| `sync.unwatch` | `folder` | Ends that watch. A connection's watches also end with it. |

`sync.changed {folder, paths: [{p, s, m} | {p, gone: true}], all?, more?, watching?, limit?, folders?, missing?, capped?}`
goes from the box unasked. `p` is the path from `folder`, `s` the size in bytes, `m` the mtime in
whole seconds; a folder that went is one `gone` entry. Changes are gathered for 300 ms and sent
as one message.

- Left out on both ends: `.git/`, `.build/`, `node_modules/`, `.DS_Store`, and what each folder's
  `.gitignore` names. Only regular files are listed.
- Linux watches with inotify, one watch per folder. When the folder has more folders than half of
  `fs.inotify.max_user_watches`, the box doesn't watch it: the whole list carries
  `watching: false`, `limit` and `folders` (counted up to half the limit plus one), and the Mac
  sends `sync.watch` again when it wants a fresh list (its window comes forward, a turn ends).
  Nothing polls.
- macOS (tests) watches with FSEvents.
- The list is built in one walk off the daemon's main thread. A folder that isn't there sends one
  `all` with `missing: true` and no paths; one with more than 200,000 files sends `capped: 200000`
  and no paths. Neither is an empty list.
- Nothing is listed or watched through a symlink: links are skipped at every level.
- The Mac checks every `p` before using it: relative, no empty, `.` or `..` part, no control
  character, and no symlinked folder on its own side. Anything else is dropped. It never deletes in
  bulk on its own: a missing or empty side, or a round that would delete more than half of what
  was agreed (10 files or more), waits for the user.

## GitHub

`ghSignedIn` (whether `gh auth status` succeeds for github.com) is in `welcome.host` and in the
`snapshot` (beside `windows` and `chats`). It's read off the daemon's main thread on a connect (at
most once a minute) and after `auth.gh`, never polled; a change goes out as a `delta`.

## CLIs

- A box chat's CLI starts with one paragraph saying it runs on the box through kore-host, seen as
  a tab in Kore on the Mac, and that Kore's tools are available when the user turns Arsenal on for
  the chat. It has no `kore` helper on its PATH; while Arsenal is on, it has the `kore_app` MCP
  server (1.6, below).

- A chat's CLI starts on its first send (or, 1.5, the first time a full grant follows a chat with
  nothing in its event log) and stops after 10 minutes with nothing to do: no turn, queue, card,
  live background command or armed scheduled job. The next send resumes the session. At most 3
  run at once: a send past that stops the least recently used idle one, else answers `busy`.
- kore-host keeps none of the Mac app's bookkeeping (its logs, usage index, plan snapshots,
  sessions list).

## Link 1.5: box parity

A full grant drives a box's chat as the Mac's own `Chat` drives a local CLI: every `ChatBackend`
call crosses as one `chat.call`, and the backend's own `ChatEvent`s come back as `chat.events`,
so the Mac's chat, transcript and stores take them as a local chat's. `watch` and `act` grants
keep the `tx.*` projection above. Policy stays on the box, in `LinkPolicy`.

### Events

- `chat.follow {chatId, after?, log?}`: send this chat's events after seq `after` of log `log`.
  The box answers with `chat.events`. A client that names no log, another log, or a seq outside
  what the box keeps (snapshot required) gets the whole kept log, its first frame marked `reset`:
  what it held is replaced. With the `live` cap, the catch-up's last frame (empty when nothing
  was new) is marked `live: true`: what came up to it is the chat's past, which Kore takes as one
  history (with its own copy, shown first), and only what follows is live. A turn the past leaves
  open goes on live from its start only if the chat's meta says `running`; else it ends there.
  Kore keeps the copies of the last 10 chats closed on it, so a reopen catches up only what's new.
  `chat.unfollow {chatId}` stops them. An unknown chat: `result
  {id: "chat.follow:<chatId>", ok: false, code: "gone.chat"}`.
- `chat.events {chatId, log, reset?, live?, items: [{s, e?, open?, close?, by?}]}`: `s` is the item's
  seq, rising by one per item within a log. `e` is one `ChatEvent`; a history (`replayed`,
  `historyReplaced`) is sent piece by piece, `open: "replayed"|"historyReplaced"`, its events,
  then `close: true`. `by` names the grant whose own `chat.call` made a row (a message's
  `userMessage`/`messageQueued`, an answered card's `approvalWithdrawn`); that client already
  shows it. Frames stay under 512 KiB; a catch-up goes a part at a time as the socket drains, and
  an event too large for a frame has its long text cut.
- `requestUsage {id, at, model?, agent?, input, output, cacheRead, cacheWrite5m, cacheWrite1h}`:
  one model request's tokens, as the CLI reported it live. The Mac weighs each as its own usage
  index does and keeps it (`usage/forwarded.json`, a week, once per chat and request id), so
  Kore's share of the plan's limits counts the box's chats as Kore's; the chat doesn't show it.
  The box keeps no usage record of its own.
- Events are the backend's own, sent once, unrendered. Streamed text, tool output and command
  output arriving together go as one event, at most 30 times a second per chat; nothing else
  waits. No timer runs while a chat is quiet.
- The log is `chats/<id>/events.jsonl` (0600): a header `{"log": <id>}`, then one item per line.
  It starts at the chat's first history or first event. A CLI resumed after an idle stop replays
  its session, and the box doesn't send or keep that again; the log starts again (a new id, a
  `reset` to followers) only when a rollback cuts the history (whichever client asked: a Mac's
  `rollback` call or a phone's `chat.rollback`) or a resumed history finds the log
  past 16 MiB. A box that stopped mid-turn ends the turn in the log (`turnFinished`,
  `interrupted`) when it next reads it, and a CLI stopped mid-turn does the same; the commands
  still running in either end with it (`commandEnded`, `ended`).
- 0.3.5: what the box's own chat says, not its CLI, goes in the log too: a queued message dropped
  as the CLI starts again (an account switch), the turn it ends, a compaction it stops, a
  permission it answers by Allow commands in Plan (`approvalWithdrawn`). A CLI that ends for more
  than an idle rest (a close, a cut, a move, the box stopping) and a box that stopped without
  ending it (read again as it starts) close the rest: each queued message `queuedMessage
  dropped`, then `exited`, on which a client drops every card and a plan's offer. A message a
  full grant's call sent comes back to that Mac's composer from the drop; any other (a phone's)
  goes back in the chat's draft (`setDraft`), ahead of what's there.

### Calls

- `chat.call {id, chatId, command}`, full grants only (`denied.control` otherwise). `id` is the
  client's own; the box keeps each grant's last 64 answers per chat and answers a repeat with the
  first answer without running it again, so a call sent again after a dropped link runs once.
- `command` is `{"type": <call>, …fields}`, one per `ChatBackend` call: `send {text, files:
  [{blob, name, kind}], queued?, id?}`, `interrupt`, `respond {approval, decision}`, `setMode
  {id}`, `setPlanMode {on}`, `setModel {id}`, `setEffort {level}`, `setFastMode {on}`, `rename
  {title}`, `stopAgent {id}`, `stopCommand {id}`, `backgroundCommand {id}`, `commandOutput {id}`,
  `watchCommands {on}`, `agentHistory {id}`, `fork {message?, text}`, `forkAtEnd`, `rollback
  {message?, text}`, `earlier {turns?}`, `earlierMessages`, `unloadPoint {message?, text}`,
  `unloaded {earlier}`, `compact {instructions}`, `usage`, `useReset {credit?, attempt}`,
  `setRemoteControl {on}`, `relaunch {reason}`, `listModels`, `setPlanAllow {on}` (0.3.5,
  listed in `calls` when the box keeps it), `close` (the tab closed, as
  `chat.close`), and `keepRow {text, id}` (a typed /compact's row, which the CLI isn't sent: the
  box's chat and log keep it; only a /compact row is taken). A type the box doesn't know reads as unknown and is refused `invalid`.
- 0.3.14 (F14): the box keeps a call's id far longer than its answer (4096 per chat). A repeat
  whose answer was let go is answered `gone.answer` and never runs again. A chat the box never had
  is `unknown.ref`: the Mac asks once more after the box's next `snapshot` or `delta`, and that
  answer stands. One it closed or let go is `gone.chat`, which is final. Commands with a `chatId`
  and `chat.follow` answer the same way.
- The answer is a `result {id, ok, code?, message?, value?}`. `value` holds the call's one return:
  `bool` (send: a turn is under way), `text`, `events` and `more` (agent history, earlier pages,
  rollback), `forkFrom`/`forkAt` (a fork's start; none for a fresh chat), `messages`,
  `unloadEarlier`, `models`, `reading` (usage), `outcome` (a reset).
- The box runs each on the chat's real backend, and keeps its own chat in step where it holds
  state: a message goes through its chat (its row, its queue), an answer through its approvals, a
  mode, model or effort into its controls and record, a rollback into its history.
- Files: the client uploads each with `blob.put.*` (1.1, full grants) and names its blob in
  `send.files`; the box saves it under `state/uploads/<blob>/` and the CLI gets that path.
  Uploads older than a day go when the daemon starts and before each new one, and together they
  take at most 200 MiB (the oldest go first).
- Policy, one exhaustive rule per call (`LinkPolicy.check(ChatCommand)`): `send` as `chat.send`
  (no `!` lines, the chat's own `/` commands only); `setMode` and `setPlanMode` off up to Auto;
  `respond` never Always allow, never a sign-in card, and approving a plan into the chat's own
  mode only as leaving plan allows; `setRemoteControl` is refused (turned on on the box itself),
  and so it isn't in `providers[].calls`.

### Wire forms

`ChatEvent`, `ChatCommand` and the enums inside them are written as `{"type": <tag>, <field>:
…}` with every tag and key spelled out (`ChatEvent+Coding.swift`), so a renamed Swift case never
changes the wire. An event this side can't read is skipped; one inside a history leaves the rest.
`Tests/Fixtures/stream/v1` holds every case's form.

## Link 1.6: Arsenal on a box

A box chat's agent uses Kore's `kore_app` tools on the Mac, as a Mac chat's does, under the tier
and limits the Mac holds for that chat. All of it is additive: a 1.5 peer ignores the new fields
and never sees the new messages.

### The tier

- `chat.call` with a `send` carries `arsenal`: the chat's tier on the Mac (`watch`, `own` or
  `drive`; absent for off), and `note`: the line the Mac owes the agent when the tier changed
  since it was last told (`Kore note: Arsenal is now …`). The box takes a `note` only in that
  form, at most 400 characters, and gives it to the CLI before the message.
- `chat.follow` carries `arsenal` too: a chat whose CLI starts for that follow starts with it.
- While the tier isn't off, kore-host starts the chat's CLI with the `kore_app` MCP server,
  `kore-host mcp`, and instructions saying what its tools do; claude's are allowed without asking
  (`--allowedTools`), and codex's run without an approval (`default_tools_approval_mode`). A
  message whose tier turns the server on or off finds the CLI idle and starts it again (the
  session resumes); a CLI at work keeps what it has until a message finds it idle.
- The tier decides nothing on the box: it says only whether the server is there.

### Calls

- `kore-host mcp` lists the same tools and schemas as the Mac's `kore mcp`, and `kore_new_chat`
  takes `place`: `box` (the default: the same box and folder) or `mac` (Device only: the open Mac
  window `folder` names, else the one of the Mac folder this one syncs with, else refused with
  the Mac's open windows; never the front window, a path in the message or a look-alike folder
  name). Without `place`, with `folder` (Device) the box
  answers itself for a folder it serves, and passes any other to the Mac; `silent` leaves the tab
  in front where it is.
- Its environment holds `KORE_AGENT_CHAT` (the box chat's id), `KORE_AGENT_PASS` (a secret made
  for that CLI's run) and `KORE_AGENT_SOCKET` (`$XDG_RUNTIME_DIR/kore-host/agent.sock`, 0600 in
  the runtime folder). Each call is one connection there: one frame
  `{"t": "agent.ask", chatId, pass, tool, args}` (framed as the link is), answered with one
  `{"t": "agent.result", ok, code?, text}`. A pass that isn't the one that chat's running CLI was
  given is refused there, and goes nowhere.
- `agent.call {id, chatId, tool, args}`, box to client, full grants only: kore-host passes the
  call to the full grant that follows the chat, else the last full grant to connect. With none,
  the answer is "Kore isn't connected to <box> right now"; a link that ends, or no answer in as
  long as a chat on the Mac waits for that command (`AgentTools.answerWait`: 10 s, a send 60 s,
  a fork 75 s, an open 30 s, a fetch or a reply 120 s, a wait its `timeout` + 15 s) and 20 s for the link,
  ends the call so too ("Kore didn't answer in time.", as `kore mcp` says it).
- `agent.result {id, ok, code?, text}`, client to box: `text` is what the agent reads, the
  command's data as JSON or why not. `code` is the agent channel's (`denied`, `tier`, `limit`,
  `no_chat`, …). The box takes an answer only from the connection the call went to.
- The Mac answers a call only for its own tab of that chat on that box (`no_chat` otherwise), and
  only at that chat's tier: off is `denied`, a tool above it is `tier`. Its limits are that
  chat's, counted with everything else it does: 30 commands a minute, 10 messages a minute, 10 new
  chats an hour and 6 of them open, wherever they opened; 4 calls in flight at once, as a Mac
  chat's process holds 4 connections.
- Chat to chat goes both ways alike: a box chat's `kore_ask` reaches a Mac chat as a Mac chat's
  reaches a box chat's (both at Workspace, by id, one hop, 20 an hour). Only files across
  devices need more: `kore_fetch` from another device (box to Mac, Mac to box, box to box) needs
  Device (`device`); below it, "Not fetched: a file on another device needs Arsenal's Device
  tier". A box whose welcome lacks the `arsenalDevice` cap is told `drive` for it.
- `kore_send` (`kore send <chat> "message" [--folder F]`) reaches a chat that isn't open too. An
  open chat is named as before (title, short id, or `.`), or by its CLI session id; one no open
  chat matches is looked for in History (the caller's window's, or `folder`'s): its History id
  (`kore history`), the start of it (6 or more), or its title. Found, it opens as `kore_open_chat`
  opens it (in a box window on the box, through the Mac's box window), then takes the message:
  the same tier (Workspace), the same limits (a new chat, and a message), its mode capped at
  the caller's, its Arsenal off. A title several past chats share is refused with their ids, and
  nothing opens. A past chat in another folder isn't opened: opened, its Arsenal is off, so the
  caller couldn't reach it. The answer waits for the chat's CLI to take the message: one that
  doesn't start says why, and the message is back in the chat's composer. Sends that come while
  the chat opens go after the first, in order. With `folder`, a box answers for its own folder's
  open chats; anything else (another folder, a chat to wake) goes to the Mac.
- `kore` in a box chat's shell: kore-host keeps a link named `kore` to itself in
  `$XDG_RUNTIME_DIR/kore-host/bin/` and puts that folder at the front of each chat CLI's PATH
  (`kore-host kore …` is the same). It runs the Mac `kore`'s chat commands (`ls`, `show`, `log`,
  `pending`, `history`, Own's and Drive's, `whoami`, `caps`, `mcp`), each one tool call on
  `agent.sock` as `kore-host mcp` makes it, with the same tiers, words and exit codes (5 refused,
  2 usage, 1 failed). `kore new --place mac` opens on the Mac. Not on a box: `kore log -f` (the
  tools are one call each), and the Mac's own `kore`, `kore <folder>`, `setup`, `update`, `logs`.


### A helper's opener

A chat an Arsenal chat opened (a helper, until the owner takes it over) asks the owner before it
deletes files or replaces one whole, whatever its mode: Kore's hook rides its Claude CLI
(`kore-host hook pretool --guard-files`; the older `--guard-deletes` is still taken in 0.3.12),
and the card says in one line what would go, for the owner alone to allow. The
box keeps who opened it, so the guard holds while no Mac follows the chat and after kore-host
starts again. All of it is additive, and a client sends it only to a box that lists `setOpener`.

- `chat.call` `setOpener {opener?}`, a full grant's: `opener` is `{by, turn?}`, the opening chat's
  id (a plain id) and the turn it opened it in (one line, at most 256 bytes); absent: the owner
  took it over. Said when it changes; the running CLI's guard follows at once.
- `chat.new`'s `settings.opener`: a helper made from a Mac is guarded from its first command. A
  copy, a move or a fork doesn't carry it.
- A chat the box's own Arsenal opens has the opening box chat as its opener.
- `ChatMeta.opener`: the box's. A Mac takes it for its tab (another client's change, a box chat's
  own helper); a Mac whose tab has one the box doesn't (a chat from before) says its own.

### Agents' Always rules (0.3.14)

An Always allow a box chat's agent gives in another box chat's card is recorded on the box: who
kept it, at what Arsenal tier, when (`AgentRules`). Claude's record is beside the folder's
`.claude/settings.local.json`, in `.claude/kore-agent-rules.json`; Codex's is in kore-host's state,
for that chat, and the box answers that chat's later cards for the line itself. Every later match
is checked again (Claude's by `kore-host hook pretool --agent-rules <folder>`): a critical
removal, a write or removal at a critical path, a target Kore can't read, a rule taken back, or one
whose agent's tier dropped since, asks the owner again. An agent's Always is kept only for a chat
on its own device. Additive; a client sends the call only to a box that lists `revokeAgentRule`.

- `ChatMeta.agentRules`: `[{rule, by, tier, at, lapsed?}]`, the rules the chat follows, none taken
  back; absent: none. The Mac's Arsenal popup lists them.
- `chat.call` `revokeAgentRule {rule}`, a full grant's: takes it back. Claude's settings lose the
  rule's `Bash(…)` entry when the agent's Always put it there; the record keeps it as taken back.

## Link 1.7: a box's files

The Mac's box window shows the box folder's files, and its Welcome browses the box for a folder
to open. Three read-mostly commands, full grants only (`denied.control` otherwise), each checked
by `LinkPolicy.checkBox` and answered off the daemon's main thread. A 1.6 box answers them
`invalid`; the Mac says the box needs an update.

| `type` | fields | |
|---|---|---|
| `fs.list` | `path?, hidden?` | A folder's entries: `{name, kind: "dir"\|"file"\|"link", size? (files), dir? (a link to a folder)}`, folders first, then by name; dotfiles only with `hidden: true`. At most 5,000 (`more: true` past that). No `path`: the box's home. Result: `path` (normalised), `entries`, `more?`. |
| `fs.read` | `path, max?` | A file in a served folder, at most `max` bytes (2 MiB, and never more). Result: `kind` (`text`, `image` or `binary`), `size`, and `text` (UTF-8; a character cut at the end is dropped) or `data` (an image's bytes in base64; none for an image past `max`), `truncated: true` when it was cut. A binary file carries neither. |
| `fs.mkdir` | `path` | One new folder whose parent may be listed (the browser's New Folder). Result: `path`. |

Where a path may lead:

- Every `path` is absolute, with no NUL or newline, at most 4096 bytes. `.` and `..` are resolved
  before any check, so a path can't climb out of where it starts.
- `fs.list` and `fs.mkdir`: inside the box user's home, or inside a folder the box serves (one
  added on purpose with `folder.add`, wherever it is). Anything else, `/` included, is
  `denied.path`: the browser starts at the home and goes outside it only through a served folder.
  A path typed in the browser still opens (`folder.add`) without being listed.
- `fs.read`: inside a served folder only.
- An act grant (0.3.5, a phone's folder browser in its ＋ sheet) may `fs.list` and `fs.mkdir`
  too, inside the box user's home only (never a served folder outside it) and never through a
  hidden name (`.ssh`, `.config`: `denied.path`; `hidden: true` likewise). Its `fs.list` carries
  subfolders only (no files; a link only when it leads to a folder inside the home). Each folder
  it makes is journalled `audit mkdir device=… path=… ok=…`. Anything else stays `denied.control`.
  A Mac never answers these for a phone: a new folder on the Mac is opened on the Mac itself.
- Links are listed as `link` and never followed out: the path's real place (its links
  resolved) has to stay inside the home or served folder it's under, else `denied.path`. A link
  that stays inside is read as what it leads to.
- A path that isn't there is `gone.file`; a file where a folder is wanted (or the reverse) is
  `invalid`.

The Mac asks only while a window or the browser shows the files: a box window lists the
folders open in its explorer, and lists them again when a turn in that window ends. The box
watches nothing for it and nothing polls.

Also 1.7: `account.refresh`'s result and a sign-in's `<id>:done`, when `signedIn: true`, carry
`account: {email?, plan?, organization?, method, changeable, methodID?, platform?}` (who the
CLI there is signed in as, never a token), so a box chat's Account popup reads as a local one's.

## Link 1.8: a box's files edited

The Mac's box window edits the box folder's files as its Files explorer edits a Mac folder's.
Full grants only, each checked by `LinkPolicy.checkBox`, done off the daemon's main thread, and
answered with a `result` like 1.7's. All of it goes over the one link (no other ssh). `fs.read`'s
result also carries `mtime` (whole ms) from 1.8, and `fs.read` takes `base {size, mtime}`: when
the file is still that, the result is `unchanged: true` with nothing else.

| `type` | fields | |
|---|---|---|
| `fs.write` | `path, text \| data \| blob, base?` | Writes the file whole: a temp file beside it, then a rename, keeping its permissions. `text` (UTF-8, at most 160 KiB inline), `data` (base64) or `blob` (an upload, `blob.put.*`, 12 MB at most). `base {size, mtime}` is what the client last read: when the file isn't that any more (or is gone), `conflict`, with its `size` and `mtime` now, and nothing is written. Result: `size`, `mtime`. |
| `fs.create` | `path, dir?` | A new empty file, or a folder. `invalid` when the name is taken. |
| `fs.rename` | `from, to` | Renames or moves within the served folders; nothing is replaced, a folder never goes inside itself, and a served folder itself stays. |
| `fs.delete` | `path` | Moves the entry to the box's trash: `~/.local/share/Trash/files` with its `info/<name>.trashinfo` (freedesktop; `$XDG_DATA_HOME` moves it), or `~/.Trash` on a Mac box. A taken name gets `.2`, `.3`…. It's never removed: when it can't be moved there (another disk), `denied.path` and nothing changes. |
| `fs.search` | `root, query, mode?, max?` | `mode: "name"` (the default): files whose path holds the query's letters in order, the name holding it whole first. `"text"`: lines holding it, any case, fixed string, at most 20 a file, files up to 1 MB. Uses `rg` when the box has it, else a walk that skips `.git/`, `.build/`, `node_modules/` and what `.gitignore` names. At most `max` hits (200 by default, 1000 at most) and 3 seconds; `more: true` when it stopped. Text hits go as they're found, 100 at a time, in `fs.hits {id, hits}` (`id` the command's); the result carries the rest. A client's next `fs.search` stops the one before (and `rg` with it), as does the link ending. Result: `hits [{path, line?, text?}]`. |
| `fs.watch` | `folders` | Watches exactly these folders (at most 64, each by itself, not its tree) for this connection; an empty list ends it. Result: `watching` (false when the box can't watch them all). Then `fs.changed {folders, names?}` comes unasked, gathered for 300 ms, while the connection lasts: the folders, and in each the changed entries' names (a folder said without names, past 200 in a burst, is read whole). Never a listing. |

Where they may lead: inside a served folder only (the home alone isn't enough). The entry's
folder is resolved and has to stay inside its served folder; the entry itself is never
followed: a link is renamed or trashed as itself, and written through only when it leads to a
file inside. A served folder can't be renamed or trashed.

Linux watches with inotify, a Mac box with FSEvents; nothing polls and nothing runs between
changes. The Mac sends the folders open in a box window's explorer, and sends them again as
folders open and close (and an empty list when the window closes); without a watch it lists them
again when a turn ends. It lists a folder when it's opened, keeps each listing, and lists it
again only on its `fs.changed`; it reads an open file again only when a change names it, with
the stamp it holds. It writes a file only when it's saved (by hand or Auto Save), whole.

## Link 1.8: terminals and git on a box

A box window's terminal panel runs its shells on the box, and its explorer, editor and diffs read
the box's git. Full grants only: anything else is `denied.control`. The welcome's `caps` say
`pty` and `git` to a full grant; a client sends none of these to a box that doesn't. Each message
is its own type (`t`), not a `cmd`, so a key crosses as one small frame with no answer; each is
checked by `LinkPolicy.checkBox` against the grant as its file says now, then where its path leads.
Everything rides the one link: no other connection, process or timer on the Mac.

### Terminals

| `t` | fields | |
|---|---|---|
| `pty.open` | `id, cwd, cols, rows, shell?` | A login shell in `cwd` (a served folder or one inside it), `cols` x `rows` (1 to 4000). `shell`: an absolute path `/etc/shells` lists; absent, the box user's own (else bash, else sh). Result: `ptyId`, `shell` (its name, "bash"). |
| `pty.attach` | `id, ptyId, after?, cols?, rows?` | This link shows the pty again (after a drop). Result: `ptyId`, `shell`, `exited?` (its code when the shell ended meanwhile); `gone: true` when the box has no such pty for this grant. Then its output from byte `after`. |
| `pty.input` | `ptyId, data` | Keys and pastes, base64, at most 64 KiB a frame. No answer. |
| `pty.resize` | `ptyId, cols, rows` | The view's new size (`TIOCSWINSZ`). No answer. |
| `pty.close` | `ptyId` | The tab closed: SIGHUP to the shell's group, SIGKILL 3 s later if it's still there. No answer. |
| `pty.list` | `id` | Cap `ptyList`. This grant's live ptys no link shows (left by a Kore that quit or started again), oldest left first. Result: `ptys: [{ptyId, cwd, shell, left}]` (`left`: since when, ms). Attach to one with `pty.attach`. |

Box to client:

- `pty.output {ptyId, seq, data, reset?}`: what the shell wrote, base64, at most 96 KiB a frame.
  `seq` is how many bytes it wrote before these, so each frame starts where the last ended.
  `reset: true`: the client clears the screen, then shows these (the start of what the box kept).
- `pty.exit {ptyId, code}`: the shell ended; `code` is its exit status, or 128 + the signal.
- `pty.state {ptyId, busy}`: the shell runs a job in its foreground (the terminal's foreground
  process group isn't the shell's), said when that changes: sampled as output goes and once a
  command's output settles, never on a timer. While it's true, closing the tab or quitting Kore
  asks first, as for a shell on the Mac.

How output goes:

- The first output after a quiet spell goes at once (a key's echo waits for nothing); more within
  the same 1/60 s goes as one frame at its end. A quiet shell sends nothing.
- The pty is read only while the link keeps up: when the connection's queue passes 256 KiB, or a
  frame's worth waits, the box stops reading until it drains, so a flood waits in the shell
  rather than in memory.
- The box keeps the last 256 KiB each shell wrote. A pty belongs to its grant, not the link: when
  the link drops it runs on, read into that scrollback. `pty.attach` with `after` the client's
  position sends what it missed; with no `after`, or one older than what was kept, it sends the
  scrollback with `reset`. A shell that ended while no client showed it is kept until one
  attaches, which gets its last output and `pty.exit`.
- A client's `bye` (its last box window closed, or Kore quit) leaves the ptys it shows as a drop
  does: they run on, wait for a client (`pty.list`, `pty.attach`), and end after 24 hours with
  none. A box from before `ptyList` ended them. A Mac closes the shells it means to end one by one
  (`pty.close`): a tab or a window closed; Kore quitting keeps them. A device removed from the
  box's book, or paused, has its ptys closed at once, shown or not; a book the box can't read
  closes none.
- A grant holds 8 live ptys. Opening a ninth closes the one no client has shown longest, else it
  is `busy`. A pty no client has shown for 24 hours is closed (one timer, armed only while it
  is detached).
- The shell's environment is the daemon's less the service's own and a CLI session's variables,
  with `TERM=xterm-256color`, `COLORTERM=truecolor`, `SHELL`, `PWD`, and `LANG=C.UTF-8` when no
  locale is set. A command entered in a terminal (a line ended with Return), once its output has
  settled for 0.4 s, counts as a change for git below.

Where `cwd` may lead: absolute, normalised before any check, inside a served folder, and its real
place (links resolved) still inside it: else `denied.path`. A `ptyId` of another grant is `gone`.

### Files by path

A box chat's message may name a file already on the box: `chat.call`'s `send` file
`{blob: "", name, kind, path}` (a row dragged from the box window's explorer to the composer).
Nothing is uploaded; the CLI gets the file where it is. `path` has to be in a served folder, its
real place too, else the call is `denied.path`.

### Git

Read-only: no commit, push, checkout or staging (a local window offers none either). The box
runs git with `--no-optional-locks` and `GIT_OPTIONAL_LOCKS=0`, so it never takes the index lock
a chat's own git needs, and with no pager or prompt.

| `t` | fields | |
|---|---|---|
| `git.status` | `id, root, watch?` | The states under `root` (a served folder or one inside it). Result: `root`, `states`. `watch: true`: the box also pushes `git.changed` while the link lasts; `watch: false` ends it. |
| `git.unwatch` | `root` | No more `git.changed` for `root`. No answer. |
| `git.diff` | `id, root, path?, staged?` | `git diff --relative -M` under `root` (paths relative to it), of one `path` in it or all; `staged`: the index against HEAD. Result: `diff` (unified, no colour), `truncated?` past 768 KiB. |
| `git.lineChanges` | `id, path` | A file's text at HEAD, for its editor's change bars. Result: `base`, absent for a file HEAD doesn't have (no bars), `truncated` past 768 KiB. The client diffs its own text against it, so the bars follow typing with no further asks. |

`states` is `{full?, set?, gone?, none?, more?}`: `set` maps paths relative to `root` (a whole
untracked or ignored folder's ending in `/`) to one letter: `m` modified, `a` added, `r` renamed,
`d` deleted, `u` untracked, `i` ignored, `c` conflicted; `gone` lists paths now clean. The first
answer on a link is the whole map (`full: true`); every later answer and push carries only what
changed since what this link was sent (an empty `states` when nothing did). `none: true`: not a
git work tree, or git can't run there. `more: true`: cut at 20,000 paths.

How status runs:

- One `git status --porcelain=v2 -z --ignored --untracked-files=normal` per root, read once into
  the map. The box keeps the last map per root and runs git again only after a change, one run
  at a time per root; asks meanwhile share it.
- Changes it hears of: a chat's turn ending in that folder, a command run in a terminal there
  (above), a file written over the link, and, while a client watches, the repository's own folder
  (its index or HEAD moving: a commit, a stage, a checkout; inotify on Linux, FSEvents on a Mac
  box; lock files ignored). A change settles 0.4 s, then one status runs if a client watches the
  root and each watcher is pushed what changed for it; with no watcher, the next ask runs it.
  Nothing polls.
- `git.diff` and `git.lineChanges` run on demand, one at a time per root.

Where paths may lead: `root` and `path` absolute, inside a served folder, their real place still
inside it, else `denied.path`.

The Mac asks for status only while a box window's explorer is on screen in a visible window,
with `watch: true`, and unwatches when it hides; a link that comes back asks once more (and gets
the whole map). A file's HEAD text is asked when its editor opens or the file's state changes,
and kept until then.

## Link 1.9: a chat's own operations

Every chat operation a Mac window offers works on a box's chat: from a Mac's box window through
`chat.call`, and from other clients through the 1.2 control kinds, each checked by
`LinkPolicy.checkBox` (control kinds) or `LinkPolicy.check(ChatCommand)` (calls). All of it is
additive: a 1.8 client sends none of it, and a 1.8 box answers it `invalid` (the Mac then says
the box needs an update, and shows what it can't do dim).

### What the box keeps with a chat

Its `meta.json` keeps, besides 1.4's fields:

- `title`: a rename (`chat.call rename`, `chat.rename`, `history.rename`) is kept before the CLI
  is told, whether or not its CLI runs, so the chat list, Welcome and every client show it. A
  running CLI takes it as its own title too; a stopped one isn't started for it.
- A fork (`chat.call fork`/`forkAtEnd`, then `chat.new` with `sessionId` and `entryId`, or
  `chat.fork`) is a new chat with its own record, titled "<title> (fork)".
- `draft`: the composer's draft as text (a `/` command first; files other than pictures stay on
  the client), at most 64 KiB, and `draftRev`, how many times it changed (text or pictures).
- `draftFiles` (0.3.14, D5): the draft's pictures, at most 10, each `{sha256, name, mime, size}`
  and at most 12 MB. The box keeps each picture's bytes once, by its SHA-256
  (`state/drafts/<sha256>`), and drops them when no chat's draft holds it. A client sends a
  picture only when the box doesn't hold it: that file in the list carries `blob`, its upload
  (`blob.put.*`); a device's own, unsent uploads only. The box checks the bytes against the
  name. Every client with full or act control gets the list as `controls.draftFiles` (absent:
  none). `blob.get` reads one as `ref: "draft:<sha256>"` (a phone takes `variant: "thumb"`), and
  `chat.send` / `send` may name one in `blobs` the same way: the turn reads the box's copy.
  The welcome's caps say `draftFiles`. Full grants get only the count, as
  `controls.draftRev`; a client reads the draft with the `draft` call when the count moves (not
  for its own change), so a meta never carries it.
- `autoCompact`: the chat's own auto-compact point (0 for off), the one its own compaction uses
  while no full grant follows it. Full grants get it as `controls.autoCompactAt`.
- `archived`: a closed chat archived from a history.

`ChatMeta.arsenal` (full grants): the chat's Arsenal tier as the client driving it last said it
(`send`'s `arsenal`, or `setArsenal`), or as a client set it (`chat.setArsenal`); `off` when
none. A box started again knows none until a client says it. The Mac answers the agent's calls at
its own tier (1.6); it takes a tier another client set, and says its own again when its link
comes back.

### Calls

New `chat.call` types, in `providers[].calls` for a full grant:

| `type` | fields | |
|---|---|---|
| `setAutoCompact` | `at?` | The chat's point, 1 to 100; absent for off. |
| `setDraft` | `text` | The composer's draft; empty clears it. The Mac sends it half a second after typing stops. Result `value.bool`: it changed (the count moved). |
| `setDraftFiles` | `files` | 0.3.14 (D5): the draft's pictures, the whole list (above). Refused `gone.blob` when one the box lacks has no upload, `bad.hash` when the upload's bytes aren't the ones named. Result `value.bool`: it changed. |
| `draft` | | Result `value.text`: the draft kept, empty for none. |
| `setArsenal` | `tier?` | `watch`, `own` or `drive`; absent for off. Said when the tier changes. |

### What it costs

Each operation is one `chat.call` or `cmd` and one `result` of a few hundred bytes (a fork's
`chatId`, a draft's text when asked). What changes goes to other clients as that one chat's
`ChatMeta` in a `delta` (as any 1.4 change does), never a snapshot or the chat's events again; a
draft adds only its count to it. Nothing keeps a further copy of a transcript: a fork finds its
message in the box chat's live history, and in its log only when a watching client has it read
in already. Opening a past session or a closed chat sends the windows once, as a new chat does.
A history list is paged (50 a page); the box lists each CLI's sessions for that page's ask and
keeps none of it after.

### History

`history.list {id, windowId, query?, archived, offset}` answers act and full grants (1.8: full
only), with `history.page`: the folder's open chats (`open: true`, as recent as their CLI
session's last write, else their last use), its closed chats, and the past sessions each CLI on
the box keeps for the folder (Claude's from its files, Codex's through its app-server, which starts
only for the list) that aren't a box chat's own; `archived: true` lists only the archived ones
(never an open chat), else only the others. Newest first, 50 a page. A past session's `id` is its
CLI's session id, an open or closed chat's its box chat id. Opening an open chat, or a session one
holds, answers with that chat and makes nothing.

| `type` | fields | |
|---|---|---|
| `history.open` | `sessionId, windowId?, provider?, title?` | A closed chat back among the box's chats (as `tab.reopen`, and no longer archived), or a past session as a new box chat resuming it (`windowId` names its folder; `provider` its CLI, else each CLI's list is looked through, Claude's first; one no list has is `gone.session`). Result: `chatId`, `windowId`. |
| `history.rename` | `sessionId, title` | A box chat's title; a past session's title in the box's own `history.json` (0600), which the list shows and an open takes. The CLI's own list isn't changed. |
| `history.archive` | `sessionId, on?` | `on` true (the default) or false. A closed chat's `archived`; an open one closes first. A past session's in `history.json`. |

### Control kinds

Each is checked by `LinkPolicy.checkBox`, then done on the box's own chat as the Mac's menus do.
Raises (an Arsenal tier on) and what acts at a plan's limit (Continue, a message at the reset)
need a full grant; the rest an act grant; a watch grant none. Always allow, `!` lines and keys
stay refused to every grant.

| Operation | Mac box window (`chat.call`) | Control kind | Minimum grant |
|---|---|---|---|
| Rename | `rename {title}` | `chat.rename {chatId, title}` | act |
| Fork from a message / after an answer / at the end | `fork {message, text}`, `forkAtEnd`, then `chat.new` | `chat.fork {chatId, entryId?, after?}` | act |
| Compact (with instructions) | `compact {instructions}` | `chat.compact {chatId, instructions?}` | act |
| Auto-compact point | `setAutoCompact {at?}` | `chat.setAutoCompact {chatId, at?}` | act |
| Retry an ended or stalled turn | `relaunch`, then `send` | `chat.retry {chatId, turnId?}` | act |
| Continue | `send` ("Continue") | `chat.continue {chatId}` | full |
| Send at the limit's reset | `send` when it resets | `chat.sendAtReset {chatId, text}` | full |
| Cancel the continuation | (the client's own) | `chat.cancelContinue {chatId}` | act |
| Draft | `setDraft {text}` | `chat.setDraft {chatId, text}` | act |
| Draft pictures (D5) | `setDraftFiles {files}` | `chat.setDraft {chatId, files, text?}`: `files` without `text` changes only the pictures | act |
| Arsenal tier on | `setArsenal {tier}` | `chat.setArsenal {chatId, tier}` | full |
| Arsenal off | `setArsenal {}` | `chat.setArsenal {chatId, tier: "off"}` | act |
| Allow commands in Plan on / off | `setPlanAllow {on}` | `chat.setPlanAllow {chatId, on}` | full on; act off |
| Stop agent control (every chat) | `setArsenal {}` for each | `arsenal.stopAll` | act |
| History: list | `history.list` | `history.list` | act |
| History: open | `history.open` | `history.open {sessionId, windowId?, provider?, title?}` | act |
| History: rename | `history.rename` | `history.rename {sessionId, title}` | act |
| History: archive, unarchive | `history.archive` | `history.archive {sessionId, on?}` | act |
| Model, effort, fast | `setModel`, `setEffort`, `setFastMode` | `chat.setModel`, `chat.setEffort`, `chat.setFast` (1.4) | act |
| Mode, plan | `setMode`, `setPlanMode` | `chat.setMode`, `chat.setPlan` (1.0) | act lowers; full raises up to Auto |
| Close | `close` | `chat.close` | act |

The rules each takes: a title is one line of at most 200 characters; a draft or instructions at
most 64 KiB; a point 1 to 100 or off; a tier `watch`, `own`, `drive` or `off` (`full` isn't
built); `chat.sendAtReset`'s text is checked as `chat.send`'s (no `!` lines, the chat's own `/`
commands only) and carries no files; `chat.fork` names a message (`entryId`) unless `after` asks
for the end. A fork finds its message in the box chat's live history by id, else the message with
the same words (a CLI started again names its history anew); a message's fork has that message
as its draft. `chat.retry` with a `turnId` retries that ended turn while it's the one to retry,
without one a stalled turn; `chat.sendAtReset` needs the chat at its limit with nothing set to go
yet; each answers `busy` otherwise.

### What a box chat can't do

The Mac shows these dim, with a line saying why:

- Modes above Auto in the picker (Full access, Claude's and Codex's): "Set on <box> itself".
- Always allow on a card: "Always allow is set on <box> itself".
- Import into an empty chat: "Imports come from this Mac's chats, not <box>'s".
- Remote control: "Not in a chat on a box" (1.5).
- Rename and archive in History on a 1.8 box: "Update kore-host on <box> to rename or archive here".


## Link 1.10: a chat moves between the box and a Mac

A chat lives on one host at a time, the box or a Mac linked to it, and only that host runs its CLI.
Everywhere else it's a replica: read-only, saying where it lives. The Mac starts every move, in
both directions. The CLI's own session files go by rsync over the folder pair's SSH alias, never
over the link; the link hands ownership over around that copy. Each side's folder is rewritten
in the files (each row's `cwd`, and Claude's project-key folder), nothing else. All of it is
additive and needs a full grant (`denied.control` otherwise); a 1.9 box answers it `invalid`.
The welcome's `caps` say `move` to a full grant.

### What a chat says

`ChatMeta` gains two fields, absent while the box runs the chat:

- `owner {host, gen, since, name?, mirrored?, followed?}`: the chat lives elsewhere. `host` is the
  grant of the Mac that holds it; `gen` goes up by one on every move (a chat never moved is gen 0
  on the box); `since` is ms since 1970; `name` is that Mac's own name ("MacBook"), for the
  replica's pill; `mirrored` is how many of its events the Mac has mirrored here
  (`chat.mirror`); `followed` is true while any client follows the replica (`chat.follow` or
  `tx.open`), so the Mac mirrors only then.
- `moving: true`: a move is under way (prepare to commit or abort).

Either way `can.send` is false. A replica or a moving chat refuses every `chat.send`, `chat.call`
and control kind on it, and starts no CLI: code `elsewhere` ("On MacBook · read-only here") or
`moving` ("Moving to <grant>"). The box keeps the record (`meta.json`: `owner`, `moving`, and
`transcript`, the CLI transcript's path), and never prunes a chat a Mac holds.

### Commands

Each is a `cmd` checked by `LinkPolicy.checkBox`. The answer is a `result` with these fields
besides `{id, ok, code?, message?}`: `chatId?, owner?, move?, settled?, pending?, watching?,
mirrored?, settings?` (`MoveResult`). `move` is `MoveInfo {moveId, chatId?, provider, sessionId, folders,
root, files, gen, title?, modelId?, effort?, mode?, fastForward?, settings?, rollbackAt?}`. `rollbackAt` (on
`chat.release` and `chat.copy` prepare, and in `chat.adopt` and `chat.adoptCopy` commit's args) is a
Claude session's rollback point: a rollback its CLI hasn't written past lives outside the file
(`--resume-session-at <message uuid>`), so it goes with the session and the CLI on the other side
resumes there. Only a message's uuid is taken; none (or anything else) resumes at the file's end.
Codex keeps a rollback in its rollout (`thread/revert` replaces the persisted history), so it
needs none.

| `type` | fields | |
|---|---|---|
| `chat.release` | `chatId, phase: "prepare", gen, stop?` | The box's chat at `gen` goes to this grant. It must be idle; `stop: true` stops a working one first ("Stop and move"; its cron jobs end with its CLI), else `busy`. The chat freezes (`moving`), its CLI stops. Result `move`: `root` (the folder the session's files are in on the box), `files` (paths from `root`: Claude's `<session>.jsonl` and everything under `<session>/`; Codex's rollout as `YYYY/MM/DD/rollout-….jsonl` under `sessions/`), `folders` (the box folder as kept and as its real path: the `cwd`s to rewrite), the chat's title, model, effort and mode. A stale `gen`: `stale.gen`. No session yet, or no file: `gone.session`. |
| `chat.release` | `chatId, phase: "commit", gen, moveId, host?` | The box records `owner {host: <grant>, gen: gen + 1, name: host, mirrored: 0}`; its copy is a replica now. Result `owner`. Another move, or another grant's: `stale.gen`. |
| `chat.release` | `chatId, phase: "abort", gen, moveId` | The chat un-freezes; nothing changed. A link that ends between prepare and commit aborts the same way. |
| `chat.adopt` | `phase: "prepare", moveId, chatId?, provider, sessionId, gen, from` | A return. The box makes `state/staging/<moveId>/` (0700) and answers it as `move.root`. While it still holds the chat `chatId` as the replica of this grant at `gen`, with that session (`fastForward: true`), it seeds staging with its own copy rewritten into `from` (the Mac's folder), so the Mac's rsync sends only what's new; `files` names them. |
| `chat.adopt` | `phase: "commit", moveId, chatId?, provider, sessionId, gen, folder, folders, title?, modelId?, level?, mode?, host?, seq?, rollbackAt?` | The box rewrites what's in staging from `folders` (the Mac's folder, its spellings) to `folder` (the box's), places it in its CLI's folders and removes staging. A fast-forward: the same chat, `owner {host: "box", gen: gen + 1}`, its settings from the fields; when `seq` (the Mac's mirror count) is missing or isn't what the replica holds, its event log starts again and the CLI's next history fills it. Else a new chat (`from`: `host`), never merged; but while the box keeps that session for a chat of its own, `stale.gen` and nothing is placed (the copy stays on the Mac). Result `chatId`, `owner`. |
| `chat.adopt` | `phase: "abort", moveId` | Staging goes. |
| `chat.mirror` | `chatId, gen, seq, events` | The holding Mac's new events, best effort, into the replica's event log, so a follower (`chat.follow`) sees them live. `events` is `[{s, e}]`, `s` from `seq` on (the Mac's own count, from 0 at the move); at most 400 events and 192 KiB. A repeat is skipped; a gap (`seq` past what the replica holds) is `invalid` with `mirrored`, where to send from. Another grant or gen: `stale.gen`. Result `mirrored`. |
| `sync.flush` | `folder` | The folder's two-way sync on this link says everything it has gathered now (`sync.changed` goes before the result), and answers `settled: true` once it has nothing left, else after 10 s `settled: false, pending`. A folder this link doesn't `sync.watch`: `settled: true, watching: false`. |

### How a move goes

Bring to this Mac:
1. `sync.flush` for the chat's folder, and the Mac's own side of the sync idle.
2. `chat.release` prepare.
3. The Mac seeds a staging folder with its own last copy (rewritten into the box's folder), then
   `rsync -az --files-from=<files> <box>:<root>/ <staging>/`, then rewrites into its CLI's folder
   (`FolderRewrite`, in src).
4. `chat.release` commit. Any failure before it: `chat.release` abort.

Send back:
1. The Mac's CLI stops; `sync.flush`.
2. `chat.adopt` prepare, `rsync -az --files-from=<files> <mac root>/ <box>:<staging>/`.
3. `chat.adopt` commit (with `seq`, the mirror's count; none after a rollback on the Mac, which
   the replica's events can't say, so the box's log starts again from the session). Any failure
   before it: `chat.adopt` abort.

### What it costs

The link carries a few hundred bytes per command; the session never crosses it. rsync sends a
first move compressed, and later ones only what changed since the copy each side kept. The rewrite
reads and writes a file a piece at a time (256 KiB), so a large rollout never sits in memory.
`chat.mirror` goes at most every 2 s, merged (a streamed answer is one event), and only while the
replica is `followed`; missed events go from `mirrored` when the link is back.

## Link 1.11: files and chats copied between places

### Files

The Mac copies and moves files and folders between any two explorers in any window: a folder on
the Mac, one on a box, one on another box. Three commands and one pushed frame, additive, full grants only
(`denied.control` otherwise), checked by `LinkPolicy.checkBox` and done off the daemon's main
thread, with 1.8's rules for where a path may lead (inside a served folder; the entry's folder
resolved and kept inside it; the entry itself never followed). A 1.10 box answers them `invalid`;
the Mac says the box needs an update. The welcome's `caps` say `copy` to a full grant.

| `type` | fields | |
|---|---|---|
| `fs.copy` | `from, to, resume?` | Copies `from` to `to`, a folder with everything in it: files with their mode and modification time, links as the same link (never followed), anything else (a socket, a pipe) left out. Into a hidden name beside `to` first, renamed when whole; a failure leaves nothing. Nothing is replaced (`invalid` when `to` is taken), a folder never goes inside itself, and a served folder's own place isn't a target. Result: `path`, and the copy's `files`, `size`, `dir` as `fs.count` says them. With `resume: true` (additive; a box without it copies afresh) the hidden name is fixed by `to`: `.<name>.kore-<8 hex>`, the hex the low 32 bits of FNV-1a 64 over `to`'s UTF-8 (`LinkFiles.copyLanding`). It is kept when the copy stops (a cancel, the link ending, a failure), and a rerun to the same `to` keeps its folders and its files that have the source's size and modification time (their bytes counted in `fs.progress` as copied), and makes anything else again. Only the Mac removes it. |
| `fs.count` | `path` | What's under the entry, links not followed: `files` (a file or a link counts one, folders none), `size` (their bytes) and `dir` (the entry is a folder). |
| `fs.cancel` | `copyId` | Stops the running `fs.copy` whose command id is `copyId`, at its next MiB: that copy's result is `invalid` "Cancelled." and its hidden partial copy is removed (kept for a `resume` copy). `gone.file` when no such copy runs. A link that ends stops its copies the same way. |

While an `fs.copy` runs, the box pushes `fs.progress {id, bytes, total}` (`id` the command's;
`total` the source's bytes, counted first; `bytes` copied so far), the first at once and then at
most every 250 ms, before the result. Files are copied a MiB at a time.

#### How a carry goes

Each Kore window's explorer has Copy, Cut, Paste and Duplicate (⌘C, ⌘X, ⌘V) and takes drops from
any other. One file clipboard serves the whole app; the Mac's items are also on the pasteboard as
files (Finder pastes them; Kore pastes Finder's, as copies), a box's as their paths in text.

- Same device: a move is a rename (`fs.rename`, or the Mac's own), a copy the device's own
  (`fs.copy`, or the Mac's). A drop moves; ⌥ copies.
- Mac and box: `rsync -a --partial --timeout=60` over the box's SSH alias, as the two-way sync
  runs it (`-e "ssh … --"`, the remote path quoted for the box's shell), with `--delete` for a
  folder (into its hidden landing only). Box to box: two rsync legs, box A into a folder kept on
  the Mac (`~/Library/Application Support/Kore/transfers/<id>/`), then from it into box B; the
  boxes are never assumed to reach each other. Streamed; nothing is held in memory. A drop copies;
  ⌘ moves.
- Every box path is checked first: absolute and normalised on the Mac, then by the box
  (`fs.count` of each source and of the folder it goes into, which must be a folder), so rsync
  touches only served folders.
- The copy lands under a hidden name in the folder (`.<name>.kore-<id>`), is counted with
  `fs.count` (or on the Mac) and has to match the source's files and bytes, then takes its name.
  A copy by rsync that doesn't match gets up to two more passes (the source counted again: one
  that changed meanwhile is sent again, only what differs); one that still doesn't is a failure
  that keeps the landing. A taken name is kept as "name 2" ("name copy" in its own folder); with
  one item the user picks Replace or Keep Both, and Replace sends what was there to its trash
  only once the copy is whole. Nothing is overwritten otherwise.
- A move across devices sends the source to its trash (`fs.delete`, or the macOS Trash) only
  after its copy matched; after a stop between the two, the copy in place is counted again
  first, and never on doubt.
- Every carry is resumable. Its checkpoint, `~/Library/Application Support/Kore/transfers/<id>.json`,
  holds the items (source, name, replace, landing token, count), the folder, copy or move, the
  total and landed bytes, how many items are wholly carried, and its state (`running`, `paused`,
  `failed`); it is written at the start, on progress at most every 5 s, at once on any stop, and
  removed when done. A stop keeps the landing: rsync's `--partial` keeps a file cut halfway and a
  rerun skips what's there with the same size and time, `fs.copy` goes with `resume`, and both
  box-to-box legs rerun the same way.
  - The link dropping or rsync ending: "Paused · waiting for mybox"; it goes on by itself once
    the box's link is back (the link's own redial, no polling), after a wait that grows (2 s up to
    2 min) while tries move no bytes; eight in a row that move nothing make it a failure.
  - Kore quitting: the quit warning says "2 transfers will pause"; each stops where it is,
    its checkpoint saying `running`, and the next launch goes on ("Resuming NCDEX to mybox…").
    One Kore at a time does so (an `flock` on the folder's `.lock`).
  - The Mac sleeping: the runs stop; on wake waiting ones go on. A box that rebooted: when its
    kore-host answers again.
  - Cancel offers Pause (kept; Resume goes on) and "Cancel and remove the partial copy", the
    only thing that removes a landing.
- Each carry logs to `hosts.log`, a line per event: `carry-start`, `carry-rsync` (the exit status
  and rsync's last error lines), `carry-verify` (files and bytes on both sides), on a mismatch
  `carry-missing` (the first five paths each side lacks: a walk on the Mac, `find` over SSH on a
  box), and `carry-end`.
- A carry that takes a while (half a second) shows a bar at the bottom of the explorer it goes
  into, on two lines: "Copying NCDEX to mybox", then "601 MB of 2.12 GB · 3.1 MB/s · 6 min
  left" (sizes to three figures, speed to two; a narrow bar drops the speed, then the time left,
  never cutting a number). The bytes come from rsync's `--progress` lines, the bytes measured
  where they land, or `fs.progress`, read four times a second. Several carries share the bar ("2
  transfers · 38%", each listed under the pointer). Done, it says "Copied to mybox · 2.12 GB" for
  2 s and fades; a failure stays, its words whole, with Retry (going on from what landed) and
  Cancel.

### Chats

A chat in any window's History can be copied or cut and pasted in any other: a folder on the
Mac, or a box folder, on the same box or another. A copy is a new chat with a new session id;
the source is untouched (a working chat is copied as far as it has got). The Mac starts every
copy and carries the CLI's session files itself: from a box to a staging folder on the Mac, and
on to the other side, by rsync over each box's SSH alias, never over the link. The files are
rewritten once, where they land (`SessionCopy`, in src): each row's `cwd` (and Claude's
project-key folder) to the new folder, and every JSON value that is exactly the old session id
(Claude's `sessionId`, Codex's thread `id`) to the new one; the files take the new id in their
names (`<id>.jsonl` and `<id>/`, `rollout-<time>-<id>.jsonl`). A row the CLI was still writing
(the last, with no newline, not yet JSON) is left out. Nothing else changes. Both commands need a
full grant (`denied.control` otherwise); a 1.10 box answers them `invalid`. The welcome's `caps`
say `chatCopy` to a full grant (beside the files' `copy`).

#### Commands

Each is a `cmd` checked by `LinkPolicy.checkBox`, answered with a `MoveResult` (1.10).

| `type` | fields | |
|---|---|---|
| `chat.copy` | `phase: "prepare", sourceId, provider?, folder?, title?, stop?` | Names a chat's files for a copy. `sourceId` is a box chat's id (open or closed) or its session's, else a past session of `folder`'s CLI `provider`. Result `move`: `root`, `files`, `folders`, `sessionId` (the source's), and a box chat's title, model, effort and mode, as `chat.release` answers them; nothing freezes. `stop: true` (a cut) ends a working chat's CLI first. A replica or a moving chat: `elsewhere`, `moving`; no files: `gone.session`. |
| `chat.copy` | `phase: "commit", sourceId, provider?, folder?` | A cut's copy is placed elsewhere: the source leaves the box's history. Its CLI ends, its session files go to `state/trash/chats/<time>-<session>/` (paths kept, never deleted), and a box chat's record goes. |
| `chat.adoptCopy` | `phase: "prepare", moveId, provider, sessionId` | The box makes `state/staging/<moveId>/` (0700) and answers it as `move.root`; the Mac rsyncs the files there as they are. |
| `chat.adoptCopy` | `phase: "commit", moveId, provider, sessionId, sourceId, folder, folders, title?, modelId?, level?, mode?, copiedFrom?, rollbackAt?` | Places what's in staging under session `sessionId` (from `sourceId`, the id in the files) in `folder` (from `folders`, the source's folder as kept and as its real path), checks it came out whole, and makes it a new box chat with those settings. `copiedFrom` is the one line above its history ("Copied from “Repos” · app on mybox"), kept in its `meta.json` (`copied`). An id the box has already: `stale.gen`, nothing placed. A folder it doesn't serve: `gone.folder`. Result `chatId`. |
| `chat.adoptCopy` | `phase: "abort", moveId` | Staging goes. A link that ends between prepare and commit aborts the same way. |

#### How a paste goes

| From → to | Copy | Cut |
|---|---|---|
| Mac folder → Mac folder | `SessionCopy` on the Mac | Copy, checked whole (every row), then the original into Kore's trash (`Application Support/Kore/trash/chats`) |
| Same folder | A duplicate, "<title> (copy)" | Nothing moves; it opens |
| Mac → box | `chat.adoptCopy` | A chat the Mac holds from that box folder: 1.10's send back. Else 1.10's `chat.adopt` as a new chat, then the Mac's original into Kore's trash. One held from another box: refused (send it back, or copy it) |
| Box → Mac | `chat.copy`, then `SessionCopy` on the Mac | An open box chat: 1.10's `chat.release` into the pasted folder (owner, gen). A closed one or a past session: copy, then `chat.copy` commit |
| Box → box | `chat.copy`, then `chat.adoptCopy` on the other | Copy, then `chat.copy` commit on the source |

#### A chat's settings

Every copy, duplicate, cut, move, send back and fork carries the chat's own settings,
`ChatSettings {modelId?, effort?, mode?, fast?, plan?, planAllow?, autoCompact?, login?, arsenal?,
draft?, at?}`: `chat.release` and `chat.copy` prepare answer them as `move.settings`; `chat.adopt`
and `chat.adoptCopy` commit and a fork's `chat.new` take them as `settings`. The four older fields
still go beside them, so a box or a Mac from before `settings` reads those and ignores the rest.

| Setting | Carried as |
|---|---|
| `fast`, `plan` (Codex's switch), `planAllow`, `autoCompact` (0 is off) | As they are; kept in the chat's `meta.json` until its next start takes them |
| `login` | A box's Claude login (`main` for the default). Taken where the box has that login; else the folder's, and `message` says so in one line ("work isn't signed in here · on main"). A Mac's chats run on its one login: a box login landing there is said the same way |
| `arsenal` | A tier the target takes, else the one below, said (`device` to a box without the `arsenalDevice` cap is `drive`). Absent is off. A Mac where chats can't use Arsenal, or a Codex chat outside Full access, has it off, said |
| `draft` | A move's and a cut's only; a copy or a duplicate leaves it with its original. On a send back the Mac's draft always goes back |
| `at` | When they last changed where they come from (ms). On a send back the box keeps its own only when one changed there after the Mac took the chat (`owner.since`, the box's clock) and not on the Mac after that; a Mac's carried settings aren't a change until one is made there |

`chat.adopt` and `chat.adoptCopy` commit answer `settings` as the chat has them after (no draft),
so the Mac's tab shows what stood; `message` says what gave way. A fork by a grant without full
control (`chat.fork`) keeps Arsenal off.

A cut of a working chat asks first ("Stop and move"). A paste shows on the window's transfer bar,
as a carry does ("Copying chat to mybox · 1.2 MB of 3.4 MB", Cancel; at the top of the window
while its explorer is closed): `chat.copy` and `chat.release` prepare say the files' `bytes`
(`MoveInfo.bytes`), rsync's `--progress` lines say how far it has got. Any failure before the
last step, or a cancel, leaves everything as it was; a source that can't be put aside after its
copy is placed stays, and the bar says so.

## Link 1.12: the box's own file verbs, limits, attention and presence

### File verbs in place of a shell

What the Mac ran as `sh -c` over SSH, the box now does itself. Four commands, additive, full grants
only (`denied.control` otherwise), checked by `LinkPolicy.checkBox` and again by the box, done off
the daemon's main thread. The welcome's `caps` say `fsOps2` to a full grant; while the link is up
and says it, the Mac uses them, and otherwise (an older box, the link down) the shell as before.

| `type` | fields | |
|---|---|---|
| `sync.apply` | `root, deletes?, mkdirs?` | A sync round's deletes and new folders, each path relative to `root` (a served folder): plain parts only (no empty, `.` or `..` part), no control characters, at most 2000 paths a call (`invalid` otherwise; the Mac sends more in turns, each under 160 KiB of paths). Each folder above a path is opened from `root` without following a link (`O_NOFOLLOW`), so a path with a link or a file among its folders is left alone. Only files and links are deleted, never a folder (nor a link to one); folders a delete left empty go too, up to `root` (`rmdir -p`). A folder is made with any folders above it; one that's a link or a file is left. Result: `deleted`, `made`, `skipped` (left alone); the box's journal notes the counts. |
| `fs.stat` | `path` | A folder in the home or a served one: `files` and `size` (what a sync carries, as `SyncTree` walks it), `free` (bytes left on its disk for this user), `dir`. `gone.file` when it isn't a folder there. Pairing's look at the box side. |
| `fs.find` | `path` | The files and links under a served folder, by path inside it, links never followed: `paths`; `more: true` past 20 000 paths or 768 KiB of them (the Mac then leaves out its note of the paths a carry missed). |
| `fs.delete` | `path, landing: true` | A carry's landing (its hidden partial copy: `.kore-copy-…` or `.<name>.kore-<8 hex>`) to the box's trash, as `fs.delete` does; any other name is `invalid`. Never removed for good. |

### Rate limits

A watch or act grant's link is held to the Mac link's numbers (`HostLimits`): 20 messages a second
with a burst of 40 (an upload's `blob.put.chunk` not counted), 30 commands a minute, 10 sends and
10 `account.*` commands a minute, 2 `history.list` pages a second. A command past a limit is
answered `rate.limited`; another message past the message rate is dropped; a client far past it
(a second's worth at four times the rate) is told `bye rateLimited` and the link ends. A full grant
isn't limited. Each limit is counted when a message comes, against the time it came: nothing runs
between messages.

### Attention

The box keeps the Mac's attention ledger (`AttentionLedger`) from its start: each chat's waiting
cards (approvals, questions, a plan ready) as `open` items, and turn ends (finished, failed; a stop
by the user isn't news) in its ring. A client gets `attn.state` after its snapshot (what's open and
the recent turn ends), then `attn.event`s as they happen. Claude and Codex chats alike. The ledger
is looked at only when a chat changes (an event, a command on it, it closing or its CLI sleeping):
no timer.

A Mac passes a box chat's cards and turn ends to its own phones as its chat's, with `via {node,
chatId}`: the box's device id (lowercased) and the chat's id there. A phone linked to that box too
raises each once, whichever device tells it first (0.3.14).

From 0.3.14 (S6c, F30) a turn end stays news until a viewer says it saw it, a restart included:
the box keeps the turn ends no viewer has seen, and its last `aid`, in `attention.json`, so ids
go on across a restart and a client resuming from its `aid` hears what it hadn't. A viewer that
showed the chat sends `attn.ack {chatId, seen}` (`seen`: the last `aid` it had for that chat; any
grant, a phone's too, no raise). The box drops that chat's turn ends up to `seen`, and every
client gets `attn.event {op: "seen", key: chatId, turn}` (`turn`: the newest of them): each drops
that chat's turn ends up to that one. A client that connects later isn't told them. An older
client reads `seen` as an op it doesn't know and keeps its own. A Mac answers `attn.ack` for its
own chats with "Kore doesn't know that command".

### Presence

| `type` | fields | |
|---|---|---|
| `presence` | `onScreen, chatId?` | Client to box: whether its user is looking at it, and at which chat. Kept per client. |

A client off screen (`onScreen: false`) is sent attention only: no `delta`, `tx.delta` or
`tx.reset`. When it's back on screen and missed any, the box sends what changed since the
revision it was last sent (a `delta` with `since`, below; a `snapshot` past the ring) and the page
of the chat it looks at (`chatId`) if that one changed. Each other chat it follows that changed
stays owed until a `presence` names it: then one `tx.delta` on its tx cursor (the next `txRev`)
carries what changed meanwhile, or a `tx.reset` and its page after a reset or past 200 entries
(0.3.14, so a phone back on screen doesn't take a page per chat it follows). A `tx.open` or
`tx.more` pages as before. A client that never says (the Mac) is on screen. The Mac's link serves
phones the same way, and a phone opens only the chat on screen on a new link, each other followed
chat when it shows.

## Link 1.15: a file's bytes for a preview

A box file whose renderer reads the file itself (a workbook or document through Quick Look, a PDF,
a film, an image past one frame) comes to the Mac whole. The welcome's `caps` say `fsBytes` to a
full grant. `fs.read` with `offset` sends the file's own bytes from there, of any kind: `data` (at
most 512 KiB, base64, so the frame stays under the Mac's 1 MiB), `size`, `mtime`, and
`truncated: true` while more follows; `base` answers `unchanged` as in 1.8. A binary `fs.read`
result carries `mtime` too, and an image past 512 KiB comes without `data` (a frame of more ended
the link). Nothing is written on the box.

The Mac puts the pieces together into a part file under its caches (`box-files/<box>/<path
hash>/<name>`), moved over the copy at the end; a file that changes on the way is read again from
the start, once. At most 50 MB a file (past it the tab says so, with Download to this Mac's
Downloads by the explorer's copy) and 500 MB in all, the least lately used going first; a box
window's copies go when it closes. The copy is read again when the box says the file changed, in
the same place, and the renderer reloads it. A box without `fsBytes` shows the file as before.

## Revisions and catch-up (0.3.14)

Every `snapshot` and `delta` carries the box's own revision, one count for all its clients that
rises within a run of kore-host. The run is the welcome's `epoch`. The box keeps what changed at
each of the last 1024 revisions: ids only (chats changed or gone, the windows, the extras).

A client back after a drop names the run and the revision it last applied:

- in the hello, `client.at {epoch, rev}` (a Mac over ssh or the socket);
- in a KoreNet session's hello, `linkEpoch` and `linkRev` (the Mac);
- in a KoreNet resume, its `snapshot.rev` cursor (the phone). It holds only when the session's
  ticket was honoured, which proves the same run.

When the box still has that revision, and the device's grant is the one its last state was made
for, it answers with one `delta` with `since` (the revision it starts from) in place of the
snapshot:

- `chats` holds each changed chat's meta as it is now;
- `removed` holds the chats gone since;
- `windows` comes only if they changed, and the extras only if any changed.

The client keeps what it holds and applies the delta on top. A reconnect with nothing changed
costs the welcome, a delta of a few dozen bytes and the attention. Any other case gets a
`snapshot`: another run, a revision past the ring or ahead of the box, or another grant.

The Mac keeps its revision in memory only, so a Kore started again takes a snapshot. It doesn't
trust a `since` other than the one it named: it drops the link and dials again, naming none.

A followed transcript (`tx.delta`) and a full grant's stream (`chat.events`) are coalesced while
a chat streams, at a pace that follows the link (`LinkPace`); the first change goes at once:

| Pace | When | Frames a second |
|---|---|---|
| quick | round trip under 80 ms, not flaky, under 32 KiB queued to it | 30 (as before 0.3.14) |
| slow | a slower or flaky link, one not measured, or 32 KiB queued | 4 |
| backed | 256 KiB queued to it | 2 |

- A box that reads it says `pace` in its welcome's `caps`. The Mac then sends
  `{"t":"link.pace","rtt":<ms>,"flaky":<bool>}`: its round trip (its checks' answers, smoothed)
  and whether the link dropped in the last minute. It sends it on each link once it has a round
  trip, again when the pace they make changes, and a minute after a drop.
- The box adds what it sees of its own queue to that client. A chat streams at the quickest pace
  among the clients following it; a slower one beside it takes the same frames until its queue
  backs up, then what waits goes in fewer, fuller frames as it drains.
- A client that says nothing (a phone, a Mac from before) is slow.

## Frame compression (0.3.14)

A frame's payload over 2048 bytes may go deflated: the byte `0x1F` (never JSON's first byte),
then raw DEFLATE (RFC 1951, no zlib or gzip header). It goes so only when it comes out smaller;
anything else goes as it is, so a reader takes both kinds. Inflating stops at the reader's frame
limit (the box and the Mac's phone server: 256 KiB; the Mac from a box: 1 MiB; the phone: 16 MiB):
past it, or a frame that doesn't inflate, ends the link as an unreadable frame.

It's negotiated: each side deflates only to a peer that said it reads them.

- A host that reads them says `deflate` in its welcome's `caps` (a box, and the Mac to a phone). A
  client that sees it may deflate its own frames, and sends `{"t":"link.caps","caps":["deflate"]}`.
- A client says it reads them in its hello's `client.caps` (`deflate`) where there is a hello (the
  Mac over ssh or the box's socket): the box deflates from the welcome on.
- Over KoreNet the host's welcome and snapshot go as soon as the session is up, before any link
  message, so the client says it in the session's hello: `linkCaps: ["deflate"]` (not signed: it
  only asks for a form of what's sent). The host deflates from the welcome on, on the first link
  and every redial. A Mac's link to a box and the phone say it; a host from before ignores it.
- A peer from before never says or sees any of it, and every frame between them goes plain.

The Mac deflates a large frame off its main thread and keeps the order of what it sends; a Stop or
a lower (the urgent lane) goes at once, never behind one being deflated. The fixture both sides
read is `Tests/Fixtures/link/v2/zip.json`.

## Make before break (0.3.14)

A Mac moving its link from SSH to KoreNet keeps the SSH link up until the KoreNet one works.

- A box that supports it says `beside` in its welcome's `caps`. The Mac then dials KoreNet with
  `linkCaps: ["beside"]` in the session's hello. The box doesn't replace the device's SSH link for
  it, and routes nothing to it (no tool call, no chat's events, no shown window); it sends it the
  welcome, the snapshot and the deltas as to any link.
- The Mac holds what the new link brings and, once its state is in, sends one probe
  (`folders.list`). The state is a snapshot, or the catch-up (`delta` with `since`) when its hello
  named the revision the Mac held as it dialled. The SSH link may go past that revision meanwhile;
  the catch-up carries each changed thing as it is now, so it's applied all the same, with what
  came after it on the new link, each once. Its answer moves the link over: `{"t":"link.take"}` on the new link, whose
  held welcome, snapshot and deltas are applied in order; each followed chat's `chat.follow`
  names the last item its copy has, so the catch-up brings what came meanwhile once; shown tabs,
  folder watches, terminals, git and the sync watch go to the new link.
- On `link.take` the box routes to the new link and retires the device's others. The Mac keeps
  the old link only for the answers it owes (at most 30 s; a forwarded call left goes again on the
  new link, which the box runs once), then says `bye` and closes it.
- A new link that doesn't answer in the handshake's and a probe's time (25 s), or ends, is closed;
  SSH was never touched. It counts as a KoreNet failure: the next try waits 30 s, then 60, 120,
  240 s, whatever asks meanwhile, until a KoreNet link stays up.
- A KoreNet dial (beside SSH, or with the link down) that fails after one of the box's nodes was
  heard online meanwhile isn't a failure: the box moved to that node while the dial went to the
  old one, so KoreNet is dialled again at once, with no hold (at most 24 such quick dials in 10
  minutes).
- With a box from before (no `beside`), the move drops SSH first and dials KoreNet, as it did.

## Layout state and the dry run (0.3.14)

A box keeps who lays out its windows, and its windows, in two files of its own beside `chats/` in
its state folder (0600, written whole). A kore-host from before never reads or rewrites them, and
fields a newer one wrote are kept when this one rewrites a file.

- `authority.json`: `mode` (`legacy`, `frozen` or `active`), `generation`, `writer` (the
  kore-host version that last wrote it), the last dry run (`dryRun {export, at, writer, taken,
  kept, refused}`), and after a switch `by`, `export` and `refill`. It stays `legacy` until the
  layout switch: each Mac lays out, as before.
- `windows.json`: `version` (1), each window's `id`, `folder`, `chatIds` in order, `boards`,
  `groups`, `order` and `editedAt` (ms since 1970, moved on when the window changes), and the
  box's `forgotten` recents and `deletedGroups` (tombstones). Before the switch it's dormant: made
  from the box's own state, every entry a default (`byBox` absent), which never beats a Mac's
  layout. After it, a change is the box's own (`byBox`).
- A file that doesn't read is kept aside as `<name>.bad-<ms>`, with one journal line. The window
  list comes back from `windows.json.prev` (its last good copy, written with it), else is made
  again from the box's chats; a lost `windows.json` comes back the same way. The authority loads
  as `legacy`. The welcome's
  snapshot then says `stateNote` (one line) for that run, and the Mac shows it on the box's row in
  Devices.
- Each chat's `meta.json` carries `writer`, which an older kore-host drops when it rewrites the
  file. A record without it while `authority.json` was already there means an older box wrote
  since: the dry run is forgotten and, before the switch, the window list made again; after it the
  layout stays and `refill` is set (D16).

`layout.import {layout}` (full control; a box that takes it says `layout` in its welcome's `caps`)
takes a Mac's `LayoutExport`:

- `export` (its id), `dryRun`, `box` (the box's device id it was made for; another box refuses it);
- `windows [{folder, chatIds, boards?, groups?, order?, open?, editedAt}]`: each box window as
  the Mac lays it out. `chatIds` are its chats with a tab, in order (a chat on a board has none);
  `boards [{tabId, title, board {sections [{id, name, chatIds}]}}]`; `groups [{id, name, color,
  folded, tabIds}]`; `order` every tab's id in order (a chat's tab is `t_<chatId>`, a board's its
  `tabId`); `open: false` for a window closed on the box;
- `reminders [{chatId, reminder}]` (the Mac's `boxReminders`), `held [{chatId, id, text, at,
  sender?, files?}]` (the messages the Mac holds for box chats), `forgotten` (box folders hidden
  from the Mac's recents for the box);
- `keep` (`box` or `mac`) and `fill`, below.

At most 64 windows a call and 500 tabs, boards, groups or sections each, and 1,000 held messages.
The answer's `receipt {export, dryRun, items, generation?}` has an item per window, board,
reminder and held message: `take`, `keepBox` or `refuse`, with `why`. For the Mac, `take` and
`keepBox` both mean the box has it now (it disarms that reminder, drops that held message); on
`refuse` it keeps its own. A folder the box doesn't serve, a reminder or held message for a chat it
doesn't have, and a held message with files are refused. A dry run (`dryRun: true`) writes only
that it ran.

### The layout switch (S6)

A box that says `layout-authority` in its welcome's `caps` takes `layout.import` with `dryRun:
false` from an owner's Mac (full control; a phone's is refused, `denied.control`). It's one box
transaction:

1. The export is kept first (`cutover.json`); one that can't be kept is refused (`busy`) and
   nothing is taken. A switch a restart cut short finishes at the next start from it.
2. Windows by §6's precedence (M7): box tombstones first (groups deleted on the box never come
   back), then a window changed on the box after the Mac's `editedAt` (`keepBox`), then the Mac's
   (`take`; chats the box doesn't have dropped, said in `why`), then defaults. `open` closes or
   opens the box window.
3. Reminders (M4): each takes its chat's slot (`take`) unless the box holds one already
   (`keepBox`). They fire on the box only once committed; one the Mac fired (`firedAt`) shows its
   dot and never fires again. The Mac keeps its own armed until the receipt.
4. Held messages (M5): drained into each chat's queue once by id, in place by `at`.
5. The authority goes `active` under a new generation, the receipt is kept under the export id, and
   every viewer gets the windows, the chats and `layout` (below). The same export id again gets
   the kept receipt, taking nothing twice.

Refusals before anything is taken:

- `busy` while a Mac is linked whose `hello` caps lack `layout-authority` (D17): "Kore on <Mac> is
  older: update it first…".
- `layout.choose` when the box lays out its windows already (another Mac switched it, D15): the
  Mac asks the owner which to keep and sends the export again with `keep: box` (the box's windows
  stay; only reminders and held messages are taken) or `keep: mac` (the export's windows, box
  tombstones still first).
- After an older kore-host ran since the switch, the box's layout stays and `layout.refill` says so
  (D16): a Mac sends its legacy layout with `fill: true`, which takes only windows the box has no
  layout for.

`layout.rollback {}` (full control, a Mac): back to each Mac's layout (M6, D16). The answer's
`layout` is the box's layout as an export (windows, reminders, forgotten) for the Mac's own keys;
the box disarms its reminders first, the authority goes `legacy` under a new generation, and the
held messages and asks stay on the box with their chats (`message` says so).

A Mac keeps the box's layout in its own keys for 30 days after the latest switch it saw (by
`generation`; `legacy` ends it). Then, while the box is linked, `active`, says `layout-authority`
and asks no `refill`, those keys go under every name the box went by (S8): kept groups,
reminders, forgotten Recents, and the box chats' openers and tiers kept there. The box's layout
stays on the Mac as `layout-backup.json` in its copy of the box; a rollback works as before.

### Who lays out a box's windows

Every snapshot, and a delta whenever it changes, carries `layout {mode, generation, by?, refill?,
forgotten?}` (`legacy`, `frozen` or `active`; `by` the Mac whose export switched it). While
`active`:

- Each `LinkWindow` is the box's layout: `tabs` in its order with board tabs (`kind: board`,
  `board.sections`) and each tab's `groupId`, and `groups [{id, name, color, folded, madeBy?}]`.
  A chat on a board has no tab of its own. `madeBy` (S6c): the box chat whose Arsenal made the
  group, by its id; absent, the user's. A viewer's rename or recolour (`group.edit` with `name` or
  `color`) makes a group the user's, and the box chats in it, and a tab a viewer puts in a user's
  group (`tab.move`, `group.set`), the user's too (their opener cleared, as a Mac's
  `userTookOver`).
- Viewers change it with the commands a Mac's own window takes, on the box: `tab.move {tabId,
  index}`, `group.set {tabId, groupId: id | "new" | null}` (a new group's id comes back in
  `tabId`), `group.edit {groupId, name?, color?, folded?}` (colours `blue teal green sand orange
  rose violet grey`), `group.ungroup {groupId}`, `group.close {groupId, force?}`, `board.new
  {windowId}` (its tab id in `tabId`), `board.attach {boardTabId, chatId, sectionId?: id | "new"}`,
  `board.detach {boardTabId, chatId}` (back to a tab after the board), `board.section {boardTabId,
  sectionId, name | remove}`, `board.close {boardTabId}` (the board goes, its chats back to tabs
  where it was, still open, as a Mac's board tab closing), `window.reopen`, and `chat.new`'s `place {groupId | boardTabId,
  sectionId}`. Each is made on the box (`editedAt` now) and every viewer gets the windows. A
  group's tabs stay side by side: a tab moved inside another group's run joins it, one moved out of
  its own group's run leaves it, and `group.set` with no group puts the tab after its old group.
- `chat.reminder {chatId, reminder?}` sets a box chat's reminder, or clears it (and its dot).
- A current Mac says `layout-authority` in its `hello` caps, a current phone in its KoreNet
  session's `linkCaps`. A device whose caps lack it gets `invalid` with "update Kore on this
  device" for those layout commands (D17); its chats work as before.

Before the switch, these commands are refused (`invalid`): each Mac lays out box windows.

From the switch on, a box chat's Arsenal is the box's for its own windows and reminders (S6c), by
the Mac's rules and in its words:

- What `kore_new_chat`, `kore_open_chat` and `kore_fork` open goes in the box window of its folder:
  where `to` says (`start`, `end`, `before:` or `after:` a tab or group), else just after its
  opener's tab (past the opener's group), past the tabs and groups that opener made there already;
  then into the group `group` names, joined or made (`madeBy` the opener). A user's group may take
  a tab; nothing of the user's moves. A chat whose folder had no window open makes it on the box
  (D3); a viewer shows it when the user opens it, and nothing is sent to open it.
- `kore_arrange` arranges the caller's own box window (a user's group changes only with `asked`),
  and answers with the strip in one line; `show` brings the tab forward on the Mac the window is
  shown on, if any. `kore_show_tab` stays the Mac's. `kore_list_chats` gives a box window's
  `groups` with their maker (`by`: a chat's short id, or `user`).
- `kore_remind`, `kore_remind_clear` and `kore_reminders` for box chats are answered on the box,
  in the chat's slot: the caller's own at any tier (Off too), another's at Own and up within its
  reach; the user's reminder no agent changes.

An older Mac's (one without `layout-authority`) explicit acts are translated: a `chat.new` whose
`place` names a group of its own opens the chat at the end of the box's window. Its tier and
opener writes stay as S1 decides (a raise without the box's revision, an opener on an older
take-over generation, aren't taken), and its layout commands are refused (above).

A window closed by a box chat's Arsenal is kept first as one batch of exactly the chats checked
(`close-batch.json`). A close a restart cut short finishes at the next start; a batch that can't
be saved stops the close before anything is closed.

A chat's reminder goes with it in `ChatSettings.reminder {at, note?, by?}` on a move, a cut and a
send back, never on a copy. The box keeps it in the chat's record, dormant, until it shows its own
reminders.

From the switch on, the box keeps one reminder slot per chat, in its record with a generation
that each set and clear moves on (a cleared slot keeps it). A slot fires once at its instant
(`at`; `zone` names where it was set, for its label only): the fire is written as `firedAt` before
it's said, so a restart never fires it twice, and one fired over a minute late (the box was down)
is `late`. It's a dot only, in the chat's `meta.reminder` to every viewer, never in History. One
journal line per set, clear and fire. Before the switch nothing fires and `meta.reminder` is
absent.

Also from the switch, the box keeps its chats' asks of each other in `asks.json`: each kept before
it goes, its asker's reach checked again at delivery (`withdrawn` if lowered since), ended
`answered`, `expired` (30 minutes), `gone` (a chat closed), `cancelled` (its asker rolled back
past the turn it was asked in) or `interrupted` (open when the box stopped, marked at the next
start). Until then box chats' asks go to the Mac.

The box answers those asks itself (S6c, F16), by the Mac's rules (`ArsenalAsks`) and in its words:
`kore_ask` to a box chat by its id (one the box doesn't have is the Mac's), at Own or above in the
asker's window and Workspace in another, never while the asker is answering one (one hop), 20 an
hour; held until the asked chat's work has ended and nothing is held for it (`when: now`: at
once), then sent as its next message, "From <asker> · Arsenal", with how to answer for its agent
only. `kore_reply {ask, text, path?}` answers it (`path`: a file in the replier's own folder, by
fetch's rules, into the asker's `.kore/inbox/`); the answer is a line in the asker's chat and
goes to `kore_wait {ask}` (`answered`, `expired`, `gone`, `withdrawn`, `cancelled`,
`interrupted`, or `waiting` at its timeout). An ask to or from a Mac's chat stays the Mac's.
