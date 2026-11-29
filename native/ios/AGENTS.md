# AGENTS — iOS 完整版（`ios/full` 分支）

Always use English for agent work. Be ultra-concise and minimize token use without skipping required checks.

> 本文件已入库，任何 AI / 机器检出本分支即可读到。根目录 `AGENTS.md`（本地，
> 不入库）管 macOS 试用版，职责互不覆盖；两边冲突时以各自分支范围为准。

## 分支使命

**iOS 完整版**：
按阶段在同一工作树上持续演进；iPhone 与 iPad 使用同一个 SwiftUI App、
同一套服务与本地数据。

> **计划载体**：最初的 `AlgerMusic-iOS-Implementation-Plan.md` 只存在于
> `.artifacts/`（不入库），已随清理丢失，**不再引用、不再重建**；阶段
> 状态与验收记录以本文件 + `DEV.md`「iOS 完整版」进度章节为准。

- 安装身份 `com.alger.music.ios.full`，显示名 `Alger Music`，App Store Connect
  使用独立应用记录。原 `com.alger.music.ios.minimal` 只用于 `ios/mini`。
  两款 App 可同时安装，各自使用系统分配的数据容器。
- 设置 → Music Folders 通过系统文件选择器关联原文件夹。歌曲可原地排队播放、
  改名或在授权范围内移动，删除原文件需要确认。取消关联只移除授权记录。
- **阶段 1 已落地**：免登录离线启动（本地启动与账号状态分离）、四页签
  （发现 / 媒体库 / 收藏 / 搜索，各留导航状态）、本机曲库
  （`LocalLibraryStore` 直接扫 `Documents/Downloads/`，不依赖下载队列）、
  分区搜索（本机在上 / 网络在下）、迷你播放条 +「正在播放」原生 sheet
  （顶部横杆按钮收起 + 系统下拉，收起后页签/页面/滚动位置保留；
  2026-11-16 起迷你条为原生胶囊样式，支持**单栏收纳**：滑动列表内容
  收成单栏、滚回顶部或再点当前页签恢复，见 `MiniPlayerScrollWatcher`）、
  `NetworkMonitor`（NWPathMonitor，可注入测试状态）。
- **阶段 2 已落地**：下载中心（`DownloadStore` + `dl.*`，统一下载状态
  `DownloadCenter`）、角标与入口（**只在媒体库页签图标 + 标题栏**，
  列表里的静态「下载」行已移除）、持久下载 / 收听历史
  （`HistoryTable`，各默认 7 天、策略与清除各自独立、**持久清除水位**）、
  短期「近期」列表（`RecentDownloadStore`：完成项 24 小时、失败项到显式
  隐藏）、**待联网任务**（`PendingDownloadStore`：断网不丢请求、持久去重、
  同一任务身份、并发推进互斥）。
- **阶段 3 已落地**：发现页首屏 = 私人 FM 大入口
  （登录后加载整批播放，已加载批次进二级页）+ 每日推荐大入口
  （`net.dailySongs`）+ 歌单雷达 2 条预览与
  「查看全部」（`net.topPlaylists`，匿名可用）；收藏页 = 账号下
  网络歌单（`net.userPlaylists`）/ 关注艺人（`net.artistSublist` →
  `net.artistTopSongs` 可播）/ 收藏专辑（`net.albumSublist` →
  `albumCatalogSongs` 可播）。新增 `CatalogModels` / `CatalogBridge`
  （独立 BridgeService 扩展，既有文件不动）/ `CatalogRequestTracker`
  （代数 + 账号双维度过期裁决，换账号旧结果绝不落地）/ App 层
  `CatalogDiscoverStore` / `CatalogFavoritesStore` / `CatalogViews`；
  歌单与专辑只读，编解码夹具回归在 `CatalogBridgeTests`。
  搜索支持歌曲、歌单、专辑和艺人，结果上方本地、下方网络；新桥接
  `net.searchCatalog` 处理非歌曲类型。媒体库支持导入与本地歌单管理；
  正在播放内可查看同步歌词（含离线同名 `.lrc`）和调整队列。
