# AGENTS — iOS Mini (`ios-mini` branch)

Always use English for agent work. Be ultra-concise and minimize token use without skipping required checks.

Checked in so any checkout can read it. The root `AGENTS.md` (local, gitignored) governs
the macOS trial; scopes do not overlap — on conflict, each file wins within its own branch.

## Mission

A minimal iPhone play & download app for mom:

- Elder-friendly: large type, large buttons, shallow hierarchy; black/white theme follows the system.
- On Wi-Fi, Explore opens by default: anonymous search, playback and trending playlists;
  after NetEase login also Personal FM, daily recommendations, followed artists and their
  new tracks. Built-in and custom sources are managed manually.
- Off Wi-Fi, Play opens by default: sequential/shuffle playback of app files and
  shared-folder audio. Cellular is opt-in — search, public artist tracks and
  standard-quality preview only, with usage estimates. Downloads always use Wi-Fi at the
  best available quality.
- Online tracks play as a temp queue, then playback returns to the local queue. Covers and
  lyrics are fetched on Wi-Fi only and stored locally.
- Out of scope: playlist management, equalizer, localization, desktop feature parity.
- Shared folders (Library → Shared Folders): associate directories from Files (e.g. VLC);
  play in place, rename, move within the authorized directory, delete originals after
  confirmation. Unlinking only removes the grant. "Clean up" hides finished records;
  "Show full history" expands them.
- Uses the existing App Store Connect record `com.alger.music.ios.minimal`, test group and
  install identity.

## Tech route (decided — do not re-discuss)

Native SwiftUI app + Rust static library, same-generation architecture as `native/macos`.

- No stdio subprocess (iOS cannot fork/exec): `crates/alger-bridge` exposes a lib target
  (`Bridge` / `dispatch`); `crates/alger-ffi` wraps it as an in-process C ABI staticlib.
- Reuse the JSON-line protocol semantics (method names / error codes); transport = Rust
  hands each protocol line to a Swift-registered line callback.
- UI/layering mirrors `native/macos`: SwiftPM package, AlgerKit (client + player +
  downloads), App layer (state hub + pages), AVFoundation playback.
- `src-tauri/gen/apple` and `scripts/build-ios.sh` (Tauri iOS pipeline) are frozen on this
  branch — signing/devicectl reference only.

## Layout

```
crates/alger-bridge/src/lib.rs   bridge core (Bridge/dispatch), shared by stdio and FFI
crates/alger-ffi/src/lib.rs      in-process C ABI: init/call/shutdown + line callback
native/ios/ffi/alger_ffi.h       C header matching the alger-ffi ABI
native/ios/Package.swift         SwiftPM: binaryTarget(AlgerFFI) + AlgerKit + tests
native/ios/Sources/AlgerKit/     FFIClient / BridgeService / models / player / downloads
native/ios/Sources/AlgerApp/     SwiftUI app layer (Explore / Play / Library)
native/ios/App/project.yml       sole source of truth for the Xcode project (xcodegen)
scripts/build-ios-ffi.sh         build all slices → libs/AlgerFFI.xcframework
scripts/test-ios-swift.sh        run Swift package tests on the macOS host
scripts/build-ios-app.sh         generate project + xcodebuild (sim / device)
```

## Commands (from repo root)

```sh
sh scripts/build-ios-ffi.sh all              # xcframework → native/ios/libs/ (not committed)
sh scripts/test-ios-swift.sh                 # host tests; builds the xcframework if missing
sh scripts/build-ios-app.sh sim              # simulator Debug, unsigned
sh scripts/build-ios-app.sh device           # device Debug, automatic signing (Team MFMGY838LG)
sh scripts/build-ios-app.sh device --install # build + install via devicectl
cargo test --manifest-path crates/alger-core/Cargo.toml
cargo test --manifest-path crates/alger-bridge/Cargo.toml
cargo test --manifest-path crates/alger-ffi/Cargo.toml
```

