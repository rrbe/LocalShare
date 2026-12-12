# LocalShare Architecture

> Native single-window macOS app: choose a folder, show a QR code, and let phones on the same Wi-Fi—or an explicitly enabled browser-only remote endpoint—browse it read-only. Guest upload is available on LAN; file and text sharing can use the optional internet relay. Receiving text has independent LAN and internet permissions, both off by default.

This is the **current architecture reference**: core constraints, project structure, important design decisions, and implementation notes for anyone continuing work after `git pull`. Related documents: visual design specification in `DESIGN.md`; release/version workflow in `CLAUDE.md`.

---

## 0. Core Rule: No External Package Dylibs

The typical crash this project avoids is an arm64 binary that **misses a dynamic library at runtime** because it links to a package-external `.dylib`, for example under `/opt/homebrew/...`, which is absent on another Mac. The rule means: **the app must not depend on libraries that are missing on a clean machine**.

- System frameworks are allowed. Pure Swift third-party dependencies, such as Swifter, are built from SPM source and statically included in the executable.
- **Relaxed since 0.3**: Sparkle, required for automatic updates, is distributed only as a binary framework containing a dynamic library, XPC service, and helper app. It is allowed only when referenced through `@rpath` and bundled inside `.app/Contents/Frameworks/`. It travels with the app and is self-contained, so it avoids the external-library failure mode.
- **Acceptance rule**: any dylib outside the `.app` bundle is forbidden. Absolute paths such as `/opt/homebrew` and `/usr/local` are never allowed. Only `@rpath` references are accepted, and the corresponding framework must exist in `Contents/Frameworks/`. `build.sh` and CI both enforce this by filtering system libraries and checking that all remaining dependencies are bundled frameworks.

---

## 1. Locked Design Decisions

| Area | Decision |
|---|---|
| Platform | macOS only, native `.app`, Apple Silicon first |
| Network | Same Wi-Fi / LAN by default; optional user-enabled Tailscale access or self-hosted LocalShare Server with one outbound WebSocket; no receiver app is required |
| Stack | Swift / SwiftUI Client plus a separate Go Server; the app uses system frameworks and has no package-external runtime dylibs |
| HTTP server | Swifter from SPM source for local serving; the self-hosted Go Server provides the remote control plane and data relay |
| Share model | Three shapes: single folder -> mobile-friendly directory listing, serving `index.html` directly when present; single file -> scan opens the file and sibling files are not exposed; multiple files/folders -> synthetic virtual root listing selected items, with the first path segment mapped to a real URL. All shapes block directory traversal, each item using its own root |
| Auth | Every share action creates a random token embedded in the LAN QR URL as `?t=...`; first visit validates it and sets a session cookie. An optional short access code can exchange for that cookie at `/ls/join`, with per-client rate limiting. Remote mode uses separate high-entropy device and share tokens. Changing, stopping, or switching access-code mode rotates the applicable share credentials immediately |
| Protocol | LAN and Tailscale use plain HTTP. Remote mode uses the Server's HTTP/WebSocket relay, and the self-hosted Server can terminate TLS when configured with a certificate and key |
| QR code | Uses the selected available address from the LAN, Internet, or Tailscale group. Enabling a network preserves the current selection; losing it falls back to the first available address. CoreImage `CIQRCodeGenerator` generates the authenticated URL; access-code mode changes the displayed address only |
| GUI | Single window: functional home screen with drag/drop and picker, Text Transfer entry, and Recent Shares; file ticket, Text Transfer, Settings, and History are secondary pages with back navigation |
| Lifecycle | Cold launch does **not** replay the last share or remote switch. The app starts on the home screen; the last share remains in Recent Shares for one-click restart. Closing the window does not quit; process and server continue running, and menu bar activation restores the previous screen. Ports are selected automatically; an enabled remote agent stops on app quit |
| Distribution | Xcode ad-hoc signing. The first Gatekeeper approval is handled manually and then remembered by macOS |
| Automatic updates | Sparkle bundled through `@rpath`; background checks, user-confirmed update prompt, EdDSA trust chain independent of ad-hoc code signing and notarization |
| Sandbox | App Sandbox is off because this is internally distributed and must read arbitrary user-selected folders |
| Internationalization | Simplified Chinese + English strings compiled into the binary, not resource bundles. Two language domains are independent: native app follows Settings; web UI is selected per request from browser `Accept-Language` |

