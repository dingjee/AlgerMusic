# DEV Notes

Durable development reference. Handover logs before 2026-12-01 were compressed into
"Current status"; only still-actionable facts remain.

## Current status

- **macOS native trial (delivered)**: `dist/AlgerMusicPlayer.app` is the persistent entry
  point. Latest revision (2026-11-08): sidebar two-level drill-down navigation — level 1
  shows Home / Library / Local Playlists / Network Playlists / Temp Play, one chevron per
  category; Library level 2 is Songs / Albums / Artists / Downloads; artist/album browsers
  reveal columns on selection. Verified: Swift 324 tests / 0 failures, real bridge,
  packaged-app interaction checks, `sh scripts/install-dist.sh` exit 0, all persistent
  profile SHA-256 unchanged.
- **iOS Mini (branch `ios-mini`)**: TestFlight Mini **0.9.1 (2612010843)** is `VALID` /
  `IN_BETA_TESTING` for the Family group. Branch rules live in `native/ios/AGENTS.md`.
- Legacy Tauri macOS/iOS pipelines are frozen, kept for reference.

## Architecture

| Layer | macOS | iOS Mini | Legacy (frozen) |
| --- | --- | --- | --- |
| UI | SwiftUI/AppKit `native/macos/Sources/AlgerApp` | SwiftUI `native/ios/Sources/AlgerApp` | Tauri 2 + TS (`frontend/`, `src-tauri/`) |
| Core lib | `native/macos/Sources/AlgerKit` | `native/ios/Sources/AlgerKit` | — |
| Rust | `crates/alger-bridge` subprocess, JSON-line protocol over `crates/alger-core` | `crates/alger-ffi` in-process staticlib (same dispatch semantics, line-callback transport; iOS cannot fork/exec) | `src-tauri` reuses `alger-core` |

- WKWebView only for NetEase login, never for the main UI. macOS 13+, AVFoundation playback.
- Trial flag must match on both sides: Swift `-D ALGER_TRIAL` and Rust `ALGER_TRIAL`.
- Data layout: session `~/Library/Application Support/AlgerMusicPlayer[.trial]/session.json`;
  `native.json` (settings, play counts, `settings.playbackOrder`), `library/index.json`,
  `bridge/downloads.json`; local playlists `~/Music/AlgerMusic/Playlists/*.m3u8`;
  downloads `~/Music/AlgerMusic`.

## Directory layout

```
frontend/                 legacy web UI (lightweight TypeScript, no framework)
src-tauri/                legacy Tauri backend; gen/apple = frozen Tauri iOS pipeline
crates/alger-core/        shared Rust: netease api, crypto, tags, dlq, session, sources
crates/alger-bridge/      JSON-line bridge (bin + lib)
crates/alger-ffi/         in-process C ABI staticlib for iOS
native/macos/             SwiftPM: AlgerKit + AlgerApp + tests
native/ios/               SwiftPM AlgerKit/App; App/project.yml is the only Xcode source of truth
scripts/                  build / test / install / clean entry points
tests/                    acceptance: player, playlist-dialog, cleanup, packaging
prototypes/macos/         web prototype: `bun prototypes/macos/serve.js` → http://127.0.0.1:4175/ (sample data only)
dist/                     persistent trial app (never delete)
.tools/                   project-local Rust toolchain (never delete)
```

## Commands

