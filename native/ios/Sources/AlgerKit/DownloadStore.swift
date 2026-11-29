import Foundation

/// 下载中心：桥接 `dl.*` + `ev:"dl"` 事件。
///
/// - 事件驱动刷新（进度 / 状态变化）；
/// - 任务列表供「下载」页展示；完成后可直接播放本地文件；
/// - 可选注入 **下载历史**（把桥接任务同步成「尝试 + 终态」记录，
///   重复事件幂等，重启后仍可恢复）。
///
/// **尝试与桥接响应的顺序在这里统一协调**（唯一职责点）：
/// 入队 / 重试成功后 **先记一次尝试**，再同步桥接状态 —— 这样即使下载
/// 瞬间完成，随后的同步也只会把状态 **向前推**（pending → done），
/// 不会把刚拿到的终态重写回 pending，也不会重复计数。
@MainActor
public final class DownloadStore: ObservableObject {
    @Published public private(set) var tasks: [DownloadTask] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var lastError: String?
    /// 最近一次 **新完成** 的任务（应用层据此刷新本机曲库）。
    @Published public private(set) var lastCompletedTask: DownloadTask?
    /// 最近一次 **新失败** 的任务（应用层据此提示失败；失败项留在下载中心可重试）。
    @Published public private(set) var lastFailedTask: DownloadTask?
    /// 队列健康状态（载入问题 / 最近落盘错误；来自桥接 `dl.status`）。
    @Published public private(set) var queueIssue: String?

    private let service: DownloadServicing
    private let history: DownloadHistoryStore?
    private let recent: RecentDownloadStore?
    private var observer: ((String, [String: Any]) -> Void)?

    public init(
        service: DownloadServicing,
        history: DownloadHistoryStore? = nil,
        recent: RecentDownloadStore? = nil
    ) {
        self.service = service
        self.history = history
        self.recent = recent
    }

    /// 订阅桥接下载事件（应用启动时调用一次）。
    public func startObserving(client: FFIClient) {
        guard observer == nil else { return }
        let handler: (String, [String: Any]) -> Void = { [weak self] name, _ in
            guard name == "dl" else { return }
            Task { await self?.refresh() }
        }
        observer = handler
        client.onEvent(handler)
    }

    public func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let previous = tasks
            let loaded = try await service.downloadTasks()
            tasks = loaded
            lastError = nil
            // 同步历史（幂等）：重复事件不会重复计数，重启后仍能恢复。
            history?.apply(tasks: loaded)
            // 同步近期列表（短期展示，与历史各自独立）。
            recent?.apply(tasks: loaded)
            // 新完成的任务 → 通知应用层刷新本机曲库。
            if let completed = loaded.first(where: { task in
                task.isDone && !previous.contains(where: { $0.id == task.id && $0.isDone })
            }) {
                lastCompletedTask = completed
            }
            // 新失败的任务 → 通知应用层如实提示（失败项留在下载中心，可重试）。
            if let failed = loaded.first(where: { task in
                task.isFailed && !previous.contains(where: { $0.id == task.id && $0.isFailed })
            }) {
                lastFailedTask = failed
            }
            await refreshQueueIssue()
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// 队列健康状态（载入问题 / 最近落盘错误）。
    private func refreshQueueIssue() async {
        guard let status = try? await service.downloadStatus() else { return }
        queueIssue = status.issue
    }

    /// 入队下载（成功后记一次尝试，再同步状态）。
    ///
    /// 入队被拒（离线 / 同一首正在下载）时 **不计尝试**：那次动作根本没
    /// 产生下载，历史里不该出现一次假失败。
    ///
    /// - `targets`：目标歌单 id 列表（Rust `dl.enqueue` 的 `targets`）。
    /// - `artwork`：**opt-in** 的封面请求（iOS 下载链路用；`nil` = 不嵌封面）。
    @discardableResult
    public func enqueue(
        song: RemoteSong,
        directory: String?,
        targets: [String] = [],
        artwork: ArtworkRequest? = nil
    ) async -> Bool {
        do {
            try await service.enqueueDownload(
                song: song,
                directory: directory,
                targets: targets,
                artwork: artwork
            )
            lastError = nil
        } catch {
            lastError = Self.describe(error)
            return false
        }
        // 桥接已接受 → 记一次尝试（**先于状态同步**）。
        history?.noteAttempt(song: song)
        await refresh()
        return true
    }

    /// 重试失败任务（成功时同样记一次新尝试）。
    public func retry(id: Int64) async {
        let task = tasks.first { $0.id == id }
        do {
            try await service.retryDownload(id: id)
            lastError = nil
        } catch {
            lastError = Self.describe(error)
            await refresh()
            return
        }
        // 重试 = 一次新尝试（**先于状态同步**）。
        if let task {
            history?.noteAttempt(
                songID: task.id,
                name: task.name,
                artist: task.artist,
                album: task.album
            )
        }
        await refresh()
    }

    /// 清空队列中 **已完成** 的任务记录（**不删文件**）。
    public func clearAll() async {
        do {
            try await service.clearDownloads()
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
        await refresh()
    }

    /// 已完成任务的本地文件 URL（存在才返回）。
    public func localURL(for task: DownloadTask) -> URL? {
        guard task.isDone, !task.path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: task.path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 某首歌的 **在途任务**（排队中 / 下载中；nil = 没有在下载）。
    ///
    /// 「加入本地歌单」据此判断：**已经在下载就不重复下载**，只追加目标歌单。
    public func activeTask(forSongID id: Int64) -> DownloadTask? {
        tasks.first { $0.id == id && $0.isActive }
    }

    /// 某首歌是否正在下载。
    public func isActive(songID: Int64) -> Bool {
        activeTask(forSongID: songID) != nil
    }

    /// 错误转可读文案（界面直接显示）。
    public static func describe(_ error: Error) -> String {
        if let e = error as? FFIClientError { return e.errorDescription ?? String(describing: error) }
        return error.localizedDescription
    }
}