---

## 2. Project Structure

```text
LocalShare/
  Package.swift            # swift-tools-version:5.9; Swift 5 language mode for relaxed concurrency checks
  Package.resolved         # Swifter pinned at 1.5.0
  build.sh                 # swift build -c release -> assemble .app -> ad-hoc sign -> dist/
  bundle/Info.plist        # Static .app Info.plist template: Sparkle feed/key and version placeholders
  bundle/ShareExtensionInfo.plist / ShareExtension.entitlements
                             # macOS Share menu extension metadata and sandbox permission
  README.md / README_CN.md # English default + Chinese
  CLAUDE.md                # Claude Code working guide; loaded from repo root
  DESIGN.md                # Visual design spec; source references use section numbers from this file
  docs/
    ARCHITECTURE.md        # This file
    REMOTE_SHARING_PLAN.md # LocalShare Server, pairing, relay, and client flow
  website/                 # Public VitePress documentation and screenshots
  Sources/LocalShare/
    App.swift              # @main EntryPoint: GUI / headless / CLI dispatch; LocalShareApp and AppDelegate
    AppState.swift         # @MainActor ObservableObject; single source of truth for shares, text, server, network, presence, persistence
    ContentView.swift      # Single-window SwiftUI composition: home + secondary pages
    Components.swift       # Ticket-style UI component library; receives Theme explicitly
    Theme.swift            # Color/theme generation for light/dark mode and selectable accent
    ShareSession.swift     # File selection, credentials, text and permissions
    Share.swift            # Stable virtual paths, file routing and traversal checks
    FileServer.swift       # Swifter middleware, authentication and HTTP responses
    ViewerPresence.swift   # Active visitors and background LAN name lookup
    Permission.swift       # Permission model and PermSummary copy derivation
    FileType.swift         # Extension classification, preview types, executable-document defang list
    DirectoryListing.swift # Mobile-friendly directory listing HTML; segment-encoded hrefs, hidden files omitted
    PreviewPage.swift      # Shared preview shell using same URL as the file
    MarkdownViewer / JsonViewer / CsvViewer  # Preview cards; Markdown uses vendored marked; JSON/CSV are zero-dependency
    MarkedJS.swift         # Vendored marked compiled as a Swift string constant
    SendTextPage / TextViewer  # Text Transfer: phone -> Mac send page and text preview shell
    RemoteAgent.swift      # Server pairing, Keychain device token, WebSocket relay, reconnect
    NetworkInfo.swift      # getifaddrs -> private IPv4 candidates, Tailscale IP, and .local hostname
    TailscaleInfo.swift    # optional CLI status probe -> Tailscale IPv4 + MagicDNS name
    ShareAddress.swift     # Available display and QR URLs for each network and page
    ShareAddressList.swift # unified LAN, Internet, and detected Tailscale entries + QR selection
    QRCode.swift           # CoreImage QR -> NSImage, plus terminal ANSI output
    Token.swift / Mime.swift   # Random token and extension -> MIME mapping with charset=utf-8 for text
    Lang.swift             # i18n string tables compiled into the binary: L / LStr / i18nJSON
    HeadlessServer.swift   # LS_HEADLESS=1 mode and CLI foreground mode
    CLI.swift / CLIInstaller.swift  # argv parsing, GUI forwarding, symlink installer
    Updater.swift          # Sparkle automatic update wrapper, constructed only in GUI path
  Sources/LocalShareShareExtension/
    main.swift / ShareController.swift  # Finder/System Share menu bridge; forwards file URLs to the host app
  Tests/LocalShareTests/   # XCTest pure-function tests: traversal, filename sanitation, multi-share keys, i18n, text
  tools/                   # Headless + curl smoke scripts: traversal, filenames, multiselect, upload defang, token 302, remote read-only, md links, language, text
  server/                  # Separate Go module: self-contained Control Plane and Data Relay binary
```

