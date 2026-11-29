import AlgerKit
import Combine
import Foundation
import SwiftUI

/// 应用状态中枢（iOS 完整版）。
///
/// **本地启动与账号状态分离**（第一阶段骨架）：
/// - **本地**：本机曲库与播放不依赖桥接 —— 未登录、断网、服务初始化失败时
///   仍可浏览 `Documents/Downloads/` 并播放；
/// - **账号**：会话快照只影响网络功能（发现 / 收藏 / 网络搜索 / 下载），
///   失败以可重试的提示呈现，不再阻塞整个 App；
/// - **联网**：`NetworkMonitor`（NWPathMonitor）订阅，状态变化转发给
///   AppModel 的观察者；测试可经 NetworkMonitor 注入固定状态。
@MainActor
final class AppModel: ObservableObject {
    // MARK: 导航

    /// 四个页签（顺序：发现 → 媒体库 → 收藏 → 搜索）；各自保留导航栈。
    enum Tab: String, Hashable {
        case discover, library, favorites, search
    }

    @Published var selectedTab: Tab = .discover {
        didSet {
            // 切页签恢复完整迷你条：新页可能就在顶部，且与「再点当前页签
            // scroll-to-top 恢复」同族交互，不能停在旧页的收纳状态。
            if oldValue != selectedTab, isMiniPlayerCompacted {
                isMiniPlayerCompacted = false
            }
        }
    }
    /// 「正在播放」sheet（迷你播放条点按打开；收起后页签 / 页面 / 滚动位置不变）。
    @Published var isNowPlayingPresented = false
    /// 迷你播放条「单栏收纳」（原生 Music / 播客行为）：滑动列表内容 →
    /// 收成单栏小胶囊；滚回顶部（含再点当前页签触发的 scroll-to-top）→
    /// 恢复完整态。由 `MiniPlayerScrollWatcher` 依真实滚动驱动，切页签复位。
    @Published var isMiniPlayerCompacted = false
    /// 可关闭的提示（登录失败等；可逆，不阻塞界面）。
    @Published var alertMessage: String?
    /// 顶部操作提示（**一条**；随真实阶段原地更新；见 `OperationToast`）。
    @Published private(set) var operationToast: OperationToast?
    /// 进行中的下载（歌曲 id 集合；**统一下载状态的对外投影**）。
    ///
    /// 曲目行据此显示真实忙碌态（不用假计时）：下载中心是嵌套的
    /// `ObservableObject`，不投影的话界面收不到它的变化。
    @Published private(set) var activeDownloadSongIDs: Set<Int64> = []
    /// 本机歌单（对外投影；新建 / 删除 / 入单后界面立即刷新）。
    @Published private(set) var localPlaylists: [LocalPlaylist] = []
    /// 「加入本地歌单」的待办（对外投影；下载中心据此展示可重试入口）。
    @Published private(set) var playlistAddIntents: [PlaylistAddIntent] = []

    // MARK: 服务与状态

    @Published private(set) var client: FFIClient?
    @Published private(set) var service: BridgeService?
    /// 桥接不可用原因（可重试；本地播放不受影响）。
    @Published private(set) var bridgeIssue: String?
    @Published private(set) var session: SessionSnapshot?
    @Published private(set) var account: AccountInfo?
    /// 会话读取失败原因（非致命；按未登录处理）。
    @Published private(set) var sessionIssue: String?
    @Published private(set) var isReady = false

    let network = NetworkMonitor()
    let player = PlayerController()
    /// 本机曲库（不依赖下载队列 / 桥接）。
    let localLibrary: LocalLibraryStore
    /// 下载历史（默认保留 7 天；与收听历史各自独立）。
    let downloadHistory: DownloadHistoryStore
    /// 收听历史（默认保留 7 天；与下载历史各自独立）。
    let listeningHistory: ListeningHistoryStore
    /// 待联网下载任务（断网时保存；联网后按同一身份恢复）。
    let pendingDownloads: PendingDownloadStore
    /// 「加入本地歌单」的待办意图（持久化；文件没就位时先存目标）。
    let playlistIntents: PlaylistAddIntentStore
    /// 近期下载（短期列表：完成项 24 小时、失败项到显式隐藏；独立于历史）。
    let recentDownloads: RecentDownloadStore
    /// 下载中心：**统一**的近期下载状态（角标 / 入口 / 近期列表同源）。
    let downloadCenter: DownloadCenter
    @Published private(set) var downloads: DownloadStore?

