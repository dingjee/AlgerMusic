import Foundation

/// 历史保留策略：7 / 30 / 90 天，或永不自动清除。
///
/// 下载历史与收听历史 **各自独立** 使用同一套策略类型（各自的取值互不影响）。
public enum HistoryRetention: Equatable, Hashable {
    case days(Int)
    case never

    /// 默认保留天数（下载历史 / 收听历史 **各自** 默认 7 天）。
    public static let defaultDays = 7
    /// 默认策略。
    public static let `default` = HistoryRetention.days(defaultDays)
    /// 设置页可选值（顺序即展示顺序）。
    public static let choices: [HistoryRetention] = [
        .days(7), .days(30), .days(90), .never,
    ]

    /// 保留天数（`never` 为 nil）。
    public var dayCount: Int? {
        if case .days(let days) = self { return days }
        return nil
    }

    /// 展示文案。
    public var displayName: String {
        dayCount.map { "\($0) 天" } ?? "永不自动清除"
    }

    /// 落盘值（`"7d"` / `"never"`）。
    public var storageValue: String {
        dayCount.map { "\($0)d" } ?? "never"
    }

    /// 解析落盘值；非法值一律退回默认（7 天），不让策略「读不出来」。
    public static func parse(_ raw: String?) -> HistoryRetention {
        guard let raw, !raw.isEmpty else { return .default }
        if raw == "never" { return .never }
        if raw.hasSuffix("d"), let days = Int(raw.dropLast()), days > 0 {
            return .days(days)
        }
        return .default
    }

    /// 过期判定间隔（秒）；`never` 为 nil（永不自动清除）。
    public var interval: TimeInterval? {
        dayCount.map { TimeInterval($0) * 86_400 }
    }
}

/// 历史记录：可持久、可比较，带稳定标识与记录时间。
///
/// `recordedAt` 是保留策略的判定基准（过期按记录时间算，不按写入时间算）。
public protocol HistoryRecord: Codable, Identifiable, Equatable {
    var recordedAt: Date { get }
}

/// 清除水位的一条记录（记录键 + 清除时间）。
public struct HistoryClearedKey: Codable, Equatable {
    /// 记录键（`Entry.id` 的字符串形式；跨类型通用）。
    public var key: String
    /// 清除时间。
    public var clearedAt: Date

    public init(key: String, clearedAt: Date) {
        self.key = key
        self.clearedAt = clearedAt
    }
}

/// 历史表的伴随状态（与条目一起落盘）：**清除水位**。
///
/// 清除历史后，被清除的记录键留在水位里 —— 桥接再把这些旧任务报回来时
/// **不会重新导入**（重启后同样有效）；真正的新尝试会解除对应键的水位。
public struct HistoryCompanionState: Codable, Equatable {
    /// 被清除的记录键。
    public var clearedKeys: [HistoryClearedKey] = []
    /// 水位条目上限（超出后丢最旧的，避免文件无限增长）。
    public static let maxClearedKeys = 500

    public init(clearedKeys: [HistoryClearedKey] = []) {
        self.clearedKeys = clearedKeys
    }

    /// 该键是否在水位里。
    public func contains(_ key: String) -> Bool {
        clearedKeys.contains { $0.key == key }
    }

    /// 该键的清除时间。
    public func clearedAt(for key: String) -> Date? {
        clearedKeys.first { $0.key == key }?.clearedAt
    }

    /// 记入水位（已存在则更新时间）。
    public mutating func mark(_ key: String, at date: Date) {
        if let index = clearedKeys.firstIndex(where: { $0.key == key }) {
            clearedKeys[index].clearedAt = date
        } else {
            clearedKeys.append(HistoryClearedKey(key: key, clearedAt: date))
        }
        if clearedKeys.count > Self.maxClearedKeys {
            clearedKeys.sort { $0.clearedAt > $1.clearedAt }
            clearedKeys.removeLast(clearedKeys.count - Self.maxClearedKeys)
        }
    }

    /// 解除水位（真正的新尝试 / 新终态）。
    public mutating func unmark(_ key: String) {
        clearedKeys.removeAll { $0.key == key }
    }
}

/// 下载历史条目：以 **网易云歌曲 id** 为去重键，记录尝试次数与终态。
public struct DownloadHistoryEntry: HistoryRecord, Identifiable, Equatable, Codable {
    /// 下载结果。
    public enum Outcome: String, Codable, Equatable {
        /// 已尝试，结果未知（排队中 / 下载中 / 等待恢复）。
        case pending
        /// 下载完成（文件已落盘）。
        case succeeded
        /// 下载失败（`error` 有原因）。
        case failed
    }

    /// 去重键：网易云歌曲 id（与桥接队列任务 id 同源）。
    public var id: Int64
    public var name: String
    public var artist: String
    public var album: String
    /// 终态。
    public var outcome: Outcome
    /// 尝试次数（**只有明确的下载动作**才 +1；重复事件不重复计数）。
    public var attempts: Int
    /// 首次尝试时间。
    public var firstAttemptAt: Date
    /// 最近活动时间（尝试或 **带时间戳的** 终态更新）。
    public var lastActivityAt: Date
    /// 终态时间（`pending` 时为 nil）。
    public var outcomeAt: Date?
    /// 落盘文件路径（成功后有效）。
    public var path: String
    /// 失败原因。
    public var error: String?

    public var recordedAt: Date { lastActivityAt }

    /// 是否已有终态（完成 / 失败）。
    public var isTerminal: Bool { outcome != .pending }

    public init(
        id: Int64,
        name: String,
        artist: String,
        album: String = "",
        outcome: Outcome = .pending,
        attempts: Int = 1,
        firstAttemptAt: Date = Date(),
        lastActivityAt: Date = Date(),
        outcomeAt: Date? = nil,
        path: String = "",
        error: String? = nil
    ) {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
        self.outcome = outcome
        self.attempts = attempts
        self.firstAttemptAt = firstAttemptAt
        self.lastActivityAt = lastActivityAt
        self.outcomeAt = outcomeAt
        self.path = path
        self.error = error
    }
}

/// 收听历史条目：一次 **真实有效播放** 记一条。
public struct ListeningHistoryEntry: HistoryRecord, Identifiable, Equatable, Codable {
    public var id: UUID
    /// 网易云歌曲 id（未知时为 0）。
    public var songID: Int64
    public var name: String
    public var artist: String
    /// 是否本机文件播放。
    public var isLocal: Bool
    /// 播放来源标注（本地文件 / 音源名）。
    public var sourceLabel: String
    /// 实际开始播放的时间。
    public var playedAt: Date

    public var recordedAt: Date { playedAt }

    public init(
        id: UUID = UUID(),
        songID: Int64,
        name: String,
        artist: String,
        isLocal: Bool,
        sourceLabel: String,
        playedAt: Date = Date()
    ) {
        self.id = id
        self.songID = songID
        self.name = name
        self.artist = artist
        self.isLocal = isLocal
        self.sourceLabel = sourceLabel
        self.playedAt = playedAt
    }
}

/// 历史表落盘信封（版本 + 策略 + 条目 + 清除水位）。
struct HistoryEnvelope<Entry: Codable>: Codable {
    var version: Int = 1
    var retention: String = HistoryRetention.default.storageValue
    var entries: [Entry] = []
    var companion: HistoryCompanionState = HistoryCompanionState()
}