Run from repo root. Rust toolchain is project-local: export `CARGO_HOME="$PWD/.tools/cargo"`,
`RUSTUP_HOME="$PWD/.tools/rustup"`, prepend `$CARGO_HOME/bin` to PATH. Pin full Xcode per
command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`; never change global
xcode-select. Check real exit codes — no `| tail` masking.

| Command | Purpose |
| --- | --- |
| `sh scripts/test-swift.sh` | macOS Swift suite (rebuilds current Rust bridge first) |
| `swift build --package-path native/macos --scratch-path .artifacts/swift-build` | macOS app build |
| `REQUIRE_FFMPEG=1 cargo test --manifest-path crates/alger-core/Cargo.toml` | core tests (real ffmpeg fixtures, no skips) |
| `cargo test --manifest-path crates/alger-bridge/Cargo.toml` | bridge tests |
| `bun run typecheck` / `bun run test:player` / `bun tests/playlist-dialog-acceptance.cjs` | legacy frontend checks |
| `bun run lint` | typecheck + `cargo fmt --check` + `clippy -D warnings` |
| `sh scripts/run-native-app.sh --seconds 12` | isolated GUI smoke (injects `ALGER_APP_DATA_DIR`/`ALGER_BRIDGE_BIN`, diffs real profile afterwards) |
| `sh scripts/install-dist.sh [--repackage]` | build+verify+replace trial app; `--repackage` re-does packaging only, reusing the signed executable |
| `sh scripts/clean.sh [--dry-run]` | cleanup; `bun run test:cleanup` verifies boundaries |
| `sh scripts/build-ios-ffi.sh all` | iOS FFI slices → `native/ios/libs/AlgerFFI.xcframework` (not committed) |
| `sh scripts/test-ios-swift.sh` | iOS Swift package tests on macOS host |
| `sh scripts/build-ios-app.sh sim\|device` | xcodegen + xcodebuild for Mini |
| `sh scripts/build-ios-testflight.sh [--upload]` | Mini IPA export (+ App Store Connect upload) |
| `sh scripts/generate-icons.sh` | regenerate all platform icons from the SVG masters |
| `cargo run --manifest-path src-tauri/Cargo.toml --example live_probe -- "query"` | real read-only API probe (search/playlist/URL/download; no login, no writes) |

Read-only live probes may use an isolated copy of the trial session inside `.artifacts/`
(mode 0600, local only). Never do real-account writes or fault injection on real music.

## Long-term trial install (macOS)

- `install-dist.sh` builds with identifier `com.alger.music.trial` + `ALGER_TRIAL=1`,
  ad-hoc signs, verifies identity/executable/signature, atomically replaces
  `dist/AlgerMusicPlayer.app` (old copy kept until the new one verifies, auto-rollback on
  failure), refreshes Launch Services/Spotlight for the dist path, cleans up on exit.
- Display name **Alger Music** is set by `scripts/localize-trial.swift` via
  `InfoPlist.strings` (en/zh-Hans/zh-Hant) on the staged copy, then re-signed and
  re-verified; physical path, identifier and data dirs are unchanged.
- Closing the window hides it (Dock, playback and downloads continue); ⌘Q quits.
  Ad-hoc signed, not notarized.

## Cleanup (technical)

`clean.sh` removes `src-tauri/target`, crate targets, `native/macos/.build`, frontend
`dist`, iOS `DerivedData`/`build`/`Externals`/`Pods`, `.artifacts/`, and Xcode DerivedData
whose `info.plist` WorkspacePath points at this checkout. It preserves `dist/`, source,
tests, `.tools/` and all user data. Temp dirs follow the `alger-*` + `.alger-project`
marker rules in AGENTS.md. Generated `.app`s are unregistered from Launch Services before
deletion; `dist/AlgerMusicPlayer.app` is re-registered afterwards. Clear `UF_IMMUTABLE`
on owned fixture copies before removal.

## Key implementation notes

- **NetEase crypto** (`crypto.rs`): `eapi` = AES-128-ECB/PKCS#7, uppercase HEX, url in MD5;
  `weapi` = double AES-128-CBC + **raw RSA NoPadding** for `encSecKey` (upstream node-forge
  `encrypt(str,'NONE')` — never PKCS#1 v1.5); `linuxapi` unused. `WEAPI_RSA_N_HEX` must be
  the 1024-bit modulus straight from the PEM (256 hex chars); do not append the DER
  exponent bytes `0203010001`.
- **Full playlist read**: `/playlist/detail` truncates `tracks`; read `trackIds` and page
  `/song/detail` in batches of 500, then reorder by `trackIds`.
- **Third-party sources** (`sources/`): pyncmd, gdmusic, kugou, kuwo, migu. Per-source
  timeout 12s, overall resolve 30s; probe the first 8 KiB and reject HTML/JSON fake audio;
  a failed probe must not block later sources; prefer HTTPS (macOS ATS blocks plain HTTP).
- **Theme**: light/dark via CSS `prefers-color-scheme`; accent read on the Rust side
  (`NSColor.controlAccentColor`; iOS uses UIKit dynamic color), pushed as `theme://accent`
  → `--accent`/`--accent-rgb` CSS vars; 1.2s poll + `WindowEvent::ThemeChanged`.