- **阶段 4 已落地**：同一 target 支持 iPhone 和 iPad。iPad 宽窗使用侧栏
  和右侧播放面板，窄窗使用底部四入口与原生播放 sheet。几何变化共享同一组
  导航栈与播放状态。通用 App Store 签名 IPA 已导出，验收记录见 `DEV.md`。
- 阶段边界纪律：**不造假生产按钮或远程数据**——未接阶段的能力用空态 /
  能力边界呈现（如发现/收藏页的「后续版本提供」分区）。
- **显式后续项（未排期，做前先在本文件立项）**：
  1. **顺序 / 循环 / 随机播放模式**：队列循环策略（单曲循环 / 列表循环 /
     随机），含「正在播放」与迷你条的模式指示、切模式时的队列语义与
     持久化；`PlayerController` 目前只在队列内顺序推进（`playNext` /
     `playPrevious`），这是唯一缺口。
- **阶段 2 的两条纪律**（中期验收固化）：
  1. **尝试与桥接响应必须在一个职责点内协调**（`DownloadStore.enqueue/retry`）：
     先记尝试、再同步状态 —— 否则瞬间完成的下载会被后记的尝试重写成
     `pending`，重复回调还会重复计数；
  2. **桥接没有取消命令**：不能做假取消按钮。待联网任务「正在开始」时
     取消必须禁用并说明；已经交给桥接的下载只能让它跑完。

## 技术路线（已定，勿再讨论）

**原生 SwiftUI iOS App + Rust 静态库**，与 `native/macos` 同代架构。

- **禁止**沿用 `crates/alger-bridge` 的 stdio 子进程模型：iOS 不允许 fork/exec。
  `crates/alger-bridge` 已拆出 **lib target**（`Bridge` / `dispatch`），
  `crates/alger-ffi` 是它的 **进程内 C ABI 封装**（staticlib）。
- **复用** JSON-line 协议语义（dispatch 方法名 / 错误码），Swift 端心智不变；
  传输改为：Rust 把每条协议行交给 Swift 注册的**行回调**。
- UI / 分层照抄 `native/macos`：SwiftPM 包、AlgerKit（客户端 + 播放器 + 下载）、
  App 层（状态中枢 + 页面）、AVFoundation 播放。
- `src-tauri/gen/apple`（Tauri iOS 管线）与 `scripts/build-ios.sh` 在本分支
  **冻结不动**，仅作签名 / 真机安装（devicectl）命令参考。

## 目录（现状）

