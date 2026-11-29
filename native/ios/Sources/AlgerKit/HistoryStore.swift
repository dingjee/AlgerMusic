import Foundation

/// 历史表（通用核心）：JSON 持久化 + 保留策略 + 过期清理 + 清除水位。
///
/// 落盘位置：`Application Support/AlgerMusic/history/<name>.json`
/// （App 内部数据，不进「文件」App）。
///
/// 清理时机：**读盘（启动）、写入、调整策略** 三处都会按记录时间清理；
/// 回前台由应用层再调一次 `pruneExpired()`。
///
/// 过期边界：`now - recordedAt > 保留间隔` 才算过期 —— 正好第 7 天的记录
/// **仍然保留**。
///
/// 清除语义（两件事，必须分开）：
/// - **清除历史**：条目移除 + 记入 **清除水位**（持久化）→ 桥接再把旧终态
///   报回来时 **不会重新导入**（重启后同样有效）；真正的新尝试解除水位。
/// - **近期（短期）列表**：**独立存储**（见 `RecentDownloadStore`）——
///   完成项 24 小时、失败项到显式隐藏为止；与历史的保留策略互不影响。
@MainActor
public final class HistoryTable<Entry: HistoryRecord>: ObservableObject {
    /// 读盘问题（文件损坏等）；与保存问题分开，便于界面区分。
    @Published public private(set) var loadIssue: String?
    /// 最近一次保存失败原因。
    @Published public private(set) var saveIssue: String?

    /// 条目（新的在前由子类保证）。
    @Published public private(set) var entries: [Entry] = []
    /// 当前保留策略。
    @Published public private(set) var retention: HistoryRetention = .default
    /// 清除水位（随文件落盘）。
    @Published public private(set) var companion = HistoryCompanionState()

    /// 落盘文件。
    public let fileURL: URL
    private let now: () -> Date
    /// 记录键（默认用 `id` 的字符串形式；清除水位按它比对）。
    private let keyOf: (Entry) -> String

    public init(
        fileURL: URL,
        now: @escaping () -> Date = Date.init,
        key: @escaping (Entry) -> String = { String(describing: $0.id) }
    ) {
        self.fileURL = fileURL
        self.now = now
        self.keyOf = key
    }

    // MARK: - 读 / 写

    /// 读盘：恢复条目、策略与清除水位，并按当前策略清理过期记录后回写。
    ///
    /// 文件损坏时 **备份原文件**（不丢数据）并从空表继续，界面能看到原因。
    public func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            entries = []
            retention = .default
            companion = HistoryCompanionState()
            loadIssue = nil
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(HistoryEnvelope<Entry>.self, from: data)
            retention = HistoryRetention.parse(envelope.retention)
            entries = envelope.entries
            companion = envelope.companion
            loadIssue = nil
            pruneExpired()
            save()
        } catch {
            let backup = backupCorruptedFile()
            entries = []
            companion = HistoryCompanionState()
            loadIssue = backup.map {
                "Failed to read history; the original file was backed up as \($0.lastPathComponent)"
            } ?? "Failed to read history: \(error.localizedDescription)"
        }
    }

    /// 写盘（原子写：临时文件 + 替换）。
    public func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = HistoryEnvelope<Entry>(
                version: 1,
                retention: retention.storageValue,
                entries: entries,
                companion: companion
            )
            try AtomicFileWriter.write(try encoder.encode(envelope), to: fileURL)
            saveIssue = nil
        } catch {
            saveIssue = "Failed to save history: \(error.localizedDescription)"
        }
    }

    // MARK: - 策略与清理

    /// 按当前策略清理过期记录（返回被清理的条数）。
    ///
    /// `never` 策略下不清任何记录。
    @discardableResult
    public func pruneExpired() -> Int {
        guard let interval = retention.interval else { return 0 }
        let reference = now()
        let before = entries.count
        entries = entries.filter { reference.timeIntervalSince($0.recordedAt) <= interval }
        let removed = before - entries.count
        if removed > 0 { save() }
        return removed
    }

    /// 调整保留策略（**立即按新策略清理**并落盘）。
    public func setRetention(_ value: HistoryRetention) {
        retention = value
        pruneExpired()
        save()
    }

    /// 清除历史：条目移除 + **记入清除水位**（持久化）。
    ///
    /// 水位里的键：桥接再把这些旧记录报回来时 **不会重新导入**；
    /// `extraKeys` 用来把「桥接里已知、但历史里没有」的任务也纳入水位。
    ///
    /// - Parameter at: 清除时间（默认用注入的时钟）。
    public func clearAll(extraKeys: [String] = [], at date: Date? = nil) {
        let stamp = date ?? now()
        for key in entries.map(keyOf) + extraKeys {
            companion.mark(key, at: stamp)
        }
        entries = []
        save()
    }

    /// 解除某个键的清除水位（真正的新尝试 / 新终态）。
    public func unmark(key: String) {
        guard companion.contains(key) else { return }
        companion.unmark(key)
    }

    /// 覆盖条目（写入时按记录时间清理过期项）。
    public func replace(_ newEntries: [Entry]) {
        entries = newEntries
        pruneExpired()
        save()
    }

    /// 记录键（清除水位用）。
    func key(for entry: Entry) -> String { keyOf(entry) }

    // MARK: - 内部

    /// 损坏文件备份（返回备份路径；失败为 nil）。
    private func backupCorruptedFile() -> URL? {
        let dir = fileURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: now())
            .replacingOccurrences(of: ":", with: "-")
        let backup = dir.appendingPathComponent(
            "\(fileURL.lastPathComponent).corrupt-\(stamp)"
        )
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
            return backup
        } catch {
            return nil
        }
    }
}