`@main enum EntryPoint` has three dispatch layers: `LS_HEADLESS=1` -> `HeadlessServer`; matching `CLI.parse` argv -> `CLI.run`; otherwise `LocalShareApp` (SwiftUI). All three paths share the same `FileServer`, which keeps request logic from forking.

---

## 3. Key Implementation Notes

### Swifter 1.5.0 API and Encoding Trap

- All request handling lives in **one middleware closure** that always returns a response and bypasses the router. `HttpResponse.raw(code, reason, headers, writer)` controls status, custom headers, and streamed file writes.
- **Double-encoded path bug**: Swifter's `HttpParser` leaves one layer of percent encoding in `request.path` before filesystem resolution. Always call `removingPercentEncoding`. Plain ASCII paths like `a.html` work either way, but `b%20c.txt` and Chinese filenames 404 without decoding. Traversal checks also use the decoded path, so `%2e%2e` is blocked.
- `.raw` has unknown body length and closes after send with no keep-alive. File responses therefore set **`Content-Length` explicitly**, which also gives phones progress information. This is sufficient for LAN static serving.

### FileServer Request Flow

1. **Network gate**: requests sourced from Tailscale's `100.64.0.0/10` range are rejected unless the persisted Tailscale setting is enabled. This check precedes every credential path, so disabling it immediately revokes tailnet access even for a valid token or Cookie.
2. **Access-code exchange**: when enabled, an unauthenticated browser navigation receives the built-in join page. `POST /ls/join` accepts the short code in the request body, rate-limits failures per client, and returns the normal `ls_token` Cookie plus a 302 to the current share entry. The code never appears in a URL or log. Non-browser requests and all other unauthenticated POSTs still receive 403.
3. **Token auth**: allow requests when either `?t=` or cookie `ls_token` equals the current token. Each request snapshots the token, share, text and permissions under one lock; an in-flight read or upload stays bound to its authenticated share. When `?t=` grants access, send `Set-Cookie: ls_token=...; HttpOnly`. Browser navigations with `Accept: text/html` then **302** to the clean URL without `?t=` so tokens do not stay in address bars or history. curl and `*/*` subresource requests do not trigger the redirect.
4. **Traversal guard**: `decoded -> strip leading / -> append to root -> standardizedFileURL.resolvingSymlinksInPath`. The result must equal the root path or have `root + "/"` as prefix; otherwise return 403. `standardizedFileURL` removes `..`; encoded dot-dot is blocked because decoding happens before normalization.
5. **Directories**: path without trailing slash gets 301 so relative resources resolve; `index.html` is served directly when present; otherwise `DirectoryListing` renders the listing with segment-encoded absolute hrefs, hidden files omitted, and a fixed parent row outside the root.
6. **Files**: MIME is inferred by extension, text types get `charset=utf-8`, and `FileHandle` streams in 64 KB chunks. Exception: browser navigation to `.md` / `.json` / `.csv` returns a preview shell at the **same URL as the file**, so relative references resolve through normal serving. curl, `?raw=1`, and `*/*` receive raw file content.
7. **Remote policy**: authenticated internal requests carry a separate random `X-LocalShare-Relay` marker. Remote requests allow GET/HEAD and, with an independent opt-in, POST `/ls/text` up to 64 KiB. LAN permissions remain unchanged. The Server authenticates Share Tokens and never forwards visitor credentials or internal identity headers.

`AppState` and headless mode build a `ShareSession`. The server replaces its snapshot under the request lock. A new selection assigns virtual paths once. Editing text or permissions preserves those paths, the current visitors, access-code attempt counts and cached thumbnails. Rotating credentials resets the session caches.