- **Login window**: incognito data store, no capabilities (`"windows": ["main"]`), cookie
  collection off the main thread (tauri#15489 deadlock), new cookie validated independently
  before replacing the session.
- **iOS cookies**: never call wry's synchronous `cookies()`/`cookies_for_url()`/
  `delete_cookie()` on iOS — they pump `NSRunLoop` on the main thread and SIGABRT at login
  success. Use the native async `WKWebsiteDataStore.httpCookieStore` APIs with a channel
  back to the polling thread (`ios_cookies.rs`).
- **Tags** (`tags.rs`): source IDs are container-specific — ID3 `TXXX:ALGERSONGID`, Vorbis
  `ALGERSONGID`, MP4 `----:com.alger.music:ALGERSONGID`. Writes go to a same-dir copy,
  re-read, then atomic replace; symlinks resolve to the real target; bitrates stored in
  bps; AIFF/WAV source-ID writing is refused by design (zero-change regression).

## macOS native product rules (frozen spec)

- **Sidebar**: two-level drill-down; one controlled chevron per category (system
  `Section(isExpanded:)` on 14+, custom fallback with `.collapsible(false)` on 13); only
  download entries may show counts; native sidebar material, no CSS blur; no fake data.
- **Search**: single entry for local + network; local copy preferred for playback; offline
  still searches local.
- **Library**: local songs/albums/artists only; missing tags group under `Unrecognized`,
  title falls back to basename (never show absolute paths); artist→album→song and
  album→song column browsing keeps prior selections and scrolls to the new column.
- **Add to playlist**: one `+` per track; click adds to Temp Play; right-click/long-press
  opens the local-playlist context menu. Network tracks download first, then join;
  failures keep a pending, retryable entry. Temp queue can be saved as a new playlist
  (same download-first rule).
- **Downloads**: pre-download review reuses a sufficient local copy; upgrade candidates are
  fully downloaded, then verified by real codec/bitrate/sample-rate/bit-depth; lossless is
  never replaced by lossy; different lossy codecs are not compared by bitrate; unknown
  encoding keeps local. Replacement preserves manual tags/cover, migrates
  index/M3U8/intake/in-memory queue references, and moves the old file to Trash last;
  same-path/same-inode/symlink rejected; restart re-validates fingerprints.
- **Metadata completion** (`MetadataCompletionService`): trusted source IDs first, fills
  empty fields only; online auto-match requires title/artist/duration agreement and
  confidence ≥ 90%; multi-recording, different-version, release-mismatch or multi-ISRC
  candidates are never auto-written; existing non-empty tags/cover are never overwritten;
  the editor shows a diff draft and writes only after user confirmation, with
  write-then-reread verification. MusicBrainz ~1 req/s with a contact User-Agent; CAA for
  covers; AcoustID needs an API key + fpcalc — surface a clear error when missing.
- **Playback**: sequential by default; shuffle toggle on the playlist page and player bar,
  persisted in `native.json settings.playbackOrder`; shuffle never reorders the visible
  queue. Auto-save: default 3 complete online plays (adjustable/off); pause/resume, skip,
  seek-to-end and local plays don't count; deduped download at threshold; lowering the
  threshold never batch-downloads history.
- **Delete semantics**:

  | Action | Audio file | Playlist / library |
  | --- | --- | --- |
  | Remove from playlist | kept | reference removed only |
  | Delete playlist | kept | local M3U8 / owned remote deleted |
  | Delete from library | moved to Trash after confirmation (shows affected playlist count) | index + all local playlist refs cleaned after success |

  File deletion never clears the index first; delete + multi-M3U8 updates are coordinated
  by a recoverable journal; a playing deleted file stops first.
- **M3U8**: UTF-8, optional `#EXTINF`, paths relative to the playlist when possible; atomic
  same-dir write; external-modification conflict prompts; writes normalize to LF (BOM and
  unknown comments not preserved); stable playlist IDs.
- **Network playlists are read-only** — all write handlers were removed across frontend,
  Tauri, native and the Rust bridge. Followed-artists list is paged and deduped; an empty
  new-works response does not mean no follows.

## iOS Mini: TestFlight release & verification

- Record: App Store Connect app `6832878196` ("Alger Music mini"), bundle
  `com.alger.music.ios.minimal`, team `MFMGY838LG`, display name "Alger Music Mini".
  Marketing version lives in `native/ios/App/project.yml`; use a fresh build number per upload.
- `sh scripts/build-ios-testflight.sh --upload` exports `AlgerMusicMinimal.ipa` and uploads
  via the local ASC Developer API key (`~/.config/alger-music/asc/config.plist`:
  `KeyID`/`IssuerID`/`KeyPath`, or `ASC_KEY_ID`/`ASC_ISSUER_ID`/`ASC_KEY_PATH` env). Use the
  Release automatic-export configuration with `CODE_SIGN_IDENTITY` empty; CLI export+upload
  is the established path (Organizer may show "No Team Found" for CLI archives). Explicit
  profile: `ALGER_MINI_PROFILE_UUID=<uuid> sh scripts/build-ios-testflight.sh --upload`.
- Before upload, inspect the **exported IPA**, not the archive:

  ```sh
  mkdir -p .artifacts/ios-ipa-check
  unzip -o -q .artifacts/ios-export/AlgerMusicMinimal.ipa -d .artifacts/ios-ipa-check
  mini_app=.artifacts/ios-ipa-check/Payload/AlgerMusicMinimal.app
  plutil -p "$mini_app/Info.plist"
  codesign --verify --strict "$mini_app"
  codesign -d --entitlements - "$mini_app"
  security cms -D -i "$mini_app/embedded.mobileprovision" | plutil -extract Entitlements xml1 -o - -
  ```

  Confirm bundle id, marketing/build version, team `MFMGY838LG`, `get-task-allow=false`,
  and for new capabilities the signed entitlements plus embedded profile — a cached profile
  once silently omitted all three new capabilities, so the script now enforces bundle,
  build number, CloudKit environment and container after export and before upload.
- After upload: wait for `processingState=VALID` and confirm availability in the Family
  group. The Developer upload key handles uploads/status only; App ID capability changes
  and build expiration need an Account Holder/Admin session (the key gets HTTP 403 there).
- Simulator build: `sh scripts/build-ios-app.sh sim` (Xcode 27 uses Device Hub).

### iPad → iPhone downloads (CloudKit)

- The App ID needs iCloud+CloudKit and Push Notifications, with
  container `iCloud.com.alger.music.ios.minimal`. TestFlight uses the **production**
  CloudKit environment; regenerate profiles after capability changes.
- Container record types `HomeDownloadPhone(deviceID String)` and
  `HomeDownloadRequest(deviceID String, track Bytes)` use the private database only;
  public grants disabled. Deploy schema changes Development → Production in CloudKit
  Console before uploading dependent builds.
- Verify in the distribution signature: `icloud-services` contains CloudKit,
  `icloud-container-identifiers` has the Mini container,
  `aps-environment=production`.
- Acceptance: on two devices with the same iCloud account, enable receiving in the iPhone
  Library, send from iPad, and verify on a second Wi-Fi with Location Services disabled.
  Switch off Wi-Fi mid-download, reconnect, and verify a single offline-playable copy.
  New transfers are saved flat in `Documents/Downloads`, and existing `From iPad/<id>`
  tracks retain their original paths. Background refresh and silent pushes are opportunistic.

## Legacy iOS Tauri pipeline (frozen)

- `scripts/build-ios.sh [--install]`: full Xcode via `DEVELOPER_DIR`, project-local Rust,
  `xcodegen generate` after editing `src-tauri/gen/apple/project.yml`; never append
  `KEY=VALUE` after `--` (Tauri forwards them to cargo); team `9SVGN86A32`, bundle
  `com.alger.music.ios`, min iOS 16. The development provisioning profile expired
  2026-11-01 — re-sign before any device install.
- iOS WKWebView has no reliable JS dialogs (`prompt`/`confirm`); all playlist forms use
  in-app HTML overlays (`frontend/src/dom.ts`). `tauri-plugin-dialog`'s async `confirm`
  used as a boolean once caused "cancel still sends the write".
- Mobile layout: `frontend/src/mobile.css` (≤900px); song rows use semantic classes, never
  `nth-child` column hiding; narrow screens hide the sidebar playlist list, so 我的歌单
  renders its own overview (`renderPlaylistOverview`).
- iOS download dir is always recomputed as the current sandbox `Documents/AlgerMusic`
  (container UUID changes across reinstalls; never trust a persisted absolute path);
  session stays in `Library/Application Support/AlgerMusicPlayer/session.json`.

## Known limitations / pending

- Scanner does not remove ghost index entries for externally deleted files; cancel/retry
  stream isolation beyond 600s and deep-directory permission error aggregation are open.
- Online PCM fallback may wait for the full file; progressive playback performance is
  unquantified.
- Real-account NetEase login end-to-end, large remote-playlist operations and sustained
  network playback/download recovery are validated via trial feedback, not automation.
- Cover Art Archive real-network cover fetch and AcoustID fingerprinting are unverified
  (no key, no fpcalc installed).
- AppModel GUI orchestration needs more integration evidence. Pre-2026-12-01 handover
  detail survives only in OC session transcripts, not in this file.