    private var downloadsDirectory: URL?
    private var isConnecting = false
    private var cancellables: Set<AnyCancellable> = []
    /// 提示自动消失的定时任务（成功后 / 失败后几秒收起）。
    private var toastDismissTask: Task<Void, Never>?
    /// 播放类提示 id（按歌曲 id 记；同一次播放原地更新）。
    private var playbackToastIDs: [Int64: UUID] = [:]
    /// 下载类提示 id（按歌曲 id 记）。
    private var downloadToastIDs: [Int64: UUID] = [:]
    /// 媒体目录观察器：Files App 同屏增删 Downloads 文件后自动重扫
    /// （去抖、有界、退后台挂起；见 `MediaDirectoryWatcher`）。
    private var libraryWatcher: MediaDirectoryWatcher?

    init(
        localLibrary: LocalLibraryStore? = nil,
        downloadHistory: DownloadHistoryStore? = nil,
        listeningHistory: ListeningHistoryStore? = nil,
        pendingDownloads: PendingDownloadStore? = nil,
        recentDownloads: RecentDownloadStore? = nil,
        playlistIntents: PlaylistAddIntentStore? = nil
    ) {
        self.localLibrary = localLibrary ?? LocalLibraryStore()
        self.downloadHistory = downloadHistory ?? DownloadHistoryStore(
            fileURL: Self.defaultHistoryFile(named: "downloads")
        )
        self.listeningHistory = listeningHistory ?? ListeningHistoryStore(
            fileURL: Self.defaultHistoryFile(named: "listens")
        )
        self.pendingDownloads = pendingDownloads ?? PendingDownloadStore(
            fileURL: Self.defaultHistoryFile(named: "pending-downloads")
        )
        self.recentDownloads = recentDownloads ?? RecentDownloadStore(
            fileURL: Self.defaultHistoryFile(named: "recent-downloads")
        )
        self.playlistIntents = playlistIntents ?? PlaylistAddIntentStore(
            fileURL: PlaylistAddIntentStore.defaultFileURL()
        )
        self.downloadCenter = DownloadCenter(
            recent: self.recentDownloads,
            pending: self.pendingDownloads
        )
        network.start()
        // 联网状态变化转发给 AppModel 观察者（界面据此刷新提示）。
        network.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 恢复联网 → 自动推进待联网任务（同一任务身份，不重复下载）。
        network.$isOnline
            .removeDuplicates()
            .sink { [weak self] online in
                guard online else { return }
                Task { await self?.flushPendingDownloads() }
            }
            .store(in: &cancellables)
        // 统一下载状态 → 对外投影（曲目行的真实忙碌态）。
        downloadCenter.$activeTasks
            .map { Set($0.map(\.id)) }
            .removeDuplicates()
            .sink { [weak self] ids in self?.activeDownloadSongIDs = ids }
            .store(in: &cancellables)
        // 本机歌单 → 对外投影（「加入本地歌单」菜单立即反映新建 / 删除）。
        self.localLibrary.playlists.$playlists
            .sink { [weak self] lists in self?.localPlaylists = lists }
            .store(in: &cancellables)
        // 入单待办 → 对外投影（下载中心展示「等待加入歌单」+ 重试）。
        self.playlistIntents.$items
            .sink { [weak self] items in self?.playlistAddIntents = items }
            .store(in: &cancellables)
        // 真实有效播放 → 收听历史（一次有效开始记一条）+ 顶部提示。
        player.onPlaybackStarted = { [weak self] start in
            self?.listeningHistory.recordPlay(
                song: start.song,
                isLocal: start.isLocal,
                sourceLabel: start.sourceLabel
            )
            self?.finishPlaybackToast(for: start)
        }
        // 解析阶段：真实提示「解析中」（不是假进度）。
        player.onRemoteResolving = { [weak self] song in
            self?.markResolving(song)
        }
        // 取链失败 / AV 失败：如实反馈。
        player.onRemoteResolveFailed = { [weak self] song, message in
            self?.finishPlaybackToast(with: message, for: song, kind: .failure)
        }
        player.onPlaybackFailed = { [weak self] song, message in
            self?.finishPlaybackToast(with: message, for: song, kind: .failure)
        }
    }

    var isLoggedIn: Bool { session?.loggedIn == true }
    var isOnline: Bool { network.isOnline }