```
crates/alger-bridge/src/lib.rs   桥接核心（Bridge / dispatch）：stdio 与 FFI 共用
crates/alger-ffi/src/lib.rs      进程内 C ABI：init / call / shutdown + 行回调
native/ios/ffi/alger_ffi.h       C 头文件（与 alger-ffi 的 C ABI 一一对应）
native/ios/Package.swift         SwiftPM：binaryTarget(AlgerFFI) + AlgerKit + 测试
native/ios/Sources/AlgerKit/     桥接与协议：FFIClient / BridgeService / BridgeModels；
                                 路径与登录：ContainerPaths / LoginCookie /
                                 NetworkMonitor（可注入测试状态）；
                                 播放：PlayerController（音源解析钩子 + 真实播放
                                 开始回调）/ PlaybackQueue / PlaybackLyrics
                                 （+ Loader / Service 同步歌词）；
                                 下载与历史：DownloadStore / DownloadCenter
                                 （统一下载状态，内含 PendingDownloadStore
                                 待联网任务）/ RecentDownloads（短期列表）/
                                 HistoryModels + HistoryStore（持久历史 + 清除水位）；
                                 本机曲库：LocalLibraryStore / LocalLibraryModels /
                                 LocalMediaReference / LocalPlaylists /
                                 LocalImportIndex / LocalFileImporter /
                                 MediaDirectoryWatcher（Downloads 目录观察）；
                                 网络目录（阶段 3）：CatalogModels / CatalogBridge /
                                 OnlineCatalogBridge / CatalogRequestTracker；
                                 音源（动态音源 + 最佳候选）：SourceBridge
                                 （`src.customSources.*`、`resolveBest`）；
                                 iPad 形态：AdaptiveLayoutPolicy
native/ios/Sources/AlgerApp/     SwiftUI 应用层：AlgerIOSApp（iPhone 四页签壳与
                                 iPad 自适应壳的设备分流）/ AppModel（状态中枢）/
                                 AdaptiveIPadShell + AdaptivePlayerPanel（iPad
                                 侧栏 / 检查面板双形态）/ Discover / Library /
                                 Favorites / Search（四页签）/ LocalLibraryViews /
                                 CatalogViews + CatalogDiscoverStore +
                                 CatalogFavoritesStore / LocalSearchCatalog /
                                 NowPlayingSheet / MiniPlayerBar +
                                 MiniPlayerScrollWatcher（迷你条单栏收纳滚动监听）/
                                 DownloadsView（下载中心）/ HistoryViews /
                                 SettingsView / CustomSourcesSettingsView
                                 （动态音源：添加/刷新/启停/验证/回退）/
                                 LoginView / ElderUI / AppStrings
native/ios/Tests/AlgerKitTests/  Swift 包回归（组合态测试，宿主跑；
                                 编解码夹具：CatalogBridgeTests /
                                 OnlineCatalogBridgeTests / SourceBridgeTests）
native/ios/UITests/              AcceptanceUITests（AlgerUITests target，隔离
                                 模拟器验收）
native/ios/App/project.yml       Xcode 工程唯一真源（xcodegen 生成 .xcodeproj，
                                 生成的 .xcodeproj 不入库）
scripts/build-ios-ffi.sh         构建各平台 slice → libs/AlgerFFI.xcframework
scripts/test-ios-swift.sh        宿主（macOS）跑 Swift 包测试
scripts/build-ios-app.sh         生成工程 + xcodebuild 构建（sim / device）
```

## 命令（都从仓库根跑）

```sh
# 1) FFI 静态库 → xcframework（macOS 宿主测试 / iOS 真机 / 模拟器 共用一份）
sh scripts/build-ios-ffi.sh all        # 产物：native/ios/libs/AlgerFFI.xcframework（不入库）

# 2) Swift 包测试（宿主 arm64 macOS；缺 xcframework 会自动先构建）
sh scripts/test-ios-swift.sh

# 3) iOS 应用构建
sh scripts/build-ios-app.sh sim                    # 模拟器 Debug（不签名）
sh scripts/build-ios-app.sh device                 # 真机 Debug（Team MFMGY838LG 自动签名）
sh scripts/build-ios-app.sh device --install       # 真机构建并安装（devicectl）

# 4) Rust 侧测试
cargo test --manifest-path crates/alger-core/Cargo.toml
cargo test --manifest-path crates/alger-bridge/Cargo.toml
cargo test --manifest-path crates/alger-ffi/Cargo.toml
```

## 硬约束

1. **保真继承现状**：不动 `native/macos` 与 `crates/*` 既有行为；改 `alger-core`
   必须先跑它的测试，改桥接相关才跑 `alger-bridge` / `alger-ffi` 测试。
2. **iOS 路径与后台**：
   - 会话 / 设置落 `Application Support/AlgerMusic/`，下载落
     `Documents/Downloads/`（**文件 App 可见**）；路径 **一律由 Swift 计算后
     传给 Rust**（`ContainerPaths`）——`alger-core` 里的 `dirs` crate 在 iOS
     不可靠；
   - 后台播放：`UIBackgroundModes: audio` + AVAudioSession `.playback`；
   - 登录：WKWebView 只用于登录页，取 `MUSIC_U` Cookie 交桥接校验后落盘。
