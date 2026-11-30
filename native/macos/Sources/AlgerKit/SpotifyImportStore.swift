import Foundation

// MARK: - Spotify 导入库（持久存储）
//
// 落盘位置：`<数据根目录>/library/spotify-import.json`
// （`AppPaths.appSupportDir` —— 与本地索引同级的 **独立文件**；
//  隔离运行时随 `ALGER_APP_DATA_DIR` 一起改道，绝不写用户真实 profile）。
//
// - **幂等导入**：`apply(summary)` 按身份（Spotify URI 优先 / 归一化名兜底）
//   upsert —— 重复导入同一份导出不会产生重复条目；内容有变的歌单只更新
//   自己（`importedAt` 保留，`updatedAt` 刷新）；
// - **重启恢复**：`load()` 读盘即恢复歌单与已确认匹配；
//   文件损坏时备份原文件再从空表继续（与既有存储同一口径）；
// - **导入库可离线查看**：所有数据都在本地，播放 / 下载才需要网络；
// - **原子写**：临时文件 + `rename` 替换（复用 `AtomicFile`）。
// - **事务**：写失败 → **内存回滚**，调用方据此保留草稿（可重试）并且不报成功。

/// 一次落盘的结果（成功 / 失败 + 具体原因）。
public enum SpotifyWriteResult: Equatable {
    case ok
    case failed(String)

    /// 是否真的落盘了。
    public var succeeded: Bool {
        if case .ok = self { return true }
        return false
    }

    /// 失败原因（成功时为 nil）。
    public var message: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// 一次导入的完整结果（计数 + 落盘结果）。
public struct SpotifyApplyResult: Equatable {
    /// 导入计数（新增 / 更新 / 未变）。
    public var counts: SpotifyImportStore.ImportOutcome
    /// 落盘结果。
    public var write: SpotifyWriteResult

    public init(counts: SpotifyImportStore.ImportOutcome, write: SpotifyWriteResult) {
        self.counts = counts
        self.write = write
    }

    /// 是否真的落盘了（false = 已回滚，调用方要保留草稿并报错）。
    public var succeeded: Bool { write.succeeded }
}

@MainActor
public final class SpotifyImportStore: ObservableObject {
    /// 读盘问题（文件损坏等）；与保存问题分开。
    @Published public private(set) var loadIssue: String?
    @Published public private(set) var saveIssue: String?

    /// 导入的歌单（最近更新的在前）。
    @Published public private(set) var playlists: [SpotifyImportedPlaylist] = []
    /// 导入的关注艺人（保持导入顺序）。
    @Published public private(set) var artists: [SpotifyImportedArtist] = []
    /// 已确认匹配（键 = `SpotifyImportedTrack.matchKey`）。
    @Published public private(set) var matches: [String: SpotifyConfirmedMatch] = [:]

    /// 落盘文件。
    public let fileURL: URL
    private let now: () -> Date

    public init(fileURL: URL, now: @escaping () -> Date = Date.init) {
        self.fileURL = fileURL
        self.now = now
    }

    /// 默认位置：`<数据根目录>/library/spotify-import.json`。
    public static func defaultFileURL() -> URL {
        AppPaths.appSupportDir
            .appendingPathComponent("library", isDirectory: true)
            .appendingPathComponent("spotify-import.json", isDirectory: false)
    }

    // MARK: - 读 / 写