    /// 历史文件默认位置（容器不可用时退回临时目录，不影响启动）。
    private static func defaultHistoryFile(named name: String) -> URL {
        if let url = try? ContainerPaths.historyFile(named: name) { return url }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(name)-history.json")
    }

    // MARK: 顶部操作提示（一条；随真实阶段更新）

    /// 开始一次操作提示（返回 id；后续用同一 id **原地更新**）。
    @discardableResult
    func beginOperation(_ message: String, detail: String? = nil) -> UUID {
        toastDismissTask?.cancel()
        let toast = OperationToast(id: UUID(), kind: .progress, message: message, detail: detail)
        operationToast = toast
        return toast.id
    }

    /// 更新进行中的提示（同一 id → 原地更新；不新增一条）。
    func updateOperation(
        id: UUID,
        message: String,
        detail: String? = nil,
        kind: OperationToast.Kind = .progress
    ) {
        guard let current = operationToast, current.id == id else { return }
        operationToast = OperationToast(id: current.id, kind: kind, message: message, detail: detail)
    }

    /// 结束提示（成功 / 失败 / 说明）：几秒后自动消失。
    ///
    /// 失败的下载 **仍保留在下载中心** 可重试 —— 这里只是顶部提示。
    func endOperation(
        id: UUID,
        message: String,
        detail: String? = nil,
        kind: OperationToast.Kind
    ) {
        // 已被别的操作替换 → 不动当前提示，也 **不** 安排收起
        // （否则会把更新的那一条提前清掉）。
        guard operationToast?.id == id else { return }
        updateOperation(id: id, message: message, detail: detail, kind: kind)
        scheduleToastDismiss()
    }