`Share.route(for:)` maps a decoded path to a file, a directory tree or the virtual listing. Single-file shares serve only that file. For multiple selections, `Share.makeItems` uses each basename as its key and adds suffixes such as `-2` for collisions. Each directory has its own traversal root. Unknown keys and subpaths under file items return 404. Thumbnails and batch downloads require explicit file paths.

### Web XSS Hardening

Served files run under the share origin (`http://host:port`), so HTML/SVG can execute same-origin scripts. Defenses:

1. **Guest-upload defang**: `sanitizeFileName` appends `.txt` to executable document extensions such as html, htm, xhtml, svg, svgz, and mht. This blocks the stored-XSS path where a guest uploads `index.html` into a folder and future visitors execute it by entering the directory. It applies **only to uploads**; a sharer-owned static site already on disk, including `index.html`, is still served normally for directory shares.
2. **Global `X-Content-Type-Options: nosniff`**: defense in depth; correctly declared files keep working.
3. **Markdown link/image protocol allowlist** in `MarkdownViewer.rendererConfig`: `.md` previews are not upload-defanged, so marked's `link` and `image` renderers are overridden. Allowed protocols are safe web/mail/phone schemes, `data:` for images, and relative/hash URLs. Two details matter: decode HTML entities before checking to block `&#106;avascript:`, and remove code points <= 32 after decoding to block `java<TAB>script:`. A colon counts as a protocol only before any `/ ? #`. `tools/smoke-md-link-sanitize.cjs` tests this with the real vendored marked build.

Related hardening: token 302 cleanup; uploaded files receive `com.apple.quarantine` so Gatekeeper runs if the sharer later opens them. Regression script: `tools/smoke-upload-defang.sh`.

### Guest Upload

`Permission.add` controls upload. It shares the same lock as `share`, can be enabled only for single-folder shares, and resets to read-only when the share changes. Multipart POST writes into the current browser directory after the same traversal check. Filenames are reduced to the last path segment, sanitized, collision-suffixed with `-2`, written through a temp file, then atomically renamed. Per-file limit is 500 MB with 413. **Swifter reads the whole body before middleware runs**, so the limit can only reject after the read; chunked upload is left for future work. `onUpload` runs on the socket thread and hops to `MainActor` for the in-app "new received" card.

### Online Presence

After auth, requests record `lastSeen` by client IP. A 45-second window counts as "N people browsing". Remote requests carry the Server-derived `request.begin.client_ip` through an internal header; FileServer accepts it only with the process-local relay credential and a valid IP. Browser identity headers are discarded. Shared public addresses are counted once, so this remains an approximate IP count. Remote text receipts and visitor details retain the source IP rather than the loopback proxy address. Device-name reverse lookup runs only for LAN clients, best-effort in the background through `getnameinfo`, with lookup state held in `ViewerPresence` under the server lock. A result from an earlier session is discarded. `/ls/ping` is a reserved heartbeat path handled before share content; listing pages call it every 15 seconds and it returns only counts, not device names. The GUI polls every 2 seconds and publishes only changed visitor lists. It uses a named lead visitor when known, falls back to "N people browsing", hides IPs from the summary, and shows details in a popover.

### Headless Interface Binding

The GUI no longer exposes a current-network-only toggle and new installations listen on `0.0.0.0`; selecting a network source normally changes only the primary address printed on the share ticket. Upgrades preserve a previously enabled `bindSelectedOnly` preference and continue binding the selected IPv4 rather than silently widening access. If that interface is unavailable, startup fails closed. Explicitly enabling Tailscale retires the legacy preference, matching the former mutual-exclusion behavior. Headless mode may set `FileServer.listenAddress` through `LS_BIND` to bind one IPv4 via Swifter's `listenAddressIPv4`. Invalid `inet_pton` input throws instead of silently binding all interfaces.

### Optional Tailscale Access and Alternate Addresses