// MARK: - 下载历史

/// 下载历史存储：按歌曲 id 去重，记录 **尝试次数** 与 **终态**。
public typealias DownloadHistoryStore = HistoryTable<DownloadHistoryEntry>

extension HistoryTable where Entry == DownloadHistoryEntry {
    /// 记录一次 **明确的下载尝试**（用户点了下载 / 点了重试）。
    ///
    /// - 同一首歌再次尝试 → `attempts` +1，终态回到 `pending`；
    /// - 新尝试会 **解除该歌曲的清除水位**（清除前的旧记录不再挡路）。
    public func noteAttempt(song: RemoteSong, at date: Date? = nil) {
        noteAttempt(
            songID: song.id,
            name: song.name,
            artist: song.artistText,
            album: song.album.name,
            at: date
        )
    }

    /// 记录一次尝试（按歌曲 id；重试路径用）。
    public func noteAttempt(
        songID: Int64,
        name: String,
        artist: String,
        album: String = "",
        at date: Date? = nil
    ) {
        let stamp = date ?? now()
        var list = entries
        let key = Self.key(for: songID)
        // 真正的新尝试 → 解除水位（新终态照常记录）。
        unmark(key: key)
        if let index = list.firstIndex(where: { $0.id == songID }) {
            var entry = list[index]
            entry.attempts += 1
            entry.name = name
            entry.artist = artist
            entry.album = album
            entry.outcome = .pending
            entry.outcomeAt = nil
            entry.error = nil
            entry.lastActivityAt = stamp
            list[index] = entry
        } else {
            list.append(DownloadHistoryEntry(
                id: songID,
                name: name,
                artist: artist,
                album: album,
                outcome: .pending,
                attempts: 1,
                firstAttemptAt: stamp,
                lastActivityAt: stamp
            ))
        }
        replace(sorted(list))
    }

    /// 用桥接任务同步历史（幂等：重复事件不会重复计数，也不会改写终态时间）。
    ///
    /// - 任务活跃 → 记录保持 `pending`；
    /// - 任务完成 → 记 `succeeded`（路径落盘）；
    /// - 任务失败 → 记 `failed`（带原因）；
    /// - **清除水位内**的旧任务不会被重新导入（除非它带着更新的终态时间）。
    public func apply(task: DownloadTask, at date: Date? = nil) {
        replace(sorted(applying(entries, task: task, at: date ?? now())))
    }

    /// 批量同步桥接任务（一次写盘）。
    public func apply(tasks: [DownloadTask], at date: Date? = nil) {
        guard !tasks.isEmpty else { return }
        let stamp = date ?? now()
        var list = entries
        for task in tasks {
            list = applying(list, task: task, at: stamp)
        }
        replace(sorted(list))
    }

    /// 清除下载历史（**持久水位**）：条目移除，被清除的歌曲 id 记入水位，
    /// 桥接再报这些旧终态时 **不会重新导入**（重启后同样有效）。
    ///
    /// - Parameter knownTaskIDs: 桥接里当前已知任务 id（一并纳入水位）。
    public func clearHistory(knownTaskIDs: [Int64] = [], at date: Date? = nil) {
        clearAll(extraKeys: knownTaskIDs.map { Self.key(for: $0) }, at: date)
    }

