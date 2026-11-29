import Foundation

/// 近期下载条目（**短期列表**：默认 24 小时，独立于下载历史）。
///
/// 与 `DownloadHistoryEntry` 的分工：
/// - **近期列表**：界面上的「最近下载」—— 完成项 24 小时后自动过期，
///   **失败项保留到被显式隐藏**（可反复重试）；
/// - **下载历史**：长期审计（默认 7 天），策略与清除都各自独立。
public struct RecentDownloadEntry: Codable, Identifiable, Equatable {
    /// 结果。
    public enum Outcome: String, Codable, Equatable {
        /// 已完成（文件已落盘）。
        case succeeded
        /// 失败（可重试；保留到显式隐藏）。
        case failed
    }

    /// 去重键：网易云歌曲 id。
    public var id: Int64
    public var name: String
    public var artist: String
    public var album: String
    public var outcome: Outcome
    /// 终态发生时间（24 小时窗口按它算）。
    public var occurredAt: Date
    /// 落盘文件路径（完成后有效）。
    public var path: String
    /// 失败原因。
    public var error: String?
    /// 已经过的尝试次数。
    public var attempts: Int

    public init(
        id: Int64,
        name: String,
        artist: String,
        album: String = "",
        outcome: Outcome,
        occurredAt: Date = Date(),
        path: String = "",
        error: String? = nil,
        attempts: Int = 1
    ) {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
        self.outcome = outcome
        self.occurredAt = occurredAt
        self.path = path
        self.error = error
        self.attempts = attempts
    }
}

/// 近期下载存储：**独立保留**的短期列表。
///
/// - 落盘位置：`Application Support/AlgerMusic/history/recent-downloads.json`；
/// - **完成项**：默认 24 小时后过期（可调 `completedWindow`）；
/// - **失败项**：**不按时间过期**，一直可重试，直到用户显式清除；
/// - 清除只清这里 —— 下载历史、已下载文件、活跃任务都不受影响。
@MainActor
public final class RecentDownloadStore: ObservableObject {
    /// 完成项的展示窗口（默认 24 小时）。
    ///
    /// `nonisolated`：常量本身可安全跨隔离读取；不加的话，init 的
    /// **默认参数表达式**（非隔离上下文）引用它会报 Swift 6 actor 隔离
    /// 警告（存量 4 处，语言模式升 6 后变错误）。
    nonisolated public static let defaultCompletedWindow: TimeInterval = 24 * 3600

    /// 近期条目（新的在前）。
    @Published public private(set) var items: [RecentDownloadEntry] = []
    /// 最近一次落盘问题。
    @Published public private(set) var lastError: String?

    public let fileURL: URL
    /// 完成项窗口（秒）。
    public var completedWindow: TimeInterval = RecentDownloadStore.defaultCompletedWindow
    private let now: () -> Date

    public init(
        fileURL: URL,
        completedWindow: TimeInterval = RecentDownloadStore.defaultCompletedWindow,
        now: @escaping () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.completedWindow = completedWindow
        self.now = now
    }

    private struct Envelope: Codable {
        var version: Int = 1
        var items: [RecentDownloadEntry] = []
    }

    /// 读盘。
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
            pruneExpired()
        } catch {
            items = []
            lastError = "Failed to read recent downloads: \(error.localizedDescription)"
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
            lastError = "Failed to save recent downloads: \(error.localizedDescription)"
        }
    }

    /// 用桥接任务刷新近期列表（幂等；重复事件不会产生重复条目）。
    public func apply(tasks: [DownloadTask], at date: Date? = nil) {
        let stamp = date ?? now()
        var list = items
        var changed = false
        for task in tasks {
            let outcome: RecentDownloadEntry.Outcome?
            switch task.status {
            case "done": outcome = .succeeded
            case "failed": outcome = .failed
            default: outcome = nil
            }
            guard let outcome else { continue }
            let occurredAt = task.updatedAt ?? stamp
            if let index = list.firstIndex(where: { $0.id == task.id }) {
                var entry = list[index]
                // 终态变了才更新（重复事件不刷新时间）。
                if entry.outcome != outcome {
                    entry.outcome = outcome
                    entry.occurredAt = occurredAt
                    entry.path = outcome == .succeeded ? task.path : entry.path
                    entry.error = outcome == .failed ? (task.error ?? "Download failed") : nil
                    entry.attempts += 1
                    changed = true
                } else if outcome == .succeeded, !task.path.isEmpty, entry.path != task.path {
                    entry.path = task.path
                    changed = true
                }
                list[index] = entry
            } else {
                list.append(RecentDownloadEntry(
                    id: task.id,
                    name: task.name,
                    artist: task.artist,
                    album: task.album,
                    outcome: outcome,
                    occurredAt: occurredAt,
                    path: outcome == .succeeded ? task.path : "",
                    error: outcome == .failed ? (task.error ?? "Download failed") : nil
                ))
                changed = true
            }
        }
        guard changed else { return }
        items = list.sorted { $0.occurredAt > $1.occurredAt }
        save()
    }

    /// 可见条目：**完成项**受 24 小时窗口约束，**失败项一直保留**。
    public func visibleItems(at date: Date? = nil) -> [RecentDownloadEntry] {
        Self.visibleFilter(items, window: completedWindow, at: date ?? now())
    }

    /// 可见性过滤（纯函数，便于测试与界面复用）。
    ///
    /// - 完成项：窗口内可见；
    /// - 失败项：**不按时间过期**（可反复重试，直到显式隐藏）。
    public static func visibleFilter(
        _ entries: [RecentDownloadEntry],
        window: TimeInterval,
        at reference: Date
    ) -> [RecentDownloadEntry] {
        entries.filter { entry in
            switch entry.outcome {
            case .succeeded:
                return reference.timeIntervalSince(entry.occurredAt) <= window
            case .failed:
                return true
            }
        }
        .sorted { $0.occurredAt > $1.occurredAt }
    }

    /// 清掉过期的完成项（失败项不动）。
    @discardableResult
    public func pruneExpired(at date: Date? = nil) -> Int {
        let reference = date ?? now()
        let before = items.count
        items = items.filter { entry in
            switch entry.outcome {
            case .succeeded:
                return reference.timeIntervalSince(entry.occurredAt) <= completedWindow
            case .failed:
                return true
            }
        }
        let removed = before - items.count
        if removed > 0 { save() }
        return removed
    }

    /// 清除近期列表（**只清展示记录**：历史、文件、活跃任务都不动）。
    public func clear() {
        items = []
        save()
    }

    /// 某首歌的近期条目。
    public func entry(id: Int64) -> RecentDownloadEntry? {
        items.first { $0.id == id }
    }
}