Tailscale access is persisted but defaults off. `NetworkInfo` detects its IPv4 by the documented `100.64.0.0/10` range rather than an interface-name assumption. When an installed Tailscale CLI is available, `TailscaleInfo` runs `status --json --peers=false` off the main actor with a two-second timeout and extracts `Self.DNSName`; failure degrades to the detected IP only. Enabling Tailscale permits tailnet clients through the request gate. Disabling it keeps the all-interface listener but rejects `100.64/10` clients before auth.

`ShareAddressResolver` lists available LAN, Internet and Tailscale addresses for the current page. When the Mac has no outgoing text, a text link requires receiving permission on the corresponding network. LAN and Tailscale use the local setting. Enabling another network preserves the selected address while it remains available. The app reuses the QR image while the selected authenticated URL stays the same. `selectedAddressKind` chooses the QR entry; losing or disabling that entry selects the first available address, preferring LAN. `ShareAddress.url` is the displayed/copied URL and `qrURL` is the authenticated scan URL. The share-level Share Link / Access Code selector appears above the QR code. Its hint/code row reserves the same height in both modes so switching leaves the QR position stable. LAN IP remains visible; the hostname starts collapsed and expands through a centered chevron over a narrow, faded blurred preview at the bottom of the LAN addresses. Access-code mode displays LAN/Tailscale origins paired with the shared short code while QR codes keep the full path and token. Public links retain the relay's own credentials. File and Text Transfer screens reuse the same list; only Text Transfer exposes internet text reception. Internet connection states use a colored dot with hover/accessibility text. The public-address subtitle shows “Using Relay Service | domain”, truncating long domains; a green verification seal appears only for the exact host share.fairydog.net, and a yellow alert reminds users that the relay can read shared content and should be trusted. Undetected Tailscale controls are hidden both in the list and Settings.

### Remote Sharing

The default service is `https://share.fairydog.net`. Explicit Connect automatically registers a device; credentials are kept per server in Keychain. Self-hosting uses one-time enrollment keys by default. Leaving the key blank requests automatic registration, which requires the Server's `--registration` flag; supplied keys always use enrollment. `RemoteAgent` opens an outbound WebSocket to `/api/v1/agent` and publishes the current share. Temporary connection failures retry with a 1–60 second capped backoff; invalid credentials and protocol mismatches stop retries. When another connection uses the same device credentials, the Server sends `connection.replaced` to the previous Client before closing it; that Client stops internet sharing, disables automatic retries, and asks the user to keep only one LocalShare running. Pending connection attempts are cancelled and checked against a generation before saving credentials or opening a socket.

The Server combines the Control Plane and Data Relay on one public port. Browser requests use `/share/<share-token>/...`; the Server sends them over the existing WebSocket to the Client, which calls its local `FileServer` and streams the response back. The Client keeps the existing token and traversal logic as the single source of file-serving truth. Remote files are read-only; optional text reception permits only `POST /ls/text` with a 64 KiB body limit and defaults off. A process-local random credential marks relay requests so LAN upload and text permissions remain independent. Cold launch never publishes automatically. The Internet switch controls the session while Forget Server removes only that server's Keychain credential. Generated media URLs stay inside the share mount; batch downloads use POST and are shown only in LAN mode.

Generated browser pages use relative links because the same `FileServer` HTML is mounted both at LAN `/` and remote
`/share/<share-token>/`. The Server echoes the `share_id` from `share.start` in `share.ready` and each relayed request. The Client accepts only the current publication and checks the ID before forwarding a request to `FileServer`. For earlier v2 servers that omit the ID in `share.ready`, the Client matches replies to pending starts in socket order.

Protocol v2 supports text request bodies, `share.update` permissions and per-chunk `response.ack`. Each `RemoteLocalRequest` reads 64 KiB chunks in the background with up to three chunks awaiting acknowledgement. The four-message queue also has room for the response header. Go acknowledges each chunk after writing and flushing it to HTTP. The Client waits for all acknowledgements before sending `response.end`. Requests have a 60-second idle timeout. Cancelling, stopping or revoking interrupts pending writes.

