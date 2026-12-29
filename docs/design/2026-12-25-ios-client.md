# A native iOS client — 2026-12-25

| 字段 | 说明 |
|---|---|
| 文档类型 | 设计文档 |
| 创建日期 | 2026-12-25 |
| 最后更新 | 2026-12-27 |
| 状态 | 实现中（phases 1–5 done; 6–7 open） |
| 对应代码版本 | `8e968e6` |
| 待决事项 | [Open questions](#open-questions) |

FleetView gets an iPhone app: the board, a card's chat, its terminal, the PM and the rest, as native
SwiftUI — not the web dashboard in a wrapper. The web dashboard stays; nothing in it is removed.

## Why

The phone already reaches FleetView through Safari, and most of what the app needs exists as HTTP.
What Safari cannot give is the part that makes a phone pleasant:

- **The connection survives the phone.** iOS suspends a backgrounded tab, kills its long polls and
  hands it back with stale state; switching Wi‑Fi to cellular, or Tailscale coming up, leaves the page
  pointed at an address that no longer answers. The slow-link work
  ([2026-11-13](../问题与修复/2026-11-13-web-chat-slow-link.md)) made each request survive a bad link;
  it cannot make the page notice that the *route* changed. A native client can (`NWPathMonitor`), and
  can pick between the LAN and the tailnet itself.
- **A terminal you can use with a phone keyboard.** ttyd's xterm.js in an iframe has no key bar,
  selection that fights scrolling, and it is parked after 30 s on the chat tab and reloaded on return.
- **Telling you when a card needs you**, without the page being open — notifications, and later
  push. (Push needs a paid developer account; see [Without a paid account](#without-a-paid-developer-account).)
- **Being the phone's**: share sheet in and out, dictation, haptics, Keychain, opening instantly from
  a cache when there is no network.

Wrapping the web page (WKWebView) would have bought the first point cheaply and none of the others
well. The user chose fully native (2026-12-25), accepting the cost below.

### The cost, stated up front

The PM's UI is written once, in `WebDashboardPage`, on purpose ([PM card](2026-11-11-pm-card.md)).
A native app writes the board, chat, PM, triggers and files a second time. Every new web feature then
has two homes. To keep that bearable:

- **The server owns behaviour, the clients only draw.** Anything that is logic — what a status means,
  which options a prompt has, the incremental conversation anchor, the +N −M of an edit — stays on
  the server (it mostly is already: `info.options`, `info.anchor`, `stat`). A client that has to
  re-derive something is a sign the server should send it.
- **One set of wire types**, used by the server to encode and the app to decode
  (`FleetViewClient`, below), so the two cannot drift silently.
- The web page is the reference. A feature lands on the web first unless it is phone-only.

## Constraints that shaped this

From the code as it is at `8e968e6`:

- **There is no authentication.** Any host that reaches the port can type into any terminal, write
  files and run triggers; ttyd listens on every interface, writable (`RemoteServer.swift:123`). The
  `fv_ws` cookie is audit attribution only. Today that is "the LAN and the tailnet are trusted".
  A native app is the moment to stop relying on it — an app is easy to give a credential to.
- **Plain HTTP/1.1 on Network.framework**, no TLS, no WebSocket, no SSE. Every mutation is a GET
  with a query string. Long polls with ETags exist for `/state` and `/conversation` and are what the
  web page relies on.
- **There is no terminal byte stream** other than ttyd's own WebSocket protocol on a per-card port
  (7681+). `/capture` is a snapshot; `/type`, `/key`, `/scroll` write through `tmux send-keys`.
- **No Bonjour advertisement.** `machine.host` is the `LocalHostName`, so `<host>.local` resolves by
  mDNS, but nothing announces "a FleetView is here".
- **No "error" status.** `TermStatus` is `closed|shell|idle|working|needsYou|exited`; API errors are
  found only by `project-manager check` regexing a capture.
- **Headless parity** (CLAUDE.md): everything the app talks to has to work on the headless Mac mini,
  so it all lives in `WebServer` / `AppState`, never in a window.
- **Don't launch the app to test.** Server work is verified with `swift build`, the test executable
  and a scratch instance on a scratch home (see [Verification](#verification)); the user deploys.
- Xcode 27.3 and the iOS 27.3 SDK are installed (`Package.swift`'s comment that this Mac has only
  Command Line Tools is out of date — `swift test` may work now; not changed by this plan).

## Decisions

| | Decision | Rejected |
|---|---|---|
| UI | Native SwiftUI, iOS 18+, `@Observable` | WKWebView shell (cheap, but none of the phone wins); cross-platform frameworks |
| Wire types | New Foundation-only target `FleetViewClient`, shared by server and app | Hand-written mirror types in the app |
| Reach | LAN first, Tailscale second, chosen and re-chosen by the app; a relay later | Port forwarding / Tailscale Funnel (public, and there is no login yet) |
| Auth | Per-device tokens issued by QR pairing; accounts later, on top | Shared password; accounts first |
| Live updates | One WebSocket per Mac as a **doorbell** ("state changed", "card X's chat changed"); data still fetched over the existing HTTP endpoints with ETags | A full event-sourced stream with sequence numbers |
| Terminal | WebSocket carrying raw PTY bytes of a `tmux attach`, drawn with SwiftTerm | ttyd in a web view; tmux control mode (`-CC`) |
| WebSocket | Hand-rolled upgrade + framing on the existing port, in `HTTPConnection` | A second listener with `NWProtocolWebSocket` (a second port to find, open and secure) |
| Push | Designed now, enabled when there is a paid account (APNs); ntfy as an opt-in stopgap | — |

Reasons for the ones that are not obvious:

**A doorbell, not an event stream.** The HTTP side already knows how to answer "what changed since
this" — the ETag on `/state`, the `after=<anchor>` on `/conversation`, 304 when nothing did. A stream
that re-encoded all of that as events would be a second, harder protocol to keep correct, with its own
resume logic. The doorbell only has to say *which* resource to re-fetch; resuming after a drop is
"re-fetch everything I'm showing with the ETags I have", which is a handful of 304s. If the socket is
lost, the app falls back to the long polls it would have used anyway, so the doorbell is an
optimisation that cannot make anything wrong — only late.

**The terminal is `tmux attach` under a PTY**, which is exactly what ttyd does, minus ttyd. tmux makes
reconnecting free: a new attach redraws the whole screen, so a dropped socket costs a redraw, not
state. Resizing is `TIOCSWINSZ` on the PTY. Note `window-size latest` in `FV.tmuxConf`: the most
recent client sets the window size, so typing on the phone narrows the desktop window until the
desktop types again — the same as ttyd today. The app should send its size only when the terminal tab
is in front, and a later option could attach read-only/`ignore-size` for viewing.

**Hand-rolled WebSocket.** `NWProtocolWebSocket` on a listener applies to every connection on it and
does not route by path, so it would mean a second port. The handshake is one SHA-1 (CryptoKit's
`Insecure.SHA1`) and the framing is ~150 lines; keeping one port keeps "which address and port is my
Mac" a single question, which is what the connection manager has to answer reliably.

## Architecture

```
iPhone                                              Mac (desktop or headless)
┌──────────────────────────────────────┐            ┌──────────────────────────────────────┐
│ SwiftUI views (board, chat, term, PM)│            │ WebServer (one port, 8080…)          │
│        │ observe                     │            │  ├ existing HTTP endpoints (+ auth)  │
│ FleetStore (per Mac, @Observable)    │            │  ├ /pair, /devices                   │
│  ├ cache (Caches/, JSON)             │  HTTP+WS   │  ├ /stream   WS doorbell             │
│  ├ APIClient  ─────────────────────────────────────►├ /term?id=  WS ⇄ PTY ⇄ tmux attach │
│  └ Connection (route race, health)   │ LAN or     │  └ Bonjour _fleetview._tcp           │
│        uses FleetViewClient types    │ Tailscale  │ AppState / RemoteServer / tmux       │
└──────────────────────────────────────┘            └──────────────────────────────────────┘
```

### `FleetViewClient` (shared Swift package target)

Foundation only, `platforms: [.macOS(.v14), .iOS(.v18)]`.

- **Wire types**, `Codable`, moved out of the server so the server encodes with them:
  `WebSnapshot` and its nested types (`WebServer.swift:10-120`), `ConvMsg`/`ConvInfo`
  (`Conversation.swift:19-82`), the `/type?wait=1` outcome (`Submit.swift:22`), `/files`, `/browse`,
  `/commits`, `/triggers`, `/manager*`, `/fleet-triggers`. Moving them is mechanical but touches the
  encoder's key order: the ETags depend on sorted keys, which stays as is.
  Every field the app reads that an older server might not send is Optional — the app will talk to
  FleetViews that have not been updated yet.
- **`APIVersion`**: `/state` gains `api: Int` (Optional on the wire). The app degrades by version
  (no `/stream` → long polls only; no `/term` → `/capture` + `/key`).
- **`APIClient`**: typed calls over `URLSession`, `Authorization: Bearer`, `User-Agent:
  FleetViewMobile/<ver>`, gzip, ETag memory per URL, long-poll helper with the web page's
  "deadline for silence, not for the whole reply" rule.
- **WebSocket frame codec**, shared by the server's upgrade and the app's tests.

### Server additions

1. **Pairing and device tokens.**
   - `~/.fleetview/devices.json`: `[{id, name, model, tokenHash (SHA-256), created, lastSeen,
     revoked?}]`. The token itself is never stored on the Mac.
   - The Mac shows a QR code (desktop: a sheet from the gear menu; headless: `project-manager pair`
     prints it in the terminal) encoding
     `fleetview://pair?m=<machine.id>&n=<name>&h=<host>&l=<lan>&t=<tailscale>&p=<port>&c=<code>`.
     The code is one-time, 6–8 chars, valid for 5 minutes.
   - `POST /pair` `{code, deviceName, model}` → `{token, deviceId, machine}`. Wrong codes are rate
     limited.
   - `GET /devices`, `POST /devices/revoke?id=` — listed in the gear menu too.
   - **Enforcement** is a setting, `requireAuth`, off at first (see open questions). With it off, a
     token only attributes requests to a device in the audit log. With it on, every request needs a
     valid token, except from loopback (hooks, `project-manager`, `fleetview-send` all run on the
     Mac) — browsers pair by opening the QR's URL, which sets a cookie carrying a device token.
   - **ttyd** has no way to check our token. With `requireAuth` on it must bind loopback only and be
     reached through the server (or retired — the app no longer needs it; the web page still does).
2. **`/stream` — the doorbell** (WebSocket). After connect, server sends
   `{"t":"hello","api":N,"machine":{…}}`, then events:
   `{"t":"state","etag":"…"}` (the `/state` ETag changed), `{"t":"conv","id":"…"}` for cards the
   client subscribed to (`{"t":"sub","ids":[…]}`), `{"t":"files"}`, `{"t":"pm"}`, and
   `{"t":"attn","id":"…","status":"needsYou|idle|exited","name":"…","prompt":"…"}` for
   notification-worthy transitions (the same transitions `PMCoordinator.enterStatus` reports).
   Server pings every 15 s; a client that misses two reconnects.
   The `/state` ETag is computed once per change, not per client — a change notification is cheap.
3. **`/term?id=&cols=&rows=` — the terminal** (WebSocket). Binary frames both ways: output bytes
   from the PTY; input bytes to it. Text frames for control: `{"t":"resize","cols","rows"}`. The PTY
   runs `tmux -L fleetview -u attach -t fv_…` (the same command ttyd runs); closing the socket kills
   only that client, never the session. Works headless as is.
4. **Bonjour**: advertise `_fleetview._tcp` with a TXT record `{id=<machine.id>, api=N}` so the app
   can find Macs on the LAN and re-find one whose IP changed. Pairing still needs the code — being
   on the LAN is not trust.
5. **Mutations accept POST.** Today `/type` carries the prompt in the query string (logged, size
   bound by the header limit). The app sends `POST` with a body; GET keeps working for the page and
   the CLI.
6. **Later:** TLS (below), APNs, an `error` status derived on the server (the `check` regex moved into
   the app, run on a status change rather than on demand).

### The connection manager (the part that has to be excellent)

Per paired Mac the app keeps `{machineId, name, port, token, routes}` where routes are, in order of
preference: Bonjour-resolved address, `<host>.local`, last LAN IP, Tailscale IP (and later a relay
URL).

- **Race, don't sequence.** On launch, on foreground, and whenever `NWPathMonitor` reports a path
  change, probe every route with `GET /ping` at once; take the first that answers **and whose
  `machine.id` matches** (a DHCP-reassigned LAN IP can be someone else's Mac). Prefer LAN over
  Tailscale if both answer within ~300 ms of each other. `/ping` never waits on the main actor, so
  it measures the link, not the app.
- **One live socket per Mac** (`/stream`), heartbeat as above. On loss: exponential backoff from
  0.5 s to 10 s with jitter, re-race routes after the second failure, and meanwhile keep the long
  poll going so updates do not stop.
- **Foreground is a hard reset**: iOS may have frozen the process for hours; every connection is
  presumed dead, the route is re-raced, everything on screen is re-fetched with its ETag.
- **Background**: close the socket after the ~30 s iOS allows, so the Mac does not hold a dead peer.
- **The UI says what is true**: a small pill — Connected (LAN) / Connected (Tailscale) / Reconnecting /
  Offline, showing cached data since <time>. Never an endless skeleton.
- **Sends are idempotent**: `/type?wait=1&nonce=<uuid>` already deduplicates repeats for 10 min, so
  the app retries a send across a reconnect without ever typing twice. A send composed offline is
  queued and shown as such, sent when connected, and can be cancelled.
- **Cache**: last `/state` and the last ~200 messages of the last ~20 opened cards, as JSON files in
  `Caches/` keyed by machine. The app opens on the cache instantly and replaces it when fresh data
  lands.

iOS specifics: `NSLocalNetworkUsageDescription` and `NSBonjourServices: [_fleetview._tcp]` (iOS asks
for local-network permission the first time); `NSAppTransportSecurity.NSAllowsLocalNetworking`
covers `.local` names and IP addresses over plain HTTP, which includes the Tailscale `100.x` address.
Tailscale on iOS is a VPN and takes the single VPN slot; the app does not need it at home.

### The app

Tabs: **Board**, **Inbox**, **PM**, **Files**, **Settings**.

- **Board** — projects as sections, cards as rows: status dot, name, agent, last prompt, running/idle
  clock (computed locally from the snapshot, like the web page does after a 304), tokens. Needs-you
  first. Swipe: mark, hide/show, close, remove (confirmed). Pull to refresh re-races routes. Switch Mac
  from the title.
- **Card** — segmented Chat | Terminal | More.
  - *Chat*: native transcript; tool calls as compact rows by `cat` (expand fetches the full call —
    `slim=1` + lazy load, as the web does); edits with +N −M; images; thinking collapsed; compact
    markers; older pages on scroll-up (`before=`). When `info.options` is present, the options are
    buttons above the composer; when `pendingTool` is set, a run bar with Stop (Esc).
  - *Composer*: multi-line, dictation, the quick commands (`notes`) as chips, attachments (photo,
    file → `POST /upload` → path inserted), send with the `wait=1` outcome shown (typed / submitted /
    stuck → "press Enter"), the `cut` prompt offered back after Esc, rewind to an earlier prompt.
  - *Terminal*: SwiftTerm view on `/term`; an accessory key bar (Esc, Tab, ⌃, arrows, ⌃C, PgUp/PgDn,
    Enter), pinch to change font size, selection and copy, hardware keyboard support.
  - *More*: triggers (agent's), commits and uncommitted files, files under the card's cwd, ask a side
    question (`/ask`), session tree later.
- **Inbox** — the attention list: every card that needs you, finished since you last looked, or
  exited; a notification opens the card here.
- **PM** — the PM's chat (same chat view) and its side threads (`/manager/thread`, `/manager/ask`).
- **Files** — what agents sent to the phone (`/files`), opened with Quick Look, shared out; plus a
  project browser (`/browse`, `/read`, markdown editing with `/save`'s version check).
- **Settings** — paired Macs (routes, last seen, unpair), notifications, appearance.
- **Share extension** (phase 5) — send a photo, file, URL or text from any app into a chosen card.

### Without a paid developer account

Free provisioning (Personal Team) works for the user's own iPhone, built from Xcode; the install
expires every 7 days and must be rebuilt. No APNs, no TestFlight, no App Groups on some setups
(which the share extension needs to hand the token over — it can fall back to asking).

So until there is an account:
- **Local notifications** from `attn` doorbell events while the app is in the foreground or in its
  brief background window, and on returning to the foreground ("3 cards finished while you were
  away").
- **Optional ntfy**: a setting on the Mac that posts `attn` events to an ntfy topic (ntfy.sh or a
  self-hosted server); the ntfy app shows them. Off by default — it sends card names and prompts
  through a third party.
- With an account later: the Mac holds a `.p8` key and sends APNs itself (no relay needed for push),
  actionable notifications (Approve / Deny for a permission prompt → `/type?text=<n>`), Live
  Activities for running cards, TestFlight.

### Login, later

Device tokens are the foundation. Accounts sit on a relay (below) and **issue** device tokens; a Mac
trusts the relay's signature instead of only its own pairing. Both kinds of login the user asked
for — Sign in with Apple and own accounts (email + password or passkey) — go through the relay.
Nothing in the app changes except where the token comes from.

### A relay, later

For reaching the Mac without Tailscale: a small server both sides connect out to; the Mac keeps one
outbound WebSocket and the relay forwards authenticated requests to it. It is also where accounts and
cross-Mac push would live. Alternative: Cloudflare Tunnel with Cloudflare Access as the login — less
to run, but traffic and identity go through Cloudflare. Decided when we get there; the app's route
list just gains one entry.

### TLS

On the tailnet traffic is already encrypted; on Wi‑Fi it is not, and with tokens a sniffer on the
same Wi‑Fi could take one. Plan: the Mac generates a self-signed certificate once, the QR carries its
SHA-256 fingerprint, the app pins it (`URLSessionDelegate`), and the server offers TLS on the same
port by peeking at the first byte (0x16 = TLS handshake). Browsers would see a certificate warning,
so the plain-HTTP path stays for them. Phase 2b — not needed to start, needed before `requireAuth`
means much on a shared network.

## Phases

Each phase ends with something usable and verified; nothing in the web page is removed by any of them.

1. **Foundations** — `FleetViewClient` target with the wire types moved in (server encodes with them,
   byte-identical output checked); `api` in `/state`; device pairing (`/pair`, `/devices`,
   `devices.json`, QR on desktop and `project-manager pair` headless), tokens accepted and logged,
   `requireAuth` setting (off). Xcode project generated by xcodegen from `iOS/project.yml`, depending
   on the local package: pairing by QR, the Macs list, a read-only Board from `/state` with long polls, the
   connection manager (race, path monitor, foreground reset, pill), the cache.
2. **Stream** — WebSocket upgrade/framing in `HTTPConnection`; `/stream` doorbell; Bonjour advert;
   the app switches to it with long-poll fallback. 2b: TLS with a pinned certificate.
3. **Chat and composer** — the Card chat, composer, options, stop, uploads, quick commands, rewind,
   Inbox, local notifications. This is where the app becomes the way to use FleetView from the phone.
4. **Terminal** — `/term` PTY bridge on the server; SwiftTerm view with the key bar. (Riskiest single
   piece; could be pulled before 3 if the chat turns out simpler than expected.)
5. **Everything else** — PM and side threads, Files (outbox and browser, markdown save), triggers
   (agent and fleet), commits, archive/restore, share extension, ntfy option.
6. **With a developer account** — APNs, actionable notifications, Live Activities, TestFlight.
7. **Reach and identity** — relay or Cloudflare Tunnel; accounts (Sign in with Apple + own), tokens
   issued by the relay.

## Progress

**Phase 1** (2026-12-25):

- `FleetViewClient` (shared): `WebSnapshot` moved in, `api` in `/state`, `PingReply` (`/ping` now
  carries `id` and `api`), pairing types and the `fleetview://pair` link, `Route` / `PairedMac`
  (candidates, refresh), `RouteRace`, `Backoff`, `MacConnection`, `APIClient`.
- `FleetViewAuth` (server): `DeviceRegistry` — codes, token hashes, `devices.json`.
- Server: `/pair`, `/pair/offer`, `/pair/cancel`, `/devices`, `/devices/revoke` (all but `/pair`
  loopback only); bearer tokens attributed in the audit log, nothing refused; the desktop's
  pairing dialog (from the web-link dialog); `project-manager pair` / `devices`.
- App: pairing by QR (in-app scanner, or the system Camera via the `fleetview` URL scheme) or by
  typing address + code; tokens in the Keychain; Macs list; per-Mac `BoardStore` (long poll over the
  current route, restart on route change, reconnect on failure, unpaired on 401); `NWPathMonitor` and
  scene phase drive reconnects; board cache; connection pill; read-only board and card detail.
- Checked: 226 tests (`swift run FleetViewAuditTests`), including a round trip of a real `/state`;
  the app builds for the simulator with Swift 6 strict concurrency and no warnings. Not yet run end to
  end against a server built from this tree — see the note on the Metal toolchain below.

**Build note.** With Xcode 27.3 selected, `swift build` of the app target needs Xcode's Metal
toolchain (SwiftTerm ships a `.metal` shader) — `xcodebuild -downloadComponent MetalToolchain` (no
sudo needed; it fails with "Failed fetching catalog" inside a network sandbox). Without it the build
fails at SwiftTerm even on an untouched tree. Installed on 2026-12-25; the full tree now builds.

**Phase 2** (2026-12-26, `ios-client/phase-2-stream`):

- Hand-rolled WebSocket upgrade + framing in `HTTPConnection` on the existing port; `/stream`
  doorbell: `hello` (carries `api`), `state`, `conv` (after `sub`), `attn`; server ping every 15 s.
- Bonjour `_fleetview._tcp` advertised with TXT `{id, api}`.
- App side used long polls only; that gap is closed in phase 3 below.

**Phases 3+4** (2026-12-27, `feat/ios-phases-3-5`):

- Shared wire types: conversation types (`ConvMsg`/`ConvEdit`/`ConvImage`/`ConvOption`/`ConvInfo`/
  `ConvResult`/`TypeOutcome`) moved into `FleetViewClient`, server encodes with them — byte-identical
  output pinned by fixed-string encode tests, so ETags and the web page are unaffected.
- Mutations accept POST: `/type`, `/key`, `/action` merge a JSON body into the query params (body
  wins); GET unchanged for the page and CLI. `APIClient` gained typed methods (`conversation`,
  `conversationImage`, `type` POST + `typeGet`, `key`, `upload`, `capture`, `action`, `rewind`) with a
  shared per-URL ETag store, plus an async `StreamClient` on `URLSessionWebSocketTask`. `/stream`
  gained `files` and `pm` events. `FleetAPI.version` = 2.
- `/term` (WebSocket): `TermBridge` (forkpty) runs
  `tmux -L fleetview -u attach -f ignore-size -t fv_<id>` (tmux 3.8 supports the flag; older tmux
  omits it); `takeover=1` drops the flag so the phone sets the size. Binary frames are raw PTY bytes
  both ways, text frames `{"t":"resize","cols","rows"}` via TIOCSWINSZ. PTY I/O on a dedicated serial
  queue, never the main actor. Closing the socket kills only that attach client, never the session —
  verified by a scratch-socket integration test (`tmux -L fv-test-*`, never the production socket).
- App: `ChatStore` (anchor incremental + `before=` paging, slim→full tool expansion, images, option
  buttons, pendingTool Stop, `POST /type?wait=1` with nonce-deduped retries, rewind, `/upload` →
  insert path, cut-prompt offer), `StreamStore` (doorbell → ETag re-fetch; long polls stay as the
  fallback, so updates never stop; backoff 0.5–10 s + route re-race; foreground hard reset; ~30 s
  background close; connection pill), `Notifier` (local notifications from `attn` + "N cards finished
  while you were away" + deep links), `NWBrowser` Bonjour browse feeding candidate routes, Inbox tab,
  card Chat | Terminal | More, chat views, and the terminal: SwiftTerm over `/term` with an
  accessory key bar, pinch font size, and Take over (re-attach `takeover=1`, resize only while the
  tab is in front). Tabs: Board / Inbox / Settings. `iOS/project.yml` pins SwiftTerm like the root
  package.
- Checked: `swift build`; 270 tests (`swift run FleetViewAuditTests`) incl. real-`state.json`
  round-trips and the scratch-tmux `/term` test; app builds for the simulator with Swift 6 strict
  concurrency, zero warnings.

**Phase 5** (2026-12-27, same branch):

- `FleetViewClient` gained Codable wire types for `/manager*`, `/files`, `/browse`, `/read`, `/save`,
  `/triggers`, `/fleet-triggers`, `/commits`, `/writers`, `/repo`, archive/restore; the server encodes
  with them via a shared sorted-keys encoder (`FleetWire`), pinned byte-for-byte by tests. `/files`
  stays a raw passthrough — its meta is written by the external `fleetview-send`, so its ETag must
  stay over the raw bytes.
- ntfy (opt-in, off by default): an Optional `ntfy: {topic, server?}` field in `state.json`
  (absent = off), set over `POST /ntfy` with a JSON body (`{"topic":…,"server":…}`, `{"off":"1"}`
  to clear; `GET /ntfy` only reports the setting — the keys are honored from the body alone, so a
  cross-site form POST with them in the action URL's query string cannot repoint the hook), and
  posted from the `StreamHub` `attn` path — so it works headless — fire-and-forget with its own
  queue and timeouts. Tested against a copy of a real `state.json` and a stub HTTP server; no
  third-party calls in tests.
- App: PM tab (chat + side threads via `/manager/thread`, `/manager/ask`), Files tab (outbox with
  Quick Look/share + `/browse` project browser + markdown editing with `/save`'s version check and
  409 conflict), card More tab (agent triggers, commits + uncommitted files, files under the card's
  cwd, `/ask` side question), fleet triggers ⚡ on the Board toolbar, archive view + swipe
  archive/restore. `files`/`pm` doorbell events drive tab badges.
- Share extension: skipped — free provisioning (placeholder bundle id, no team) cannot grant the
  App Groups entitlement the token handoff needs; revisit with a paid account (phase 6).
- Checked: `swift build`; 320 tests (`swift run FleetViewAuditTests`), incl. env-gated real-file
  wire round-trips; app builds for the simulator, zero warnings.

## Verification

- **Server**: `swift build`; new tests in `Tests/FleetViewAuditTests` for the WebSocket codec
  (RFC 6455 vectors), pairing (code expiry, rate limit, hash-only storage), auth (loopback exempt,
  revoked token refused), and wire-type round-trips decoded from a **real** captured `/state` and
  `/conversation` (an empty board proves nothing — same rule as `state.json`). Byte-identical
  `/state` before/after moving the types, so ETags and the web page are unaffected.
- **A scratch server, not the production app**: a second instance would steal hook events, so
  end-to-end checks run FleetView headless with `CFFIXED_USER_HOME=<scratch>` on a different port and
  no hooks installed — to be confirmed that this does not touch the real `~/.claude`/`~/.codex` hook
  setup before relying on it.
- **App**: `xcodebuild` for the simulator; unit tests for the connection manager with a fake network
  (route race, id mismatch, backoff, foreground reset); SwiftUI previews fed by captured JSON; on the
  device, the checks that matter: walk out of Wi‑Fi range mid-chat, toggle Tailscale, lock the phone
  for an hour, airplane mode and back — the pill must be right and nothing typed twice.
- Deployment stays the user's: `./scripts/package_app.sh --install` for the Mac side.

## Open questions

Decided 2026-12-25 (1–3 on the recommendations below, accepted by the user):

1. ~~`requireAuth` default.~~ **Off in phase 1, on in phase 2.** Phase 1 issues tokens and logs them
   but refuses nothing, so the app is proven without locking out the tablet or the CLI. Phase 2 adds
   browser pairing (the QR's URL sets a cookie) and then turns it on; loopback is always exempt.
   Not gated on TLS: the tailnet is already encrypted and home Wi‑Fi is the smaller risk; TLS is 2b.
2. ~~ttyd's future.~~ **Replaced by `/term`.** Phase 4 builds `/term` for the app; then, as its own
   step, the web page's terminal moves to xterm.js on `/term` and ttyd is retired. ttyd is the one
   unauthenticated writable path that `requireAuth` cannot close, and one terminal path means one set
   of reconnect bugs and no per-card ports. Until then ttyd stays as it is — binding it to loopback
   would break the web terminal on the phone and tablet.
3. ~~Phone resizing the desktop terminal.~~ **View without resizing; take over on request.** The
   phone attaches with `tmux attach -f ignore-size` and shows the desktop-sized screen, zoomable;
   a "Take over" button re-attaches without the flag so the phone sets the size, and leaving the tab
   gives it back. Claude and Codex redraw on every width change, so a phone that resizes on each
   glance garbles the desktop window; on the phone the chat is the everyday view.
4. ~~Where the Xcode project comes from.~~ **Decided 2026-12-25: xcodegen.** `iOS/project.yml` is
   committed; the generated `iOS/FleetViewMobile.xcodeproj` is not (ignored) — run
   `cd iOS && xcodegen` after a pull or after adding a file. A hand-written `project.pbxproj` was
   rejected: unreadable diffs and merge conflicts on every added file.
5. **Bundle id** — the user will provide it. Until then it is a placeholder in one place,
   `BUNDLE_ID_PREFIX` in `iOS/project.yml`.
