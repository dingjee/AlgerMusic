import Foundation

// MARK: - Spotify 导入库（持久存储）
//
// 落盘位置：`Application Support/AlgerMusic/library/spotify-import.json`
// （与本地歌单同一目录；App 内部数据，不进「文件」App）。
//
// - **幂等导入**：`apply(summary)` 按身份（Spotify URI 优先 / 归一化名兜底）
//   upsert —— 重复导入同一份导出不会产生重复条目；内容有变的歌单只更新
//   自己（`importedAt` 保留，`updatedAt` 刷新）；
// - **重启恢复**：`load()` 读盘即恢复歌单、关注艺人与已确认匹配；
//   文件损坏时备份原文件再从空表继续（与既有存储同一口径）；
// - **导入库可离线查看**：所有数据都在本地，播放 / 下载才需要网络。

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
    /// 媒体根（本机匹配的相对引用基准；`Documents/Downloads/`）。
    public let mediaRoot: URL?
    private let now: () -> Date

    public init(fileURL: URL, mediaRoot: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.fileURL = fileURL
        self.mediaRoot = mediaRoot
        self.now = now
    }

    /// 默认位置：`Application Support/AlgerMusic/library/spotify-import.json`。
    /// 容器取不到时退回临时目录（不影响启动）。
    public static func defaultFileURL() -> URL {
        let base = (try? ContainerPaths.applicationSupport())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("library", isDirectory: true)
            .appendingPathComponent("spotify-import.json")
    }

    /// 默认媒体根（本机匹配的相对引用基准）。
    public static func defaultMediaRoot() -> URL? {
        try? ContainerPaths.downloadsDirectory()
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
                "Failed to read the Spotify import library; the original file was backed up as \($0.lastPathComponent)"
            } ?? "Failed to read the Spotify import library: \(error.localizedDescription)"
        }
    }

    /// 写盘（原子写：临时文件 + 替换）。
    public func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = SpotifyImportFileEnvelope(version: 1, playlists: playlists, artists: artists, matches: matches)
            try AtomicFileWriter.write(try encoder.encode(envelope), to: fileURL)
            saveIssue = nil
        } catch {
            saveIssue = "Failed to save the Spotify import library: \(error.localizedDescription)"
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

    /// 把用户确认的批次写入存储（**幂等**）：
    /// - 新身份 → 新增；
    /// - 已有身份、内容一致 → 不动（计数 unchanged）；
    /// - 已有身份、内容有变 → 替换曲目（`importedAt` 保留，`updatedAt` 刷新）；
    /// - 艺人已有、旧条目只有 URI、新条目带名字 → 补名字（其余不动）。
    @discardableResult
    public func apply(_ summary: SpotifyImportSummary) -> ImportOutcome {
        var outcome = ImportOutcome()
        let stamp = now()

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

        if outcome.totalChanged > 0 { save() }
        return outcome
    }

    /// 删除一个导入歌单（不动已确认匹配：匹配按曲目键全局共享）。
    public func removePlaylist(id: String) {
        guard playlists.contains(where: { $0.id == id }) else { return }
        playlists.removeAll { $0.id == id }
        save()
    }

    /// 删除一个导入艺人。
    public func removeArtist(id: String) {
        guard artists.contains(where: { $0.id == id }) else { return }
        artists.removeAll { $0.id == id }
        save()
    }

    // MARK: - 匹配（确认 / 清除 / 查询）

    /// 确认一条 **网易侧** 匹配（搜索结果或本机曲库里带网易 id 的曲目）。
    public func confirmMatch(key: String, song: RemoteSong) {
        matches[key] = SpotifyConfirmedMatch(
            spotifyKey: key,
            source: SpotifyConfirmedMatch.sourceNetease,
            song: SpotifyStoredSong(song: song),
            localReference: nil,
            confirmedAt: now()
        )
        save()
    }

    /// 确认一条 **本机文件** 匹配（引用按媒体根相对路径持久化）。
    public func confirmMatch(key: String, track: LocalTrack, reference: String?) {
        matches[key] = SpotifyConfirmedMatch(
            spotifyKey: key,
            source: SpotifyConfirmedMatch.sourceLocal,
            song: SpotifyStoredSong(
                id: track.songID ?? 0,
                name: track.name,
                artistText: track.artistText,
                albumName: track.album,
                durationMs: 0
            ),
            localReference: reference,
            confirmedAt: now()
        )
        save()
    }

    /// 清除一条匹配（回到未匹配状态，可重新选）。
    public func clearMatch(key: String) {
        guard matches[key] != nil else { return }
        matches.removeValue(forKey: key)
        save()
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