Public HTTP is rejected; loopback HTTP is for tests. TLS may terminate in the binary or at a same-host proxy with loopback listening and `--behind-proxy`. TLS protects both public links; the trusted relay can read the content. Device revocation closes live sockets and cancels shares/requests on a one-second monitoring interval. Resource limits, state cleanup and deployment details are defined in [the implementation plan](REMOTE_SHARING_PLAN.md).

`state.json` mutations are protected by both an in-process mutex and a `.state.lock` advisory file lock, because the
running `serve` process and administrator CLI commands access the same state directory. Existing directories are
normalized to `0700`; state and lock files are `0600`.

### AppState and Lifecycle

- `AppState` owns the current `ShareSession`. Its `sharedItems` exposes the original selection. The ticket and matching history entry receive the top-level directory count from a background task.
- **Cold launch does not restore sharing**. `init` does not read the last share back into `sharedItems`, and no file service starts automatically. Quietly serving a folder on LAN after opening the app would be unsafe. The last share remains available in Recent Shares (`RecentShare.paths`) for manual restart. Text inbox can auto-start only when explicitly enabled.
- Closing the window does **not** quit. The process and service continue; `@StateObject` is created once per process, so reactivating the app returns to the previous screen.
- Remote access is opt-in per session. Remote files are read-only and remote text reception defaults off. The relay address becomes available once the current share is registered. A temporarily disconnected agent retries and re-registers the current share.
- **Timed stop (GUI)**: Settings → Access defaults to stopping after 1 hour, with Never, 10 minutes, 1/6/24 hours, and a custom hours/minutes duration (1 minute–99 hours 59 minutes). The preference persists; each successful start, file replacement, or timer-setting change starts a fresh countdown. Text edits and network/port rebinding retain the deadline. The timer uses wall time, runs with the window closed, and checks overdue deadlines on wake. Expiry calls `stop()`, stopping file/text/receive service and rotating credentials while retaining the selected content. Headless mode is unchanged.
- Port preference order is `[8080, 8000, 8888, 9000]`; if all fail, choose a random high port.
- The server keeps listening on the same port across share changes. `ShareSession.replaceFiles` rotates credentials before mapping the new selection. `FileServer.apply` installs the whole snapshot under one lock, so in-flight reads and uploads stay within the authenticated share.

### Screen Routing

`Screen` enum: `.share` home, `.file` ticket, `.text` Text Transfer, `.settings`, and `.history`. File ticket and Text Transfer are secondary pages with shared header shape: back button, title, settings gear. The LocalShare brand appears only on the home screen. `ActiveShareBanner` appears on the home screen while file sharing continues in the background and lets users return to the ticket in one action.

### App Entry, Headless Mode, and CLI

- `localshare a.html b.pdf` forwards paths to the GUI with `NSWorkspace.open(urls, withApplicationAt:)`; a running instance is reused and hot-swaps the share without restarting the server. `--headless` runs a foreground server in the current process and prints terminal QR output with `QRCode.ansi`.
- The installed `localshare` command is a **symlink** to the main binary inside the app bundle. dyld resolves `@executable_path` after realpath, so bundled Sparkle still loads. But CLI code **must not use `Bundle.main`** to locate the `.app`; it resolves `_NSGetExecutablePath`, follows symlinks, then walks up three levels.
- **Release compiler trap**: with `-O`, the chain "optional `in_port_t` payload inside enum -> construct `[in_port_t]` inside function -> pass to `FileServer.start`" can miscompile into a bad array pointer. Debug works; release crashes. Workaround: `runForeground` accepts concrete `preferredPorts: [in_port_t]`, and callers unwrap the optional. Any CLI or `HeadlessServer` change must be smoke-tested in release with `--headless`.

### macOS Share Menu Extension

