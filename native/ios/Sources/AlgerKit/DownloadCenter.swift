import Combine
import Foundation

/// 待联网下载任务：**断网时保存，联网后按同一身份恢复**。
///
/// 身份就是网易云歌曲 id —— 与桥接队列的任务 id 同源，恢复时不会产生
/// 重复下载、不会产生副本文件。
public struct PendingDownload: Identifiable, Equatable, Codable {
    /// 去重键 / 任务身份：网易云歌曲 id。
    public var id: Int64
    public var name: String
    public var artists: [String]
    public var album: String
    public var durationMs: Int64
    /// 首次加入时间。
    public var createdAt: Date
    /// 尝试次数（每次真正入队 +1）。
    public var attempts: Int
    /// 最近一次失败原因。
    public var lastError: String?
    /// 最近一次尝试时间。
    public var lastAttemptAt: Date?
    /// 封面图片地址（专辑封面）。
    ///
    /// 断网期间 **也要留住**：否则恢复联网后下载的音频没有封面。
    /// 旧 JSON 没有这个字段 → `nil`（**旧数据能读**）。
    public var artworkURL: String?
    /// 专辑 id（封面来源；仅作可追溯）。
    public var albumID: Int64?

    public init(
        id: Int64,
        name: String,
        artists: [String],
        album: String,
        durationMs: Int64,
        createdAt: Date = Date(),
        attempts: Int = 0,
        lastError: String? = nil,
        lastAttemptAt: Date? = nil,
        artworkURL: String? = nil,
        albumID: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.durationMs = durationMs
        self.createdAt = createdAt
        self.attempts = attempts
        self.lastError = lastError
        self.lastAttemptAt = lastAttemptAt
        self.artworkURL = artworkURL
        self.albumID = albumID
    }

    /// 还原成桥接需要的曲目形状（**带上封面信息**）。
    public var song: RemoteSong {
        RemoteSong(
            id: id,
            name: name,
            artists: artists.map { RemoteArtist(id: 0, name: $0) },
            album: RemoteAlbum(id: albumID ?? 0, name: album, picUrl: artworkURL ?? ""),
            durationMs: durationMs
        )
    }

    /// 封面请求（**opt-in**；没有封面信息时为 nil）。
    public var artworkRequest: ArtworkRequest? {
        ArtworkRequest(artworkURL: artworkURL, albumID: albumID)
    }
}

/// 待联网任务存储：**持久化 + 去重**（同一首歌只留一条）。
///
/// 落盘位置：`Application Support/AlgerMusic/history/pending-downloads.json`。
@MainActor
public final class PendingDownloadStore: ObservableObject {
    /// 待联网任务（按加入时间排序）。
    @Published public private(set) var items: [PendingDownload] = []
    /// 最近一次落盘问题。
    @Published public private(set) var lastError: String?

    public let fileURL: URL
    private let now: () -> Date

    public init(fileURL: URL, now: @escaping () -> Date = Date.init) {
        self.fileURL = fileURL
        self.now = now
    }

    private struct Envelope: Codable {
        var version: Int = 1
        var items: [PendingDownload] = []
    }

    /// 读盘（重启后待联网任务仍在）。
    public func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            items = []
            lastError = nil
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            items = try decoder.decode(Envelope.self, from: data).items
            lastError = nil
        } catch {
            items = []
            lastError = "Failed to read pending downloads: \(error.localizedDescription)"
        }
    }

    /// 写盘（原子写）。
    public func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try AtomicFileWriter.write(try encoder.encode(Envelope(items: items)), to: fileURL)
            lastError = nil
        } catch {
            lastError = "Failed to save pending downloads: \(error.localizedDescription)"
        }
    }

    /// 加入待联网任务（**同 id 去重**：已存在则只更新元数据）。
    public func add(song: RemoteSong, at date: Date? = nil) {
        let stamp = date ?? now()
        var list = items
        if let index = list.firstIndex(where: { $0.id == song.id }) {
            list[index].name = song.name
            list[index].artists = song.artists.map(\.name)
            list[index].album = song.album.name
            list[index].durationMs = song.durationMs
            // 封面信息一并留住（恢复联网后下载的音频要有封面）。
            if !song.album.picUrl.isEmpty { list[index].artworkURL = song.album.picUrl }
            if song.album.id > 0 { list[index].albumID = song.album.id }
        } else {
            list.append(PendingDownload(
                id: song.id,
                name: song.name,
                artists: song.artists.map(\.name),
                album: song.album.name,
                durationMs: song.durationMs,
                createdAt: stamp,
                artworkURL: song.album.picUrl.isEmpty ? nil : song.album.picUrl,
                albumID: song.album.id > 0 ? song.album.id : nil
            ))
        }
        items = list.sorted { $0.createdAt < $1.createdAt }
        save()
    }

    /// 移除一条（已经真正入队 / 用户取消）。
    public func remove(id: Int64) {
        let before = items.count
        items = items.filter { $0.id != id }
        if items.count != before { save() }
    }

    /// 记录一次尝试结果（失败原因留在界面上）。
    public func markAttempt(id: Int64, error: String?, at date: Date? = nil) {
        let stamp = date ?? now()
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].attempts += 1
        items[index].lastAttemptAt = stamp
        items[index].lastError = error
        save()
    }

    /// 是否已有这首歌的待联网任务。
    public func contains(id: Int64) -> Bool {
        items.contains { $0.id == id }
    }

    // MARK: - 并发占用（同一任务只推进一次）

    /// 正在推进的任务 id。
    ///
    /// 前台恢复、重连、手动重试可能同时触发 —— 先占位再调桥接，
    /// 保证 **同一个 pending id 不会被重复推进**（不会重复下载）。
    @Published public private(set) var busyIDs: Set<Int64> = []

    /// 占用一个任务（已被占用返回 false）。
    public func beginAttempt(id: Int64) -> Bool {
        guard !busyIDs.contains(id) else { return false }
        busyIDs.insert(id)
        return true
    }

    /// 释放占用（失败时保留任务，成功时任务已被移除）。
    public func endAttempt(id: Int64) {
        busyIDs.remove(id)
    }

    /// 该任务是否正在推进中（界面据此禁用取消：桥接没有取消命令）。
    public func isBusy(id: Int64) -> Bool {
        busyIDs.contains(id)
    }
}