    /// 读盘：恢复歌单、艺人与匹配。文件损坏时备份原文件再从空表继续。
    public func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            playlists = []
            artists = []
            matches = [:]
            loadIssue = nil
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(SpotifyImportFileEnvelope.self, from: data)
            playlists = envelope.playlists.sorted { $0.updatedAt > $1.updatedAt }
            artists = envelope.artists
            matches = envelope.matches
            loadIssue = nil
        } catch {
            let backup = backupCorruptedFile()
            playlists = []
            artists = []
            matches = [:]
            loadIssue = backup.map {
                "Spotify 导入库读取失败，原文件已备份为 \($0.lastPathComponent)"
            } ?? "Spotify 导入库读取失败：\(error.localizedDescription)"
        }
    }

    /// 写盘（原子写：临时文件 + 替换）。
    ///
    /// - Returns: 是否真的落盘（失败时 `saveIssue` 有具体原因）。
    @discardableResult
    public func save() -> SpotifyWriteResult {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = SpotifyImportFileEnvelope(
                version: 1,
                playlists: playlists,
                artists: artists,
                matches: matches
            )
            try AtomicFile.writeContents(try encoder.encode(envelope), to: fileURL)
            saveIssue = nil
            return .ok
        } catch {
            let message = "Spotify 导入库保存失败：\(error.localizedDescription)"
            saveIssue = message
            return .failed(message)
        }
    }

    // MARK: - 幂等导入

    /// 一次导入的结果计数（界面汇报用）。
    public struct ImportOutcome: Equatable {
        public var newPlaylists: Int
        public var updatedPlaylists: Int
        public var unchangedPlaylists: Int
        public var newArtists: Int
        public var updatedArtists: Int
        public var unchangedArtists: Int

        public init(
            newPlaylists: Int = 0,
            updatedPlaylists: Int = 0,
            unchangedPlaylists: Int = 0,
            newArtists: Int = 0,
            updatedArtists: Int = 0,
            unchangedArtists: Int = 0
        ) {
            self.newPlaylists = newPlaylists
            self.updatedPlaylists = updatedPlaylists
            self.unchangedPlaylists = unchangedPlaylists
            self.newArtists = newArtists
            self.updatedArtists = updatedArtists
            self.unchangedArtists = unchangedArtists
        }

        public var totalChanged: Int { newPlaylists + updatedPlaylists + newArtists + updatedArtists }
    }

    /// 把用户确认的批次写入存储（**幂等**；**事务**：落盘失败就回滚内存）。
    ///
    /// - 新身份 → 新增；
    /// - 已有身份、内容一致 → 不动（计数 unchanged）；
    /// - 已有身份、内容有变 → 替换曲目（`importedAt` 保留，`updatedAt` 刷新）；
    /// - 艺人已有、旧条目只有 URI、新条目带名字 → 补名字（其余不动）。
    /// - **写失败 → 内存回滚**：不留「内存已改、磁盘没改」的假状态，
    ///   调用方据此保留草稿（可重试）并且 **不报成功**。
    @discardableResult
    public func apply(_ summary: SpotifyImportSummary) -> SpotifyApplyResult {
        var outcome = ImportOutcome()
        let stamp = now()
        // 回滚用的快照（值语义拷贝）。
        let previousPlaylists = playlists
        let previousArtists = artists

        for imported in summary.playlists {
            if let index = playlists.firstIndex(where: { $0.id == imported.id }) {
                let existing = playlists[index]
                let sameContent = existing.tracks == imported.tracks
                    && existing.skippedTrackCount == imported.skippedTrackCount
                if sameContent {
                    outcome.unchangedPlaylists += 1
                    continue
                }
                playlists[index].tracks = imported.tracks
                playlists[index].skippedTrackCount = imported.skippedTrackCount
                playlists[index].sourceFileName = imported.sourceFileName
                playlists[index].updatedAt = stamp
                outcome.updatedPlaylists += 1
            } else {
                var playlist = imported
                playlist.importedAt = stamp
                playlist.updatedAt = stamp
                playlists.insert(playlist, at: 0)
                outcome.newPlaylists += 1
            }
        }

        for imported in summary.artists {
            if let index = artists.firstIndex(where: { $0.id == imported.id }) {
                if artists[index].name.isEmpty, !imported.name.isEmpty {
                    artists[index].name = imported.name
                    outcome.updatedArtists += 1
                } else {
                    outcome.unchangedArtists += 1
                }
            } else {
                var artist = imported
                artist.importedAt = stamp
                artists.append(artist)
                outcome.newArtists += 1
            }
        }

        guard outcome.totalChanged > 0 else {
            // 没有变化 → 不写盘（写盘失败的历史问题仍由 `saveIssue` 如实显示）。
            return SpotifyApplyResult(counts: outcome, write: .ok)
        }
        let write = save()
        if !write.succeeded {
            playlists = previousPlaylists
            artists = previousArtists
        }
        return SpotifyApplyResult(counts: outcome, write: write)
    }

    /// 删除一个导入歌单（不动已确认匹配：匹配按曲目键全局共享）。
    ///
    /// - Returns: 是否真的落盘（失败时内存已回滚，歌单仍在列表里）。
    @discardableResult
    public func removePlaylist(id: String) -> SpotifyWriteResult {
        guard playlists.contains(where: { $0.id == id }) else { return .ok }
        let previous = playlists
        playlists.removeAll { $0.id == id }
        let write = save()
        if !write.succeeded { playlists = previous }
        return write
    }

    /// 删除一个导入艺人。
    @discardableResult
    public func removeArtist(id: String) -> SpotifyWriteResult {
        guard artists.contains(where: { $0.id == id }) else { return .ok }
        let previous = artists
        artists.removeAll { $0.id == id }
        let write = save()
        if !write.succeeded { artists = previous }
        return write
    }

    // MARK: - 匹配（确认 / 清除 / 查询）

    /// 确认一条 **网易侧** 匹配（搜索结果或本机曲库里带网易 id 的曲目）。
    ///
    /// - Returns: 是否真的落盘（失败时匹配已回滚，界面不会显示「已匹配」）。
    @discardableResult
    public func confirmMatch(key: String, song: RemoteSong) -> SpotifyWriteResult {
        let previous = matches
        matches[key] = SpotifyConfirmedMatch(
            spotifyKey: key,
            source: SpotifyConfirmedMatch.sourceNetease,
            song: SpotifyStoredSong(song: song),
            localPath: nil,
            confirmedAt: now()
        )
        let write = save()
        if !write.succeeded { matches = previous }
        return write
    }

    /// 确认一条 **本机文件** 匹配（存绝对路径；文件被删后界面会提示重新匹配）。
    @discardableResult
    public func confirmMatch(key: String, track: TrackRecord) -> SpotifyWriteResult {
        let previous = matches
        matches[key] = SpotifyConfirmedMatch(
            spotifyKey: key,
            source: SpotifyConfirmedMatch.sourceLocal,
            song: SpotifyStoredSong(
                id: track.neteaseId,
                name: track.displayTitle,
                artistText: track.artist,
                albumName: track.album,
                durationMs: Int64(track.durationMs)
            ),
            localPath: track.path,
            confirmedAt: now()
        )
        let write = save()
        if !write.succeeded { matches = previous }
        return write
    }

    /// 清除一条匹配（回到未匹配状态，可重新选）。
    @discardableResult
    public func clearMatch(key: String) -> SpotifyWriteResult {
        guard matches[key] != nil else { return .ok }
        let previous = matches
        matches.removeValue(forKey: key)
        let write = save()
        if !write.succeeded { matches = previous }
        return write
    }

    /// 查一条已确认匹配。
    public func match(for key: String) -> SpotifyConfirmedMatch? {
        matches[key]
    }

    /// 一个歌单里已确认匹配的条目数。
    public func matchedCount(of playlist: SpotifyImportedPlaylist) -> Int {
        playlist.tracks.filter { matches[$0.matchKey] != nil }.count
    }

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

/// 存储文件信封（版本号留给将来迁移）。
private struct SpotifyImportFileEnvelope: Codable {
    var version: Int
    var playlists: [SpotifyImportedPlaylist]
    var artists: [SpotifyImportedArtist]
    var matches: [String: SpotifyConfirmedMatch]
}