- `LocalShareShareExtension` is a separate SwiftPM executable target packaged as `Contents/PlugIns/ShareExtension.appex` with `NSExtensionPointIdentifier = com.apple.share-services`. It is intentionally thin: load file URLs from `NSItemProvider`, encode their paths into `localshare://share?path=...`, then open that URL with the host app. SwiftUI `.onOpenURL` is the primary receiver, with AppDelegate open callbacks kept as fallback paths.
- The host app declares `CFBundleDocumentTypes` for file/folder content. Without this LaunchServices can show "cannot open the specified document or URL" before the app delegate receives the shared URLs.
- The extension has no Swifter or Sparkle dependency. It links only system frameworks and Swift system libraries, so it stays inside the no package-external dylib rule.
- PluginKit will not list the extension unless the `.appex` is sandbox-signed. `build.sh` signs only the extension with `bundle/ShareExtension.entitlements` (`app-sandbox` + user-selected read-only files); the host app remains unsandboxed because server sharing still needs normal access to user-selected folders.
- Local testing must use an installed app path such as `/Applications/LocalShare.app`; `dist/LocalShare.app` alone may not appear in `pluginkit` or System Settings. After replacing an installed app, open it once, then enable LocalShare under System Settings -> General -> Login Items & Extensions -> Extensions -> Sharing if macOS leaves it disabled.

### Automatic Updates with Sparkle

- Sparkle is imported as an SPM `binaryTarget`. `build.sh` uses `ditto` to copy `Sparkle.framework` into `Contents/Frameworks/`, and `executableTarget` adds `-rpath @executable_path/../Frameworks`. After inside-out ad-hoc signing, `codesign --verify --deep --strict` verifies the bundle.
- `Updater.swift` owns an `@MainActor UpdaterController` holding `SPUStandardUpdaterController`. It is constructed only by `LocalShareApp`; headless paths never touch it. Configuration lives in `Info.plist` (`SUFeedURL`, `SUPublicEDKey`, `SUEnableAutomaticChecks`). When `SUPublicEDKey` is still the placeholder, the updater does not start.
- Trust is EdDSA: the private key signs update packages and the app embeds the public key. This is independent of code signing and notarization, so ad-hoc + unnotarized builds can still self-update safely. Updates installed by Sparkle are not quarantined, so the first manual approval does not repeat on later updates.
- CI `release.yml`: build -> dependency gate -> DMG -> GitHub Release -> `sign_update` EdDSA signature -> generate `appcast.xml` as a **Release asset**. It is not committed to git. Feed URL is `https://github.com/rrbe/LocalShare/releases/latest/download/appcast.xml`, which GitHub keeps pointing at the latest release asset.

### Text Transfer

Text Transfer expands "choose content -> scan on phone" from disk files to a text snippet. It has **two independent one-way channels**: `sharedText` for Mac -> phone and inbox for phone -> Mac.

- **v1 Mac -> phone**: `AppState.sharedText: String?` reuses almost all read-only serving. Text is another GET-served content type under reserved namespace `/ls/text`, matched before virtual-root keys. It can be shared alone, alongside a folder without changing file paths, or in a multi-share virtual root. Browser navigation returns `TextViewer`; `?raw=1` and curl return `text/plain`. Phone page escapes text, has a large Copy button with `execCommand` fallback because plain HTTP LAN is not a secure context, and auto-links safe http(s) URLs.
- **v2 phone -> Mac**: independent inbox, no disk storage and no folder-share dependency. LAN gate is `textInboxEnabled`; internet reception uses `remoteTextInboxEnabled` and a published relay session. Both are opt-in and off by default. Enabling it starts the service if needed. `POST /ls/text` receives plain text; listing pages embed the send form. Limits: each message 64 KB, inbox 100 items with oldest eviction. `onReceiveText` hops from socket thread to `MainActor`; feedback stays in-app with no system notification.
- Tokens are session-scoped. Editing text preserves active viewers and existing file links. Selecting files, clearing the share, changing access mode or stopping service rotates credentials. Shared and received text have separate persistence settings, both off by default.