    /// 最近一次新增的条目（供界面提示）。
    public func entry(id: Int64) -> DownloadHistoryEntry? {
        entries.first { $0.id == id }
    }

    /// 记录键（歌曲 id → 水位键）。
    static func key(for songID: Int64) -> String { String(songID) }

    /// 任务状态 → 终态。
    static func outcome(for task: DownloadTask) -> DownloadHistoryEntry.Outcome {
        switch task.status {
        case "done": return .succeeded
        case "failed": return .failed
        default: return .pending
        }
    }

    /// 把一个桥接任务并入列表（幂等）；返回新列表。
    private func applying(
        _ list: [DownloadHistoryEntry],
        task: DownloadTask,
        at date: Date
    ) -> [DownloadHistoryEntry] {
        var list = list
        let outcome = Self.outcome(for: task)
        if let index = list.firstIndex(where: { $0.id == task.id }) {
            var entry = list[index]
            if entry.outcome != outcome {
                entry.outcome = outcome
                entry.outcomeAt = outcome == .pending
                    ? nil
                    : (task.updatedAt ?? entry.lastActivityAt)
                if outcome == .succeeded { entry.path = task.path }
                if outcome == .failed { entry.error = task.error ?? "Download failed" }
            }
            if let updatedAt = task.updatedAt {
                entry.lastActivityAt = max(entry.lastActivityAt, updatedAt)
                if outcome != .pending, entry.outcomeAt == nil {
                    entry.outcomeAt = updatedAt
                }
            }
            list[index] = entry
            return list
        }

        let key = Self.key(for: task.id)
        if let clearedAt = companion.clearedAt(for: key) {
            guard let updatedAt = task.updatedAt, updatedAt > clearedAt else { return list }
            unmark(key: key)
        }

        let stamp = task.updatedAt ?? date
        list.append(DownloadHistoryEntry(
            id: task.id,
            name: task.name,
            artist: task.artist,
            album: task.album,
            outcome: outcome,
            attempts: 1,
            firstAttemptAt: task.createdAt ?? stamp,
            lastActivityAt: stamp,
            outcomeAt: outcome == .pending ? nil : stamp,
            path: outcome == .succeeded ? task.path : "",
            error: outcome == .failed ? (task.error ?? "Download failed") : nil
        ))
        return list
    }

    private func sorted(_ list: [DownloadHistoryEntry]) -> [DownloadHistoryEntry] {
        list.sorted { ($0.lastActivityAt) > ($1.lastActivityAt) }
    }
}

// MARK: - 收听历史

/// 收听历史存储：一次 **真实有效播放** 一条。
public typealias ListeningHistoryStore = HistoryTable<ListeningHistoryEntry>

extension HistoryTable where Entry == ListeningHistoryEntry {
    /// 记录一次播放开始。
    ///
    /// **每次真实有效开始都记一条**：去重由播放器侧负责（同一
    /// `AVPlayerItem` 只回调一次），这里不再按歌曲 id 做时间窗合并 ——
    /// 两个不同的本机文件常常同为 `id = 0`，按 id 合并会把它们混成一条。
    public func recordPlay(
        song: RemoteSong,
        isLocal: Bool,
        sourceLabel: String,
        at date: Date? = nil
    ) {
        let stamp = date ?? now()
        var list = entries
        list.append(ListeningHistoryEntry(
            songID: song.id,
            name: song.name,
            artist: song.artistText,
            isLocal: isLocal,
            sourceLabel: sourceLabel,
            playedAt: stamp
        ))
        replace(list.sorted { $0.playedAt > $1.playedAt })
    }
}

// MARK: - 原子写

/// 原子写文件（临时文件 + 替换），避免半截文件。
enum AtomicFileWriter {
    static func write(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp")
        try data.write(to: tmp, options: .atomic)
        guard FileManager.default.fileExists(atPath: url.path) else {
            try FileManager.default.moveItem(at: tmp, to: url)
            return
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            // 部分卷不支持 replaceItemAt：退回到「原子写覆盖」。
            try? FileManager.default.removeItem(at: tmp)
            try data.write(to: url, options: .atomic)
        }
    }
}