/// 下载中心：**统一**的近期下载状态（活跃 + 待联网 + 近期终态）。
///
/// 界面只从这里取状态：角标、入口显隐、近期列表都出自同一份数据，
/// 不会出现「角标有数字但列表空」这类不一致。
///
/// **近期列表与下载历史相互独立**：近期列表只管展示（完成项 24 小时、
/// 失败项到显式隐藏为止），下载历史按自己的策略保留；两者各自清除，
/// 互不牵连（文件与活跃任务始终保留）。
@MainActor
public final class DownloadCenter: ObservableObject {
    /// 近期列表窗口（默认 24 小时；只作用于完成项）。
    public static let recentWindow: TimeInterval = 24 * 3600

    /// 桥接队列里的活跃任务（排队中 / 下载中）。
    @Published public private(set) var activeTasks: [DownloadTask] = []
    /// 近期完成 / 失败（短期列表，独立保留）。
    @Published public private(set) var recentItems: [RecentDownloadEntry] = []
    /// 等待联网的任务。
    @Published public private(set) var pendingItems: [PendingDownload] = []

    private let recent: RecentDownloadStore
    private let pending: PendingDownloadStore
    private let now: () -> Date
    private var cancellables: Set<AnyCancellable> = []

    public init(
        recent: RecentDownloadStore,
        pending: PendingDownloadStore,
        now: @escaping () -> Date = Date.init
    ) {
        self.recent = recent
        self.pending = pending
        self.now = now
        // 近期列表 / 待联网任务变化 → 重新计算界面状态。
        recent.$items
            .sink { [weak self] items in self?.reloadRecent(from: items) }
            .store(in: &cancellables)
        pending.$items
            .sink { [weak self] items in self?.pendingItems = items }
            .store(in: &cancellables)
        reloadRecent()
        reloadPending()
    }

    /// 角标数：**进行中 + 待联网**的任务数。
    public var badgeCount: Int {
        activeTasks.count + pendingItems.count
    }

    /// 入口是否显示：有活动任务、失败项或近期条目才显示。
    public var showsEntry: Bool {
        badgeCount > 0 || !recentItems.isEmpty
    }

    /// 有失败项（界面提示用）。
    public var hasFailures: Bool {
        recentItems.contains { $0.outcome == .failed }
    }

    /// 媒体库页签图标名：有任务 / 近期项 → **真实下载箭头**；否则普通图标。
    ///
    /// 只有媒体库页签用这个图标；其他页签不做任何标记。
    public var tabIconName: String {
        showsEntry ? "arrow.down.circle" : "square.grid.2x2"
    }

    /// 设置桥接队列的活跃任务（排队中 / 下载中）。
    public func setActiveTasks(_ tasks: [DownloadTask]) {
        activeTasks = tasks.filter { $0.isActive }
    }

    /// 清除近期展示（**只切展示**：文件、历史、活跃任务都不动）。
    public func clearRecent() {
        recent.clear()
    }

    /// 重新计算近期列表。
    public func reloadRecent(from items: [RecentDownloadEntry]? = nil) {
        if let items {
            recentItems = RecentDownloadStore.visibleFilter(
                items,
                window: Self.recentWindow,
                at: now()
            )
        } else {
            recentItems = recent.visibleItems(at: now())
        }
    }

    /// 重新计算待联网列表。
    public func reloadPending() {
        pendingItems = pending.items
    }
}