### Internationalization

- All user-visible copy is compiled into Swift string tables in `Lang.swift`. The app does not depend on resource bundles, so GUI, headless, and CLI paths do not need to locate localized files.
- **Two language domains are independent**: native app language comes from Settings (`AppState.langPref`: follow system / Chinese / English, persisted); web UI is decided **per request** from browser `Accept-Language` (`Lang.fromAcceptLanguage`, descending `q`, skip `q=0`). Web serving never reads the app setting.
- Copy has three categories: static strings use `L` with exhaustive enum cases returning `(zh, en)`; interpolation/plural/order-sensitive strings use `LStr`; JavaScript strings use `LStr.i18nJSON`, where `jsEscape` escapes `<` as `\u003c` to prevent premature `</script>`. Adding a language means adding branches to both `L` and `LStr`.

### Resilient UI

No Wi-Fi or private IP means no dead QR code; show guidance to connect to Wi-Fi. First server start may trigger the macOS firewall prompt; copy should tell users to click **Allow** because denying it is the most common reason scans fail. QR area keeps a concise troubleshooting line: same Wi-Fi and no guest/device isolation. Empty folders have a friendly state.

---

## 4. Build and Run

```bash
swift build -c release          # Build; first run fetches Swifter
swift test                      # XCTest pure-function tests
./build.sh                      # Assemble and ad-hoc sign -> dist/LocalShare.app
open dist/LocalShare.app        # Local GUI smoke test

cd server && go test ./...      # LocalShare Server unit tests
go build -o localshare-server ./server

# Headless end-to-end test for server logic
LS_HEADLESS=1 LS_FOLDER=/path/to/dir LS_TOKEN=testtoken LS_PORT=8099 .build/debug/LocalShare &
curl -s "http://127.0.0.1:8099/?t=testtoken"   # Should return a directory listing or index.html
```

Headless multi-share uses `LS_FOLDERS` separated by `:` or newlines. Enable upload with `LS_UPLOAD=1`, bind an interface with `LS_BIND=<ip>`, allow Tailscale clients with `LS_TAILSCALE=1`, start the remote agent with `LS_REMOTE=1`, `LS_REMOTE_SERVER` and `LS_REMOTE_KEY` (or `LS_REMOTE_REGISTER=1`); set `LS_REMOTE_RECV=1` for remote text reception, and test Text Transfer with `LS_TEXT` / `LS_RECV`. The two test layers (`swift test` and `tools/smoke-*.sh`) run in `.github/workflows/ci.yml` for every PR and `master` push.

**Sharing with a coworker**: copy `dist/*.app`; for the first launch, help them pass Gatekeeper once by opening the app, then System Settings -> Privacy & Security -> Open Anyway. macOS remembers this approval.

---

## 5. Non-Goals and Future Work

**Explicit non-goals:**

- Apple notarization, which requires a paid developer account.
- HTTPS with a self-signed certificate, which would replace scan-to-use with certificate warnings.
- Automatic third-party or public tunneling such as SSH/frp, cloudflared, and ngrok. The remote path uses the self-contained LocalShare Server; optional Tailscale access remains a user-managed network path.
- **Online edit/delete in the browser**. This is intentionally not supported: mobile browser editing is poor, overwrite/delete risks are high, and guest upload already covers the primary phone -> Mac need. `Permission.edit` and `Permission.del` remain `false`.

**Potential future work:**

- **Chunked upload**: bypass Swifter's whole-body-in-memory limitation by slicing on the frontend, appending chunks server-side, and atomically renaming on the final chunk. This would allow arbitrary size with constant memory and remove the 500 MB cap.
- **Better device-name lookup**: current lookup is best-effort `getnameinfo`; iPhones often do not resolve and fall back to IP. More accurate mDNS PTR lookup via `DNSServiceQueryRecord` is possible but more complex and still not guaranteed.
