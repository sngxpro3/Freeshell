<div align="center">

[简体中文](README.md) | English | [繁體中文](README.zh-Hant.md)

<img src="docs/icon.png" width="128" alt="Freeshell icon">

# Freeshell

**A free, local-first iOS SSH client: hosts, terminal, SFTP, server monitor and widgets in one app**

No account · No subscription · No tracking · Unlimited servers · iOS 14+

![Version](https://img.shields.io/github/v/release/sngxpro3/Freeshell?style=for-the-badge)
![Platform](https://img.shields.io/badge/Platform-iOS%2014.0%2B-blue?style=for-the-badge)
![License](https://img.shields.io/badge/License-Apache--2.0-green?style=for-the-badge)
![Stars](https://img.shields.io/github/stars/sngxpro3/Freeshell?style=for-the-badge)

**Current version v1.0.10 (11)** · Developer: 公众号少年歌行pro

📣 Telegram channel [@sngxpost](https://t.me/sngxpost) — releases and updates

</div>


## 🌟 Why Freeshell

> **Self-developed and open source, full-featured and genuinely enough, free with no limits.** Manage all your servers from one iPhone — no paywall for basic features, and your credentials never leave your device.

- 🆓 **Free, unlimited**: unlimited servers, no account, no subscription, no ads, no tracking SDKs
- 📁 **Visual SFTP file management, no commands needed**: browse the server as an expandable folder tree, tap a file to edit and save online, upload/download/rename/delete/chmod — edit configs without `vi`/`nano` or memorizing paths
- 🖥️ **FinalShell-style monitor**: per-core CPU, memory, disk, network, processes, Docker and systemd at a glance, zero install on the server
- ⌨️ **A terminal tuned for phones**: two-row keyboard bar, one-tap command strip, paste protection, clipboard sync, session restore, auto-reconnect with tmux
- 🔐 **Credentials stay on your device**: Keychain storage, host-key verification, per-host biometrics, encrypted backup to your own WebDAV/iCloud
- 🌐 **Simplified Chinese / Traditional Chinese / English**, **iOS 14+**, widgets, lock-screen widgets, Live Activities and Shortcuts included
- 📦 **One-tap install and updates via the AltStore source**, or self-sign the Release IPA

## 📖 Contents
- [🌟 Why Freeshell](#-why-freeshell)
- [🧪 Invitation to Test](#-invitation-to-test)

- [✨ Feature Table](#-feature-table)
- [🖥️ Host Management](#️-host-management)
- [🔑 Identities & Keys](#-identities--keys)
- [⌨️ Terminal](#️-terminal)
- [📁 SFTP Files](#-sftp-files)
- [📊 Server Monitor](#-server-monitor)
- [🔀 Forwarding & Proxy](#-forwarding--proxy)
- [🧩 Widgets & Shortcuts](#-widgets--shortcuts)
- [🔄 Backup & Sync](#-backup--sync)
- [🛡️ Security & Privacy](#️-security--privacy)
- [🌐 Languages](#-languages)
- [🚀 Usage](#-usage)
- [📦 Installation](#-installation)
- [📝 Changelog](#-changelog)
- [🙏 Acknowledgements](#-acknowledgements)
- [⚠️ Disclaimer](#️-disclaimer)

## ✨ Feature Table

Status: ✅ Implemented · 🔶 Partial (with limits) · 🧩 Reserved (interface in place, no full feature in v1)

| Area | Feature | Status |
| --- | --- | --- |
| Hosts | CRUD, groups, tags, favorites, recents-first, search, ping latency, last latency/connected time, swipe actions (iOS 15+) | ✅ |
| Hosts | Import `~/.ssh/config` | ✅ |
| Hosts | Per-host startup command / default directory / tmux session / theme | ✅ |
| Auth | Password, Ed25519 / RSA / ECDSA keys, reusable identities | ✅ |
| Auth | Generate Ed25519 in app, import OpenSSH/PEM private keys (with passphrase), RSA/ECDSA public-key extraction & fingerprints | 🔶 ECDSA OpenSSH and RSA PEM import and show public key/fingerprint, but Citadel 0.9.2 cannot authenticate with them; connecting fails with a clear error |
| Auth | One-tap public key deployment (idempotent authorized_keys append + key-login verification) | ✅ |
| Auth | Keyboard-interactive 2FA | 🧩 Structurally unsupported in Citadel 0.9.2 / swift-nio-ssh 0.3.2; clearly labeled disabled in UI |
| Auth | Host fingerprint TOFU with strong change warning | ✅ |
| Terminal | SwiftTerm engine, xterm-256color / truecolor, link detection, copy/paste | ✅ |
| Terminal | Login message (MOTD) collapses to one tappable line (can be turned off) | ✅ |
| Terminal | Two-row keyboard bar: core keys fully visible & reorderable, symbol row, sticky Ctrl/Alt highlight, long-press arrow repeat, dismiss keyboard | ✅ |
| Terminal | Pinch + slider font size (remembered per host), side padding, scrollback find, copy line, monitor/SFTP shortcuts | ✅ |
| Terminal | Multi-session, font size, 5 built-in themes + imported color schemes, keep awake, CJK IME | ✅ Follow-global or per-host priority; open sessions update immediately |
| Terminal | Latency display, reconnect countdown with cancel, network-switch recovery, disconnect notifications, auto tmux attach | ✅ |
| Terminal | Live Activity session status (iOS 16.1+, silent degradation when signing does not support it) | ✅ |
| Terminal | Input latency: unified send entry, ordered direct send, ring buffer, press-down accessory keys, latency breakdown, experimental predictive echo (off by default) | ✅ Symbol row stays touch-up to keep horizontal scrolling |
| Terminal | Command-completion notifications (BEL; optional OSC 133 shell integration confirmed in-app before writing to the server), OSC 7 directory ↔ SFTP | ✅ |
| Terminal | Split dual sessions, ⌘T/⌘W/⌘number, multi-session broadcast with red warning, scrollback save/share | ✅ |
| Terminal | Font import, iTerm color import, cursor shape/blink | ✅ |
| Terminal | Mosh | 🧩 Transport interface reserved only, no fake UI |
| SFTP | Browse, upload/download (Files/iCloud), mkdir/rename/delete, chmod | ✅ |
| SFTP | Text editing, log/text preview, transfer queue with progress | ✅ |
| SFTP | Resume interrupted transfers, queue pause/resume/cancel, overwrite policies (resume/overwrite/skip/rename) | ✅ |
| SFTP | Directory favorites, batch download/upload, image/PDF QuickLook preview, edit-conflict detection | ✅ |
| Monitor | CPU total/per-core, memory/Swap, disk, network rate, load, uptime | ✅ |
| Monitor | Processes, Docker start/stop/restart, systemd services, listening ports | ✅ Stop/restart require danger confirmation |
| Monitor | CPU/memory/disk trend curves, CPU/disk threshold alerts, power-saving sampling | ✅ |
| Forwarding | Local forwarding, dynamic SOCKS5 forwarding | ✅ |
| Forwarding | Remote forwarding, agent forwarding | 🧩 Not exposed by Citadel 0.9.2; reserved |
| Network | Jump-host chains, SOCKS5 / HTTP proxy | ✅ |
| Productivity | 13 preset snippets (auto-seeded for existing users) + custom snippets with variables, multi-host batch execution | ✅ |
| Productivity | Shortcuts / App Intents (iOS 16+, connect/run command on a chosen host), `freeshell://` deep links | ✅ |
| Productivity | Batch snippets with variables, preview and dangerous-command confirmation | ✅ |
| Productivity | Sanitized host QR sharing/scan import, sanitized diagnostics export | ✅ QR contains no password/private key |
| Widgets | Small/medium/large info panels, lock-screen widgets (iOS 16+), Control Center one-tap connect (iOS 18+), language follows the app choice | ✅ |
| Sync | Encrypted export/import (AES-GCM + PBKDF2) | ✅ |
| Sync | WebDAV / iCloud encrypted sync, per-host conflict resolution, config version history | ✅ |
| Security | App lock Face ID / PIN, background privacy cover, clipboard auto-clear | ✅ |
| Security | Signing-expiry reminder, in-app update check (manual by default) | ✅ |
| Language | Simplified Chinese + Traditional Chinese + English, follows system, switchable in Settings | ✅ |

## 🖥️ Host Management

- Unlimited hosts; groups, tags, favorites, recents, search and sorting, per-host or all-host ping (TCP connect timing).
- Import `~/.ssh/config` in one tap (Host / HostName / Port / User / IdentityFile / ProxyJump; duplicates skipped).
- Per-host startup command, default directory, tmux session name, terminal theme and monitor toggle. Themes can follow the global theme or be set per host (per-host wins); switching applies to open sessions immediately, and hosts forced to Midnight by older versions migrate to follow-global on upgrade.
- The host list sorts recently connected hosts first and shows last-connected time and last latency; opening the list auto-pings (not in power-saving mode). Swipe actions on iOS 15+ (connect/favorite/edit/ping/delete with confirmation); long-press menu on iOS 14.
- Adapts to every iPhone size and Duo foldable forms: portrait/landscape, safe areas, Dynamic Type, terminal resize on fold/unfold.

## 🔑 Identities & Keys

- Three auth methods: password, key, and reusable Identity (username + password/key shared across hosts).
- Generate an Ed25519 key pair in the app; copy the public key into `~/.ssh/authorized_keys` for passwordless login.
- Import private keys: OpenSSH-format Ed25519 / RSA (with passphrase, bcrypt KDF + AES-CTR decryption) and PEM ECDSA P-256. ECDSA in OpenSSH format and RSA in PEM can be imported with public key and fingerprint extracted (without decrypting the private key), but Citadel 0.9.2 cannot authenticate with them, so connecting fails with a clear error, never silently.
- One-tap public key deployment: from the host context menu, host detail, or terminal menu — generate or pick an Ed25519 key, log in with your password, idempotently append the public key to `~/.ssh/authorized_keys` (no duplicates, 700/600 permissions), verify key login, optionally switch the host to key auth. It only guides; it never modifies sshd, and afterwards suggests considering disabling password login.
- Keyboard-interactive 2FA: source-level verification shows Citadel 0.9.2 and its swift-nio-ssh 0.3.2 dependency have no keyboard-interactive support in auth methods, message types, or the state machine, and a custom delegate cannot work around it; the host editor labels it "Not Supported". 2FA-only servers cannot log in yet; key/password servers are unaffected. Real support needs a forked SSH library patch, tracked for later evaluation.
- Credentials live only in the iOS Keychain (this device, after first unlock); config files hold metadata only. Optional Face ID app lock on top.
- Host fingerprint TOFU: first connection asks you to verify the fingerprint; later connections check it, and a changed fingerprint triggers a strong warning that requires manual confirmation. Never silently accepted.

## ⌨️ Terminal

- SwiftTerm 1.21.0 engine: xterm-256color, truecolor, scrollback, tappable links, OSC52 copy.
- The login message (MOTD) collapses to a single "Login message ›" line by default; tap to read or copy the full text, or turn collapsing off in Settings. If no prompt is recognized, output is shown as-is — never swallowed.
- Two-row keyboard bar: the core row (Esc/Ctrl/Alt/Tab/arrows/Home/End) is flexibly sized so every key is fully visible, and its order can be drag-customized in Settings; the symbol row scrolls horizontally with a fade hint and holds PgUp/PgDn, `| ~ / - _ : ;` and more symbols, C-c/C-d/C-z/C-l, and paste. Sticky Ctrl/Alt highlight and also apply to the next soft-keyboard character; arrows repeat on long-press; the bar includes a dismiss-keyboard key and spacing above it so the input line does not stick to the bar.
- Font size by pinch or slider, remembered per host; adjustable terminal side padding. Terminal menu shortcuts: find in scrollback (prev/next + count), copy line, snippets, monitor, SFTP, deploy public key; long-press to select word/line, tap links to open.
- Multiple simultaneous sessions with a session switcher; swipe to close.
- Adjustable font size; 5 built-in themes (Midnight / Dracula / Solarized / Paper / Matrix, each with a full ANSI 16-color palette) plus importable .itermcolors / JSON color schemes. Two-level resolution (per-host wins, empty = follow global); switching updates open sessions' background/foreground/ANSI/cursor colors immediately. Custom font import (.ttf/.otf), cursor shape (block/bar/underline) and blink, keep-screen-awake.
- Input latency: keyboard bar, snippets and paste all go through the terminal send entry so they land in SwiftTerm's immediate-display window; input is sent over a single ordered channel (no per-key Task); output uses a 512 KiB ring buffer; core accessory keys trigger on press-down (the symbol row stays touch-up for horizontal scrolling); monitor sampling is tiered, paused in the background, and widget reloads are throttled; an optional latency HUD separates local write / echo / RTT; experimental predictive echo is off by default, hard-disabled at password prompts and in full-screen apps (alternate screen), and rolls back on mismatch.
- Command-completion notifications: terminal bell (BEL) alerts in the background; optional shell integration (OSC 133 command markers + OSC 7 directory reporting) appends idempotent hooks to ~/.bashrc/~/.zshrc only after in-app confirmation. The OSC 7 current directory is carried into SFTP automatically.
- Split dual sessions (side-by-side when wide, stacked when compact, Duo-aware) with ⌘T new same-host session / ⌘W close / ⌘1–9 switch on external keyboards; multi-session broadcast input shows a red banner with the target count; scrollback can be saved/shared as text.
- The status bar shows connected latency (ms); disconnects show the reason with an auto-reconnect countdown (exponential backoff, up to 8 attempts) that can be cancelled; Wi-Fi/cellular switches probe and recover automatically with a notice; unexpected disconnects can post a local notification (toggleable). With a tmux session configured, reconnecting re-attaches to your original session.
- Live Activity (iOS 16.1+): session/reconnect status and latency on the Lock Screen and Dynamic Island, sharing the widget extension; silently degrades when signing does not support it. Settings include a bilingual note on iOS background keep-alive limits.
- iOS limitation: the system suspends the app in the background, so SSH cannot stay connected indefinitely — this is a platform limit. tmux + auto-reconnect is the standard answer. Mosh has only a reserved Transport interface; v1 does not claim support.

## 📁 SFTP Files

- Browse, navigate, refresh; upload from Files / iCloud, download via the system share sheet.
- New folder, rename, delete (recursive for directories), chmod.
- Preview and edit text/log files in place with edit-conflict detection before saving (force-overwrite or discard); images/PDFs preview via QuickLook after download.
- Resume: downloads continue from local bytes, uploads continue from the remote size; existing targets offer resume/overwrite/skip/auto-rename, and rename conflicts error clearly instead of silently overwriting.
- Serial transfer queue with pause/resume/cancel/clear; per-host directory favorites, batch download selection and multi-file upload; opening SFTP from the terminal starts in the OSC 7 current directory.

## 📊 Server Monitor

A FinalShell-style server status panel on your phone:

- CPU total and per-core, memory / Swap, disk, network up/down rates, load, uptime, process count.
- Process list (sorted by CPU), Docker container status with start/stop/restart, systemd service status and actions, listening ports.
- How it works: periodic sampling over an SSH exec channel running a read-only script that reads `/proc` and friends — **zero install on the server**, no agent. Linux first; non-Linux or missing commands degrade gracefully (those sections simply hide).
- Sampling interval adjustable in Settings (1–10 s); light metrics sample every round while processes/Docker/services/ports sample less often outside the monitor tab; sampling pauses in the background and widget snapshot reloads are throttled.
- CPU/memory/disk trend curves (last 60 samples); CPU/disk threshold alerts (adjustable, 10-minute cooldown); Docker/systemd stop and restart require danger confirmation. Power-saving mode (or system Low Power Mode) reduces sampling, stretches keepalive, and disables list auto-ping.

## 🔀 Forwarding & Proxy

- Local forwarding (-L) and dynamic SOCKS5 forwarding (-D): rules are defined per host and toggled from the host detail page while connected.
- Jump-host chains: each host can jump through another, multi-level, with loop detection.
- Proxy: SOCKS5 (with username/password) and HTTP CONNECT (with Basic auth); proxy passwords stay in the Keychain.
- Remote forwarding (-R) and agent forwarding: Citadel 0.9.2 does not expose the tcpip-forward or auth-agent channels, so v1 labels them unsupported with the rule model and interface reserved. The UI never pretends they work.

## 🧩 Widgets & Shortcuts

- Home-screen widgets as information panels (in the spirit of Scripting data panels): small/medium/large showing hostname, online status, CPU / memory / disk gauges, network rates, load, uptime and update time; medium/large can show several hosts.
- Lock-screen widgets (iOS 16+): circular / rectangular / inline. Tapping a widget deep-links via `freeshell://host/<id>` to that host.
- Widgets never open SSH: the main app samples and writes a snapshot to the App Group container; the extension only reads it. Snapshots older than 30 minutes are labeled stale instead of pretending to be live. If your signing tool strips the App Group entitlement, widgets show a degraded placeholder; keep the App Group when re-signing to restore them. Since v1.0.10 the app group auto-adapts to the certificate-authorized group (works with lcsign certificate signing; do not enable "remove embedded"), widget data is written automatically on host save/connect, and iOS 26+ widgets support Liquid Glass.
- Shortcuts / App Intents (iOS 16+): "Open Freeshell", "Server Status", "Connect to Host" and "Run Command on Host" — the latter two take a host (and command) parameter, with bilingual titles. A Control Center widget (iOS 18+) connects to the first host; lock-screen widgets (iOS 16+) deep-link to a host. Widget language follows the in-app language choice.
- 13 preset command snippets (system overview, disk ranking, port usage, Docker, logs, with `{{variables}}`), bilingual; existing users get them seeded once on upgrade without overwriting existing snippets, and deleted presets are not re-added.
- Interactive widget buttons (iOS 17+) are intentionally not faked in v1 — deep links only; see source comments for why.

## 🔄 Backup & Sync

- Encrypted export/import: full config (optionally including passwords and private keys) encrypted with AES-GCM, key derived from your password via PBKDF2; import by merge or full overwrite.
- WebDAV sync: the encrypted package goes to your own WebDAV; the server only ever sees ciphertext.
- iCloud sync: encrypted package via iCloud key-value storage (size-limited; oversized configs prompt you to use WebDAV).
- AltStore source export from Settings — share it so others can add it to install and receive updates.
- Sync downloads never silently overwrite: conflicting hosts are resolved per host (keep local/remote), and a config version-history snapshot (up to 10, restorable) is saved before every import/sync/restore.
- Sanitized QR sharing: a single host config as a QR code (no password/private key/proxy password) that others scan to import before adding their own credentials; sanitized diagnostics export contains only version/counts/settings state, no credentials or host addresses.
- No account system and no official server: sync uses your own storage.

## 🛡️ Security & Privacy

- No account, no subscription, no analytics SDK, no tracking; the privacy manifest declares zero data collection.
- Passwords, private keys, passphrases, proxy passwords and the PIN hash live only in the Keychain; logs never contain credentials.
- App lock (Face ID / Touch ID / PIN), background privacy cover, clipboard auto-clear (optional 30/60/300 s).
- Export passwords must be at least 8 characters; treat an export that includes credentials like a private key file.
- Signing-expiry reminder reads the embedded.mobileprovision expiration date (falling back to first launch + chosen validity) and notifies before expiry; in-app GitHub update check is manual by default (auto-check off).

## 🌐 Languages

- Trilingual: Simplified Chinese (zh-Hans) + Traditional Chinese (zh-Hant, Taiwan terminology) + English across all UI copy, error messages, widgets, shortcut titles and permission descriptions. Terminal output itself is not translated.
- Follows the system language by default (Traditional Chinese systems match zh-Hant automatically); switch manually in Settings → Language, effective immediately, and widgets follow the same choice.
- iOS 14-compatible implementation: `zh-Hans.lproj` / `zh-Hant.lproj` / `en.lproj` Localizable.strings with custom bundle lookup, no high-version-only localization APIs.

## 🚀 Usage

1. Tap + to add a host: name, address, port, username, password or key auth.
2. Verify the host fingerprint on first connection and tap "Trust & Connect".
3. Tap a host row to open the terminal; long-press to edit, favorite, ping, duplicate or delete.
4. Host detail has Terminal / Files / Monitor / Forward tabs; the Sessions tab manages simultaneous connections.
5. Manage snippets with `{{variable}}` placeholders and multi-host batch execution.
6. In Settings: generate/import keys, enable app lock, switch language, encrypted backup and sync.


## 🧪 Invitation to Test

**v1.0.10 is basically stable — real-device testing and feedback are warmly invited.**

1. **Install**: download `Freeshell.ipa` from [Releases](https://github.com/sngxpro3/Freeshell/releases/latest) and self-sign it; or add the AltStore source to AltStore/SideStore for one-tap install and updates:
   `https://raw.githubusercontent.com/sngxpro3/Freeshell/main/altstore-source.json`
2. **Feedback**: [GitHub Issues](https://github.com/sngxpro3/Freeshell/issues) or Telegram [@sngxpost](https://t.me/sngxpost). Please include device model, iOS version, app version and steps to reproduce (never post server addresses or credentials).
3. **Focus areas**: first-connection host-key trust, password/key login, SFTP tree browsing and online editing, monitor data, reconnect after network loss, background restore, widgets, and language switching.

## 📦 Installation

- Requires **iOS 14.0 or later** (iPhone / iPad). Basis for the minimum: Citadel 0.9.2 and SwiftTerm 1.21.0 both declare iOS 14, and GitHub Actions builds the iOS 14 target with an Xcode 26-series toolchain. Note that Xcode 27 drops deployment targets below iOS 15, so the minimum will eventually have to rise to 15.
- Releases provide an **unsigned IPA** (`Freeshell.ipa` plus a SHA256 file) that you sign yourself: AltStore / SideStore / TrollStore (depending on OS version) / developer certificate. Free Apple ID signing expires after 7 days; a paid developer certificate lasts a year.
- When signing, keep the App Group (`group.com.sngxpro3.freeshell`) and keychain access group if possible, otherwise widget snapshots and some credential sharing degrade (the app itself keeps working).
- Or build from source: `brew install xcodegen && xcodegen generate`, then open `Freeshell.xcodeproj` in Xcode, or follow the CI flow in `.github/workflows/build-ios.yml`.

### Device Test Checklist

- [ ] Sign and install; icon and launch screen look right
- [ ] Add a host; password login works; first-connection fingerprint prompt appears
- [ ] Generate an Ed25519 key; paste the public key on the server; key login works
- [ ] vim / htop / tmux render and respond; keyboard-bar Ctrl/arrows work; CJK IME composition works
- [ ] SFTP browse, upload, download, text edit and chmod work
- [ ] Monitor panel refreshes; Docker/systemd actions work
- [ ] Add the widget; it shows the latest sampled host; tapping deep-links to that host
- [ ] Background/foreground, network drop and reconnect, tmux auto-attach work
- [ ] Switch Chinese/English in Settings; UI updates immediately
- [ ] Encrypted export, delete a host, import and verify it is restored
- [ ] v1.0.2: MOTD collapse bar opens full text; End fully visible, symbol row scrolls, sticky Ctrl, long-press arrow repeat, custom key order applies
- [ ] v1.0.2: pinch/slider font size remembered per host; scrollback find, copy line, terminal-menu monitor/SFTP work
- [ ] v1.0.2: latency in status bar, reconnect countdown and cancel, Wi-Fi/5G switch recovery, disconnect notification
- [ ] v1.0.2: one-tap key deployment succeeds and re-deploying does not duplicate; Live Activity (iOS 16.1+) shows on Lock Screen
- [ ] v1.0.3: switch the global theme and watch open sessions update background/foreground/colored output/cursor; per-host theme wins, "Follow Global" follows Settings; choice survives relaunch
- [ ] v1.0.3: keyboard bar/paste/snippet input feels responsive; latency HUD separates local write/echo/RTT; predictive echo off by default, and when on it never predicts at password prompts or in vim
- [ ] v1.0.3: background long command bell notification; after confirming shell integration, completion notifications and SFTP opening in the current directory
- [ ] v1.0.3: split sessions, broadcast red banner, scrollback save/share, font/color import, cursor shape
- [ ] v1.0.3: SFTP favorites/batch/image-PDF preview/edit conflict/resume/queue pause-resume; QR share and scan import; sync conflict resolution and history restore
- [ ] v1.0.3: widget language follows the app; parameterized shortcuts connect/run on a chosen host; Control Center widget (iOS 18+); signing expiry and update check

- [ ] v1.0.4: channel QR at Settings bottom saves/shares, repo link copies; onboarding entries work with no hosts
- [ ] v1.0.4: find-all highlights, long-press menu, OSC 8 links; symbol row press vs scroll, command bar sends
- [ ] v1.0.4: diagnostics stage timings and advice, copied report has no address/credentials; forwarding stats
- [ ] v1.0.4: SFTP drag & drop (iOS 16+), highlighted editing, remote search; widget/Live Activity buttons (iOS 17+)

## 📝 Changelog

### v1.0.10 (11) — 2026-12-30

- Widget App Group auto-adaptation: reads certificate-authorized groups at runtime and picks a shared usable group instead of a hard-coded ID (lcsign certificate signing works; do not enable "remove embedded"); widget snapshots are written automatically on host save/connect/disconnect with low-frequency sampling while connected
- Widget self-check in Settings (group availability/current group/snapshot time/host count); explicit empty-state recovery steps; iOS 26+ Liquid Glass with clear/tinted modes, frosted fallback below
- SFTP save success toast and in-editor failure reasons with retry; real conflicts keep the force-overwrite confirmation
- Monitor entry beside Files at the top-right of the terminal; iPad multi-window/Stage Manager/split-view and Duo fold layout audit fixes

### v1.0.9 (10) — 2026-12-30

- SFTP edit limit raised to 5 MB by default, adjustable 1–20 MB in Settings; over-limit files show size and limit with an adjust-and-retry prompt, binary files are refused, large files disable syntax highlighting
- Fixed ineffective file deletion: UIKit confirmation avoids SwiftUI presentation conflicts, directory deletion checks exit code and verifies removal, failures show reasons; batch delete added, root deletion refused
- Incremental tree updates after edit/save/rename/create: deletions remove nodes locally with no requests, other changes reload only the parent directory with diff merge and debounce, preserving expansion and scroll position

### v1.0.8 (9) — 2026-12-29

- Fix SFTP showing only one folder: Citadel `listDirectory` returns READDIR batches whose `components` hold every entry; the old code kept only the first entry per batch. All entries are now expanded and de-duplicated in both tree and list modes
- The SFTP tree is always rooted at `/`, auto-expands to the current directory with highlight, and syncs expansion/scroll position on up/breadcrumb/favorite/OSC7 navigation

- Full-code audit fixes (B01-B70): app-lock lockout/bypass guards, import credential allowlist, missing jump host errors, proxy handshake byte preservation, SFTP transfer integrity and resume validation, forwarding teardown, session generation guards, split-pane isolation, deep-link confirmation bound to host, non-loopback forward confirmation; settings apply immediately, live status refresh, monitor/widget freshness, slow PIN KDF with backoff, diagnostic redaction, import conflict handling, and surfaced failure messages

### v1.0.7 (8) — 2026-12-29

- Fix the terminal shortcut menu (command bar + core keys + symbol row) appearing twice; exactly one copy remains, and the non-focused split pane hides it correctly across keyboard show/hide, session switching and rotation
- SFTP tree view: lazy expand/collapse from root, breadcrumb navigation, capped expand-all, switchable with list view
- Prominent SFTP Files entry at the top-right of the terminal, one tap to the current session files

### v1.0.6 (7) — 2026-12-29

- Command-bar mis-tap fix: removed the tappable right-edge arrow (non-interactive fade only); snippets fire on release with small movement, scrolling cancels
- iPad/external display: multi-window hosts/sessions, Stage Manager and size adaptation, external-keyboard shortcuts, Duo fold layouts, resize keeps sessions
- Paste guard: preview confirmation for multi-line/dangerous pastes, bracketed paste support and toggle
- OSC 52 clipboard sync: server-to-phone with cap and notice (toggleable); phone-to-server off by default
- Session restore: sessions/scrollback/directory restored after relaunch without auto-running commands; tmux reattach on reconnect; toggle and clear
- Snippet packs: file/QR share and import with preview and conflict handling, no credentials
- Inline terminal images (OSC 1337): strip display, zoom/save/share, size and memory caps
- Traditional Chinese (zh-Hant, Taiwan terminology) across app, widgets, permissions and README

### v1.0.5 (6) — 2026-12-29

- Fixed the command bar not scrolling horizontally (right-side snippets cut off); symbol row regression-checked
- Known hosts management: fingerprint list (host/port/algorithm/first & last confirmed), delete/clear with confirmation, JSON & OpenSSH known_hosts import/export, conflict old-vs-new comparison; changed-fingerprint prompts show previous and new fingerprints
- Per-host biometrics: Face ID/Touch ID before connecting across list/detail/deep link/widget/shortcut paths, PIN or device-passcode fallback, no re-verify on auto-reconnect
- Monitor alerts: CPU/memory/disk breaches merged into one summary notification with cooldown; history CSV/JSON export; custom monitor command cards (periodic sampling, dangerous-command confirmation, power-saving stretch)
- Fork-SSH evaluation (2FA / remote forwarding / agent forwarding / RSA·ECDSA auth) in `docs/fork-ssh-evaluation.md`; evaluation only, not implemented


### v1.0.4 (5) — 2026-12-29

- Settings now ends with a Telegram channel section (@sngxpost, locally generated QR code; open/copy/save/share) and the open-source repository
- Modernized UI: card-based design language across hosts/settings/monitor, empty states and first-run onboarding
- Terminal feel: smooth scrolling, selection handles, find-all highlighting, OSC 8 link tapping, long-press menu (copy/paste/share/open path in SFTP)
- Keyboard bar: symbol row fires on press, frequent-command bar, per-device layout memory
- Connection diagnostics: per-stage DNS/TCP/proxy/SSH banner/jump-hop/auth timings, failure categories with advice, redacted copyable report
- Forwarding manager: start/stop state, connection and traffic stats, visible failure reasons (remote forwarding still disabled by library limits)
- SFTP: drag & drop upload/download (iOS 16+), syntax-highlighted editing, remote name/content search
- Interactive widget and Live Activity buttons (iOS 17+, deep-link fallback on older iOS)


### v1.0.3 (4) — 2026-12-29

- Terminal theme fix (root causes: host editing forced the Midnight theme over the global choice with no "Follow Global" option; open sessions kept a connect-time snapshot; the SwiftTerm layer background was not synced and themes had no ANSI palette): follow-global with one-time migration, per-host priority, immediate application to open sessions (background/foreground/ANSI 16 colors/cursor), imported color schemes and a custom-theme model.
- Input latency: keyboard bar/snippets/paste unified through the terminal send entry (SwiftTerm 150 ms immediate-display window), single ordered direct-send channel, output ring buffer, press-down core accessory keys, tiered monitor sampling with background pause, latency breakdown HUD (local write/echo/RTT), experimental predictive echo (off by default, hard-disabled for passwords/full-screen apps, rollback on mismatch).
- Terminal: BEL command-completion notifications, optional OSC 133/7 shell integration (in-app confirmation before writing to the server), OSC 7 directory ↔ SFTP, split dual sessions with ⌘T/⌘W/⌘number, broadcast red warning banner, scrollback save/share, font and iTerm color import, cursor shape/blink.
- Hosts & productivity: swipe actions (iOS 15+), recents-first with last latency/connected time, batch snippets with variables/preview/danger confirmation, sanitized QR sharing and scan import, sanitized diagnostics export.
- SFTP: directory favorites, batch download/upload, image/PDF QuickLook preview, edit-conflict detection, resume with overwrite policies, queue pause/resume/cancel.
- Sync & system: per-host sync conflict resolution, config version history, signing-expiry reminder, in-app update check, parameterized shortcuts (connect/run on a chosen host), lock-screen and Control Center (iOS 18+) one-tap connect, widget language follows the app, monitor trend curves with CPU/disk threshold alerts, power-saving mode; CI now runs FreeshellKit unit tests.
- Dependency limits labeled honestly (new list in Settings): keyboard-interactive 2FA, remote forwarding -R, agent forwarding and Mosh are limited by Citadel 0.9.2 / swift-nio-ssh 0.3.2 and clearly disabled in the UI; RSA PEM / ECDSA OpenSSH import with public-key fingerprints but cannot authenticate, failing with a clear error.

### v1.0.2 (3) — 2026-12-28

- Terminal UX: login message (MOTD) collapses to one tappable line (toggleable); spacing above the keyboard bar plus a dismiss-keyboard key; two-row keyboard bar (core keys including End fully visible, scrolling symbol row with fade hint, sticky Ctrl/Alt highlight, long-press arrow repeat, drag-customizable core order); pinch + slider font size remembered per host; terminal side padding; terminal menu shortcuts for scrollback find, copy line, snippets, monitor and SFTP.
- Connection reliability: latency in the status bar and session list; disconnect reason + reconnect countdown + cancel; Wi-Fi/cellular switch auto-recovery with notice; iOS 16.1+ Live Activity for session/reconnect status (silent degradation under self-signing); disconnect local notifications; bilingual iOS background keep-alive note in Settings; one-tap public key deployment (idempotent authorized_keys append, 700/600, key-login verification, guidance only — never edits sshd).
- Snippets: the 13 preset snippets ship in this release; existing users are seeded without overwriting or deleting their snippets, deleted presets stay deleted, bilingual with working variables.
- Keyboard-interactive 2FA, honestly: structurally unsupported in Citadel 0.9.2 / swift-nio-ssh 0.3.2; the UI labels it disabled instead of pretending.

### v1.0.1 (2) — 2026-12-28

- Fixed the missing home-screen icon: AppIcon now uses the full standard iPhone/iPad size set.
- Fixed the first-connection host-key trust flow: no auto-switch to the Sessions tab before connecting succeeds; the terminal banner and host detail page offer "Trust & Connect" with a strong warning on fingerprint change; auto-reconnect pauses for confirmation instead of looping.
- Fixed Settings "Export AltStore Source": version/build follow the app, the download URL is generated per version, unknown size is omitted, and a caption under the button explains sharing for install/update.

### v1.0.0 (1) — 2026-12-28

- First release: host management, identities & keys, terminal, multi-session, auto-reconnect, SFTP, server monitor, local/dynamic forwarding, jump hosts, SOCKS5/HTTP proxy, snippets with batch execution, widget info panels, shortcuts, encrypted backup, WebDAV/iCloud sync, app lock, Chinese/English bilingual UI.
- Minimum iOS 14.0; unsigned IPA, sign it yourself.

## 🙏 Acknowledgements

- [Citadel](https://github.com/orlandos-nl/Citadel) 0.9.2 — Swift SSH client (MIT), including OpenBSD Blowfish/bcrypt components (BSD/ISC).
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 1.21.0 — terminal emulation engine (MIT).
- [SwiftNIO](https://github.com/apple/swift-nio) / [swift-nio-ssh](https://github.com/Joannis/swift-nio-ssh), [swift-crypto](https://github.com/apple/swift-crypto), [swift-log](https://github.com/apple/swift-log) (Apache-2.0); [BigInt](https://github.com/attaswift/BigInt), ColorizeSwift (MIT). Full attributions in [NOTICE](NOTICE).
- Architecture references (no code copied): Pockterm (Apache-2.0), term.it (MIT), ShinobiTerm (MIT).
- Feature comparison against FinalShell and Termius in [docs/comparison.md](docs/comparison.md); architecture and interfaces in [docs/architecture.md](docs/architecture.md).

## ⚠️ Disclaimer

- Freeshell is a personal open-source project provided "as is" under the Apache-2.0 license, without warranty of any kind.
- Only connect to servers you are authorized to access; you bear responsibility for any data loss, account bans or other consequences of using this software.
- Credential safety depends on your device and signing method: a lost device, a jailbroken environment, or a re-signed package from an unknown source can leak credentials. Get the IPA from this repository's Releases and verify the SHA256.
- FinalShell, Termius and other names are used only for feature comparison; trademarks belong to their respective owners and imply no affiliation.