    /// 自动收起（成功 / 失败几秒后）。
    private func scheduleToastDismiss() {
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.operationToast = nil
        }
    }

    /// 手动收起顶部提示（宿主可见的关闭入口用）。
    func dismissOperationToast() {
        toastDismissTask?.cancel()
        operationToast = nil
    }

    // MARK: 加入本地歌单

    /// 「加入本地歌单」的编排（依赖注入，便于测试与复用）。
    private lazy var playlistAdder = PlaylistAddCoordinator(
        playlists: localLibrary.playlists,
        intents: playlistIntents,
        localTrack: { [weak self] songID in self?.localTrack(forSongID: songID) },
        isOnline: { [weak self] in self?.isOnline ?? false },
        isDownloadActive: { [weak self] songID in self?.downloads?.isActive(songID: songID) ?? false },
        enqueue: { [weak self] song, targets in
            guard let self, let downloads = self.downloads else {
                throw FFIClientError.bridge(
                    code: "Unavailable",
                    message: "The music service is not connected, so the download could not start."
                )
            }
            let ok = await downloads.enqueue(
                song: song,
                directory: self.downloadsDirectory?.path,
                targets: targets,
                // **opt-in**：iOS 下载把专辑封面嵌进音频文件。
                artwork: ArtworkRequest(song: song)
            )
            guard ok else {
                throw FFIClientError.bridge(
                    code: "Business",
                    message: downloads.lastError ?? "The download could not be started."
                )
            }
        },
        savePending: { [weak self] song in
            guard let self else { return }
            self.pendingDownloads.add(song: song)
            self.downloadCenter.reloadPending()
        }
    )

    /// 把远端曲目加入本地歌单。
    ///
    /// - 文件已就位 → 立即入单；
    /// - 否则 → 目标持久化，下载完成且文件验证通过后自动入单；
    /// - 断网 → 目标照样保存，联网后自动开始；
    /// - 歌单已被删除 → 失败提示，**不重建歌单**。
    func addRemoteSongToPlaylist(_ song: RemoteSong, playlistID: UUID) async {
        let toastID = beginOperation("Adding to playlist…", detail: song.name)
        let outcome = await playlistAdder.add(song: song, to: playlistID)
        switch outcome {
        case .added(let playlistName, let trackName):
            endOperation(
                id: toastID,
                message: "Added to \(playlistName)",
                detail: trackName,
                kind: .success
            )
        case .alreadyPresent(let playlistName, let trackName):
            endOperation(
                id: toastID,
                message: "Already in \(playlistName)",
                detail: trackName,
                kind: .info
            )
        case .queued(let playlistName, let trackName):
            endOperation(
                id: toastID,
                message: "Downloading for \(playlistName)",
                detail: "\(trackName) is added when the download finishes.",
                kind: .info
            )
        case .waitingForNetwork(let playlistName, let trackName):
            endOperation(
                id: toastID,
                message: "Waiting for network",
                detail: "\(trackName) will be added to \(playlistName) once the download completes.",
                kind: .info
            )
        case .failed(let message):
            endOperation(
                id: toastID,
                message: "Could not add to playlist",
                detail: message,
                kind: .failure
            )
        }
    }

    /// 重试一条「加入歌单」待办（下载失败 / 断网后在下载中心手动重试）。
    func retryPlaylistAdd(_ intent: PlaylistAddIntent) async {
        await addRemoteSongToPlaylist(intent.song, playlistID: intent.playlistID)
    }

    /// 本机曲库里对应这首歌的曲目（**文件必须真实存在**才返回）。    ///
    /// 优先用曲库扫出来的曲目（名称 / 艺人 / 专辑完整）；曲库还没扫到时
    /// 退回队列里已完成任务的文件路径（同样是真实落盘文件）。
    private func localTrack(forSongID id: Int64) -> LocalTrack? {
        if let track = localLibrary.tracks.first(where: { $0.songID == id }) {
            return track
        }
        guard let task = downloads?.tasks.first(where: { $0.id == id && $0.isDone }),
              !task.path.isEmpty
        else { return nil }
        let url = URL(fileURLWithPath: task.path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return LocalTrack(
            id: LocalLibraryStore.standardized(url.path),
            name: task.name,
            artist: task.artist,
            album: task.album,
            url: url,
            fileSize: 0,
            modifiedAt: nil,
            songID: id
        )
    }

    /// 入单对账：把 **已就绪** 的待办写进歌单（下载完成 / 启动 / 回前台）。
    private func reconcilePlaylistAdds() {
        let report = playlistAdder.reconcile()
        for entry in report.added {
            let toastID = beginOperation("Added to playlist", detail: entry)
            endOperation(id: toastID, message: "Added to playlist", detail: entry, kind: .success)
        }
        for entry in report.dropped {
            let toastID = beginOperation("Playlist removed", detail: entry)
            endOperation(
                id: toastID,
                message: "That playlist was removed",
                detail: "\(entry) was not added anywhere else.",
                kind: .failure
            )
        }
    }

    // MARK: 启动 / 桥接

    /// 启动：先本地（扫描本机曲库，不依赖服务）→ 界面立即可用 → 再连桥接
    /// （可失败、可重试；桥接慢或超时不阻塞本地首页）。
    func bootstrap() async {
        await localLibrary.rescan()
        isReady = true
        // 历史读盘（含按保留策略的过期清理）：启动即生效。
        downloadHistory.load()
        listeningHistory.load()
        pendingDownloads.load()
        recentDownloads.load()
        // 「加入本地歌单」的待办意图（重启后目标仍在）。
        playlistIntents.load()
        // 目录观察不依赖网络 / 登录 / 桥接 —— 纯本地能力，桥接失败也照常工作。
        startLibraryWatcher()
        await connectBridge()
        // 联网时把断网期间攒下的待联网任务推进掉。
        await flushPendingDownloads()
        // 上次会话已完成下载的歌单目标 → 对账入单（文件与落盘状态为准）。
        reconcilePlaylistAdds()
    }

    /// 回前台：按记录时间清理两份历史（各自的保留策略独立生效）。
    func applicationDidBecomeActive() {
        downloadHistory.pruneExpired()
        listeningHistory.pruneExpired()
        recentDownloads.pruneExpired()
        downloadCenter.reloadRecent()
        // 回前台 **必重扫本机曲库**（不依赖网络 / 登录 / 桥接）：观察器在
        // 后台是挂起的，Files 在后台期间对 Downloads 的增删靠这里的一次
        // 全量重扫落地（先恢复观察，再扫，窗口期的新事件也不会漏）。
        libraryWatcher?.resume()
        Task { await rescanLocalLibrary() }
        if isOnline {
            Task { await flushPendingDownloads() }
        }
        // 回前台对账：下载已完成但上次没来得及入单的目标 → 现在写歌单。
        Task { @MainActor [weak self] in
            await self?.rescanLocalLibrary()
            self?.reconcilePlaylistAdds()
        }
    }

    /// 退后台：挂起媒体目录观察（后台不占任何监听资源；错过的变化由
    /// 回前台的全量重扫兜底）。
    func applicationDidEnterBackground() {
        libraryWatcher?.suspend()
    }

    /// 启动媒体目录观察（幂等）：监听 Downloads 树的增删，去抖后重扫。
    private func startLibraryWatcher() {
        guard libraryWatcher == nil else { return }
        let watcher = MediaDirectoryWatcher(
            directory: localLibrary.directory,
            maxDepth: LocalLibraryStore.maxScanDepth
        ) { [weak self] in
            guard let self else { return }
            // 观察器队列 → 主线程：重扫与曲库 / 搜索共用同一 store。
            Task { @MainActor in
                await self.rescanLocalLibrary()
            }
        }
        watcher.start()
        libraryWatcher = watcher
    }

    /// 连接桥接：建客户端 → 写容器路径 → 下载中心 → 会话。
    /// 失败只记 `bridgeIssue`，可重复调用重试；成功路径幂等（不重复建 store）。
    func connectBridge() async {
        guard !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let sessionPath = try ContainerPaths.sessionFile()
            let downloadsDir = try ContainerPaths.downloadsDirectory()
            downloadsDirectory = downloadsDir

            let client = try FFIClient(sessionPath: sessionPath.path)
            let service = BridgeService(client: client)
            self.client = client
            self.service = service
            bridgeIssue = nil

            // 本机文件内嵌封面：AVFoundation 读不到时的兜底（桥接
            // `tags.artwork`）。**纯本地能力**：不依赖网络，文件照常可播。
            ArtworkLoader.shared.setLocalArtworkProvider { [weak service] url in
                guard let service else {
                    throw FFIClientError.bridge(
                        code: "Unavailable",
                        message: "The music service is not connected."
                    )
                }
                return try await service.localArtwork(path: url.path)
            }

            // 下载目录固定为容器目录（文件 App 可见）。
            // **不再强改音质**：用户已保存的音质保持原样（音源解析按
            // `bestAvailable` 取当前可得的最佳音源，见 `resolve`）。
            try? await service.updateSettings(downloadDirectory: downloadsDir.path)

            if downloads == nil {
                let store = DownloadStore(
                    service: service,
                    history: downloadHistory,
                    recent: recentDownloads
                )
                store.startObserving(client: client)
                downloads = store
                // 队列变化 → 统一下载状态（角标 / 入口 / 近期列表同源）。
                store.$tasks
                    .sink { [weak self] tasks in self?.downloadCenter.setActiveTasks(tasks) }
                    .store(in: &cancellables)
                // 下载完成 → 刷新本机曲库（新文件要能立刻看到、能播）+
                // 入单对账（文件验证通过后写歌单）+ 顶部提示。
                store.$lastCompletedTask
                    .compactMap { $0 }
                    .sink { [weak self] task in
                        Task { @MainActor [weak self] in
                            await self?.rescanLocalLibrary()
                            self?.reconcilePlaylistAdds()
                            self?.finishDownloadToast(for: task, kind: .success)
                        }
                    }
                    .store(in: &cancellables)
                // 下载失败 → 如实提示（失败项留在下载中心，可重试）。
                store.$lastFailedTask
                    .compactMap { $0 }
                    .sink { [weak self] task in
                        self?.finishDownloadToast(for: task, kind: .failure)
                    }
                    .store(in: &cancellables)
            }
            await downloads?.refresh()

            // 音源解析注入播放器：点按网络曲目与队列推进都能自动落地。
            //
            // 用 **带排除能力** 的那条：回退重解析时会带上已试过的稳定
            // source id（`excludeSources`），让桥接换一个音源。
            player.remoteSourceResolverWithExclusions = { [weak service] song, excluded in
                guard let service else { throw PlayerController.RemoteSourceError.resolverUnavailable }
                // `bestAvailable`：由桥接挑选当前可得的最佳音源（C 侧契约）。
                let audio = try await service.resolve(
                    song: song,
                    bestAvailable: true,
                    excludeSources: excluded
                )
                guard let url = URL(string: audio.url), !audio.url.isEmpty else {
                    throw PlayerController.RemoteSourceError.invalidAddress
                }
                return PlayerController.ResolvedRemoteSource(
                    url: url,
                    sourceLabel: audio.sourceLabel,
                    source: audio.source,
                    codec: audio.codec,
                    quality: audio.quality,
                    bitrateKbps: audio.bitrateKbps
                )
            }

            await refreshSession()
            // 队列元数据补全本机曲库（歌曲 id / 命名）。
            await localLibrary.rescan(metadata: downloads?.tasks ?? [])
        } catch {
            bridgeIssue = DownloadStore.describe(error)
        }
    }

    // MARK: 会话 / 账号

    /// 刷新会话状态（登录 / 注销后调用）；失败不致命，按未登录处理。
    func refreshSession() async {
        guard let service else { return }
        do {
            let snapshot = try await service.sessionSnapshot()
            session = snapshot
            account = snapshot.account
            sessionIssue = snapshot.loadIssue
        } catch {
            sessionIssue = DownloadStore.describe(error)
        }
    }

    /// 桥接校验并保存 Cookie，随后读取新会话确认登录。
    func completeLogin(cookie: String) async -> Bool {
        guard let service else { return false }
        do {
            try await service.setCookie(cookie)
            let snapshot = try await service.sessionSnapshot()
            session = snapshot
            account = snapshot.account
            return snapshot.loggedIn
        } catch {
            alertMessage = DownloadStore.describe(error)
            return false
        }
    }

    func signOut() async {
        guard let service else { return }
        // 显式丢弃结果（fire-and-forget）：登出请求失败也照常刷新本地会话，
        // 以服务器返回的快照为准。
        _ = try? await service.logout()
        await refreshSession()
    }

    func dismissAlert() {
        alertMessage = nil
    }

    func dismissBridgeIssue() {
        bridgeIssue = nil
    }

    // MARK: 播放

    /// 播放网络曲目：立即入队（迷你条出现），音源由注入的解析器异步落地。
    ///
    /// 顶部提示按 **真实阶段** 走：解析中 → 真正开始播放（`onPlaybackStarted`）
    /// / 取链失败 / AV 失败。
    func play(song: RemoteSong) {
        let toastID = beginOperation("Resolving audio source…", detail: song.name)
        playbackToastIDs[song.id] = toastID
        player.playRemote(song)
    }

    /// 解析阶段提示（同一次播放原地更新；队列自动推进也会走到这里）。
    private func markResolving(_ song: RemoteSong) {
        if let id = playbackToastIDs[song.id] {
            updateOperation(id: id, message: "Resolving audio source…", detail: song.name)
        } else {
            playbackToastIDs[song.id] = beginOperation("Resolving audio source…", detail: song.name)
        }
    }

    /// 播放真正开始（`onPlaybackStarted`）：成功提示 + 音源 / 音质信息。
    private func finishPlaybackToast(for start: PlayerController.PlaybackStart) {
        let id = playbackToastIDs.removeValue(forKey: start.song.id)
        var detail = start.sourceLabel
        if let summary = start.qualitySummary {
            detail = detail.isEmpty ? summary : "\(detail) · \(summary)"
        }
        guard let id else {
            // 没有对应的进行中提示（例如本地文件播放）→ 不打扰界面。
            return
        }
        endOperation(
            id: id,
            message: "Now playing: \(start.song.name)",
            detail: detail.isEmpty ? nil : detail,
            kind: .success
        )
    }

    /// 播放失败（取链 / AV）：如实提示。
    private func finishPlaybackToast(
        with message: String,
        for song: RemoteSong,
        kind: OperationToast.Kind
    ) {
        let id = playbackToastIDs.removeValue(forKey: song.id)
        guard let id else { return }
        endOperation(id: id, message: "Playback failed", detail: message, kind: kind)
    }

    /// 播放本机曲目（不依赖队列 / 网络；已知歌曲 id 时带上以便统计）。
    func play(local track: LocalTrack, in collection: [LocalTrack] = []) {
        guard let index = collection.firstIndex(where: { $0.id == track.id }) else {
            player.play(items: [localQueueItem(track)], startAt: 0)
            return
        }
        player.play(items: collection.map(localQueueItem), startAt: index)
    }

    private func localQueueItem(_ track: LocalTrack) -> PlayerController.QueueItem {
        let song = RemoteSong(
            id: track.songID ?? 0,
            name: track.name,
            artists: track.artist.isEmpty ? [] : [RemoteArtist(id: 0, name: track.artist)],
            album: RemoteAlbum(id: 0, name: track.album, picUrl: ""),
            durationMs: 0
        )
        return .local(song, url: track.url)
    }

    /// 播放下载中心里的已完成任务。
    func playDownload(_ task: DownloadTask) {
        guard let downloads, let url = downloads.localURL(for: task) else { return }
        let song = RemoteSong(
            id: task.id,
            name: task.name,
            artists: [RemoteArtist(id: 0, name: task.artist)],
            album: RemoteAlbum(id: 0, name: "Local Downloads", picUrl: ""),
            durationMs: 0
        )
        player.playLocal(song: song, url: url)
    }

    /// 播放下载历史里已完成的一首（**文件仍在**才播）。
    func playDownloadEntry(_ entry: DownloadHistoryEntry) {
        guard entry.outcome == .succeeded, !entry.path.isEmpty else { return }
        playLocalFile(id: entry.id, name: entry.name, artist: entry.artist, album: entry.album, path: entry.path)
    }

    /// 播放近期列表里已完成的一首（**文件仍在**才播）。
    func playDownloadEntry(_ entry: RecentDownloadEntry) {
        guard entry.outcome == .succeeded, !entry.path.isEmpty else { return }
        playLocalFile(id: entry.id, name: entry.name, artist: entry.artist, album: entry.album, path: entry.path)
    }

    /// 播放本机已落盘的下载文件。
    private func playLocalFile(id: Int64, name: String, artist: String, album: String, path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            alertMessage = "File is no longer on this device: \(name)"
            return
        }
        let song = RemoteSong(
            id: id,
            name: name,
            artists: artist.isEmpty ? [] : [RemoteArtist(id: 0, name: artist)],
            album: RemoteAlbum(id: 0, name: album.isEmpty ? "Local Downloads" : album, picUrl: ""),
            durationMs: 0
        )
        player.playLocal(song: song, url: url)
    }

    /// 重试一个失败的下载（桥接任务 id = 网易云歌曲 id）。
    ///
    /// - 队列里还有这个任务 → 走桥接重试（**沿用同一任务身份**，
    ///   已落盘的文件不重下）；
    /// - 队列里已经没有（记录被清理过）→ 按同一身份 **重新入队**，
    ///   保证失败条目一直可重试，直到用户显式隐藏。
    func retryDownload(id: Int64) async {
        guard let downloads else { return }
        if downloads.tasks.contains(where: { $0.id == id }) {
            await downloads.retry(id: id)
            return
        }
        guard let entry = recentDownloads.entry(id: id) else { return }
        let song = RemoteSong(
            id: entry.id,
            name: entry.name,
            artists: entry.artist.isEmpty ? [] : [RemoteArtist(id: 0, name: entry.artist)],
            album: RemoteAlbum(id: 0, name: entry.album, picUrl: ""),
            durationMs: 0
        )
        await downloads.enqueue(
            song: song,
            directory: downloadsDirectory?.path,
            targets: playlistIntents.playlistIDs(forSongID: id)
        )
    }

    // MARK: 下载 / 本机曲库

    /// 下载一首歌。
    ///
    /// 断网时 **不丢请求**：存成待联网任务（持久、去重、同一身份），
    /// 恢复联网后自动开始；在线时直接入队（尝试与桥接响应的顺序由
    /// `DownloadStore` 统一协调）。
    @discardableResult
    func download(song: RemoteSong) async -> Bool {
        guard let downloads else {
            let toastID = beginOperation("Download failed", detail: song.name)
            endOperation(
                id: toastID,
                message: "Download failed",
                detail: "The music service is not connected.",
                kind: .failure
            )
            return false
        }
        let toastID = beginOperation("Starting download…", detail: song.name)
        downloadToastIDs[song.id] = toastID
        // 文件已经在本机（真实落盘）→ 不重复下载。
        if localTrack(forSongID: song.id) != nil {
            downloadToastIDs.removeValue(forKey: song.id)
            endOperation(
                id: toastID,
                message: "Already on this device",
                detail: song.name,
                kind: .info
            )
            return true
        }
        guard isOnline else {
            pendingDownloads.add(song: song)
            downloadCenter.reloadPending()
            endOperation(
                id: toastID,
                message: "Waiting for network",
                detail: "\(song.name) starts automatically when you are back online.",
                kind: .info
            )
            return true
        }
        // 已在下载同一首 → 不重复下载（只保留目标提示）。
        if downloads.isActive(songID: song.id) {
            updateOperation(id: toastID, message: "Downloading…", detail: song.name)
            return true
        }
        let ok = await downloads.enqueue(
            song: song,
            directory: downloadsDirectory?.path,
            targets: playlistIntents.playlistIDs(forSongID: song.id),
            artwork: ArtworkRequest(song: song)
        )
        if ok {
            updateOperation(id: toastID, message: "Downloading…", detail: song.name)
        } else {
            downloadToastIDs.removeValue(forKey: song.id)
            endOperation(
                id: toastID,
                message: "Download failed",
                detail: downloads.lastError ?? song.name,
                kind: .failure
            )
        }
        return ok
    }

    /// 下载完成 / 失败 → 顶部提示（真实状态；失败项留在下载中心可重试）。
    private func finishDownloadToast(for task: DownloadTask, kind: OperationToast.Kind) {
        guard let id = downloadToastIDs.removeValue(forKey: task.id) else { return }
        switch kind {
        case .success:
            endOperation(
                id: id,
                message: "Downloaded: \(task.name)",
                detail: task.artist.isEmpty ? nil : task.artist,
                kind: .success
            )
        default:
            endOperation(
                id: id,
                message: "Download failed: \(task.name)",
                detail: task.error ?? "Open Downloads to retry.",
                kind: .failure
            )
        }
    }

    /// 推进待联网任务：联网后按 **同一任务身份** 入队，不重复下载。
    ///
    /// **先占位再调桥接**：前台恢复 / 重连 / 手动重试可能同时触发，
    /// 同一 pending id 只有一个能推进（不会出现重复下载）。
    func flushPendingDownloads() async {
        guard isOnline, let downloads else { return }
        for pending in pendingDownloads.items {
            // 已在推进中 → 跳过（另一个触发正在处理同一个任务）。
            guard pendingDownloads.beginAttempt(id: pending.id) else { continue }
            defer { pendingDownloads.endAttempt(id: pending.id) }
            // 已经在队列里的（同一身份）→ 不重复入队，直接销掉待联网记录。
            if downloads.tasks.contains(where: { $0.id == pending.id }) {
                pendingDownloads.remove(id: pending.id)
                continue
            }
            let targets = playlistIntents.playlistIDs(forSongID: pending.id)
            let ok = await downloads.enqueue(
                song: pending.song,
                directory: downloadsDirectory?.path,
                targets: targets,
                // 封面信息随待联网任务一起持久化 → 恢复联网后仍带封面。
                artwork: pending.artworkRequest
            )
            if ok {
                pendingDownloads.remove(id: pending.id)
            } else {
                // 失败保留任务（可重试），记下原因。
                pendingDownloads.markAttempt(id: pending.id, error: downloads.lastError)
            }
        }
        downloadCenter.reloadPending()
    }

    /// 手动重试一条待联网任务（用户点「立即重试」）。
    func retryPending(id: Int64) async {
        guard let pending = pendingDownloads.items.first(where: { $0.id == id }) else { return }
        guard let downloads else { return }
        // 已被别的触发占住 → 不重复推进。
        guard pendingDownloads.beginAttempt(id: id) else { return }
        defer { pendingDownloads.endAttempt(id: id) }
        let targets = playlistIntents.playlistIDs(forSongID: pending.id)
        let ok = await downloads.enqueue(
            song: pending.song,
            directory: downloadsDirectory?.path,
            targets: targets,
            artwork: pending.artworkRequest
        )
        if ok {
            pendingDownloads.remove(id: id)
        } else {
            pendingDownloads.markAttempt(id: id, error: downloads.lastError)
        }
        downloadCenter.reloadPending()
    }

    /// 取消一条待联网任务。
    ///
    /// **真语义**：桥接没有取消命令，所以这里只能取消「还没进队列」的
    /// 待联网记录。若任务正在推进（已交给桥接），按钮不可用 —— 那一首
    /// 会照常下载，避免「界面说取消了、文件却还在下」。
    func cancelPending(id: Int64) {
        guard !pendingDownloads.isBusy(id: id) else { return }
        pendingDownloads.remove(id: id)
        downloadCenter.reloadPending()
    }

    /// 清除下载历史（**持久水位**）：清掉的旧终态不会被桥接重新导入。
    func clearDownloadHistory() {
        let knownTaskIDs = downloads?.tasks.map(\.id) ?? []
        downloadHistory.clearHistory(knownTaskIDs: knownTaskIDs)
    }

    /// 重扫本机曲库（带上队列元数据；媒体库下拉刷新、回前台、目录观察、
    /// 下载完成、导入共用 **同一入口**）；完成后把新增子目录纳入目录观察。
    func rescanLocalLibrary() async {
        await localLibrary.rescan(metadata: downloads?.tasks ?? [])
        libraryWatcher?.resync()
    }
}