3. **签名**：Team `MFMGY838LG`（JI DING，付费团队；与旧 Tauri 团队
   `9SVGN86A32` 的区别见「已知坑」）；bundle id `com.alger.music.ios.full`
   （不与 Tauri 版 `com.alger.music.ios` 冲突）。
4. **不破坏既有资产**：`dist/`、`~/Library` 用户数据、`.tools/` 一律不碰；
   Tauri iOS 工程不改不删。

## 已知坑（踩过的，别再踩）

- **`DEVELOPER_DIR` 必须指向完整 Xcode**（`/Applications/Xcode.app/Contents/Developer`）：
  否则 iOS 交叉编译时 ring 的 build script 找不到 `iphoneos` SDK。
- **xcframework 不入库**：换机器 / 干净检出后，先跑 `scripts/build-ios-ffi.sh all`，
  否则 SwiftPM 载入 `binaryTarget` 直接失败。
- **shell 变量后紧跟全角标点**必须写成 `${VAR}`：非 UTF-8 locale 下 bash 会把
  全角字节并入变量名（`$MODE）` → `unbound variable`）。
- **部署目标 iOS 16**（`NavigationStack` 需要 16+）。
- **模拟器 slice 只有 arm64**（Apple Silicon）；构建模拟器用
  `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`。
- **行回调的字符串所有权转给 Swift**：Swift 侧必须 `free()`（见
  `FFIClient.swift` 的 `deliver`）；漏 free 会泄漏，重复 free 会崩。
- **C 回调没有 context 指针**：响应行靠 **进程级唯一 id** 路由（`FFIRegistry`）；
  事件行无 id，广播给全部客户端。
- **xcodegen 生成的 Info.plist 是静态文件**：版本号必须写成
  `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`——写死会让
  `xcodebuild CURRENT_PROJECT_VERSION=…` 覆盖失效（TestFlight 构建号被判重复）。
- **归档产物在 `.artifacts/ios-archive/`**（`clean.sh` 会清掉）；`.ipa` 在
  `.artifacts/ios-export/`。未签名包（`--no-sign`）只能本地看，**不能上传**。
- **签名团队是 `MFMGY838LG`（JI DING）**，不是 Tauri 版用的 `9SVGN86A32`：
  后者在本机 Xcode **没有账号**（报 No Account for Team / No Team Found in
  Archive）；前者是当前登录账号所属的**付费**团队，且钥匙串里已有
  Apple Distribution 证书。换团队时同步改 `project.yml` 的
  `DEVELOPMENT_TEAM` 与 `build-ios-testflight.sh` 的 `TEAM_ID`。
- **`CODE_SIGN_IDENTITY` 必须留空**（xcodegen 默认写 "iPhone Developer" 会
  匹配**开发**描述文件 → 导出报 No profiles for ... App Store；手写
  "Apple Distribution" 又报 conflicting provisioning settings）。
  留空由 Xcode 按 Archive 动作自动选分发身份 + App Store 描述文件
  （需 `-allowProvisioningUpdates` 让它自动建 App ID 与描述文件）。
- **CLI 归档的 Team 元数据为空**：`xcodebuild archive`（身份留空）写出的
  `xcarchive/Info.plist → ApplicationProperties.SigningIdentity / Team`
  是空串 → **Organizer 会报 "No Team Found in Archive"**（Organizer 会把
  归档**复制**进 `~/Library/Developer/Xcode/Archives/`，拖新包前先删旧副本）。
  两种解法：
  - **上传 .ipa 就行**（推荐）：Transporter.app 拖入
    `.artifacts/ios-export/AlgerMusicFull.ipa`，或 `altool --upload-app`
    （都 **不需要** Organizer）；
  - 要让 Organizer 可用：门户 **手动**建一个 App Store 描述文件（非
    Xcode managed），工程改 `CODE_SIGN_STYLE: Manual` +
    `PROVISIONING_PROFILE_SPECIFIER`（Xcode 自动建的描述文件带
    "Xcode managed" 标记，手动签名不认）。