## Hard constraints

1. Preserve existing behavior of `native/macos` and `crates/*`; changes to `alger-core`
   require its tests, bridge changes require `alger-bridge`/`alger-ffi` tests.
2. iOS paths & background: session/settings in `Application Support/AlgerMusic/`,
   downloads in `Documents/Downloads/` (Files-visible); all paths are computed by Swift
   (`ContainerPaths`) and passed to Rust — the `dirs` crate is unreliable on iOS.
   Background playback: `UIBackgroundModes: audio` + AVAudioSession `.playback`. Network
   tiers: Wi-Fi, cellular preview and offline bridging use separate permissions; losing
   Wi-Fi closes the Wi-Fi bridge and pauses in-flight downloads.
3. Signing: Team `MFMGY838LG`, automatic; bundle id `com.alger.music.ios.minimal` (must
   not collide with the Tauri build `com.alger.music.ios`).
4. Never touch `dist/`, `~/Library` user data or `.tools/`; never modify or delete the
   Tauri iOS project.

## Known pitfalls (do not re-step)

- `DEVELOPER_DIR` must point at full Xcode (`/Applications/Xcode.app/Contents/Developer`),
  or ring's build script cannot find the `iphoneos` SDK when cross-compiling.
- The xcframework is not committed: on a clean checkout run `scripts/build-ios-ffi.sh all`
  first, or SwiftPM fails loading the `binaryTarget`.
- Write `${VAR}` (braced) when a shell variable is followed by full-width punctuation — in
  non-UTF-8 locales bash merges the bytes into the variable name (`$MODE）` → unbound).
- Deployment target iOS 16 (`NavigationStack` needs 16+).
- Simulator slice is arm64-only (Apple Silicon); build sims with
  `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`.
- Line-callback string ownership transfers to Swift: `FFIClient.deliver` must `free()`
  exactly once — a leak otherwise, a crash on double-free.
- The C callback has no context pointer: response lines route by process-unique id
  (`FFIRegistry`); event lines have no id and broadcast to all clients.
- The xcodegen Info.plist is static: versions must be `$(MARKETING_VERSION)` /
  `$(CURRENT_PROJECT_VERSION)` — hardcoding breaks `xcodebuild CURRENT_PROJECT_VERSION=…`
  overrides (TestFlight rejects duplicate build numbers).
- Archives land in `.artifacts/ios-archive/` (removed by `clean.sh`), IPAs in
  `.artifacts/ios-export/`; unsigned (`--no-sign`) packages are local-only, never uploadable.
- Signing/release follows the
  [Mini TestFlight runbook](../../DEV.md#ios-mini-testflight-release--verification).
  Leave `CODE_SIGN_IDENTITY` empty for automatic signing; with a registered Mini App Store
  profile use `ALGER_MINI_PROFILE_UUID` + manual distribution signing.
- CLI archives have empty Team metadata → Organizer reports "No Team Found in Archive"
  (Organizer copies archives into `~/Library/Developer/Xcode/Archives/`; delete the old
  copy before dragging in a new one). Fixes: upload the `.ipa` directly (Transporter or
  `altool --upload-app`, no Organizer needed — preferred), or create a non-Xcode-managed
  App Store profile in the portal and set `CODE_SIGN_STYLE: Manual` +
  `PROVISIONING_PROFILE_SPECIFIER` (Xcode-managed profiles are rejected by manual signing).

## Release follow-up after 1.1

- Retire the temporary path-unification code in the next release. New transfers use the
  same flat `Documents/Downloads` destination as direct downloads. Before removing the
  legacy `From iPad/<id>` lookup, verify that a device upgrading directly from 0.9.1 can
  still play and delete existing files and that migration preserves their metadata.
- After TestFlight availability is verified, follow the local root `AGENTS.md` procedure
  for recalculating the expiration and updating the existing calendar reminder.
