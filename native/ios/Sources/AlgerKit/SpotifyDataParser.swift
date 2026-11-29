import Foundation

// MARK: - Spotify 账号数据解析（纯函数，容错、不抛出）
//
// 支持 **两种官方导出文件**（用户在 Spotify 账号隐私页申请、解压得到）：
// - `Playlist*.json`：`playlists[].items[].track.{trackName, artistName,
//   albumName, trackUri}`；较新版本字段在 `track.trackMetadata` 下；
// - `YourLibrary.json`：`artists[]`（`artistName` / `artistUri`，**可能
//   只有 URI**）；部分导出还带 `playlists[]`（只有歌单元数据、无曲目，
//   这里跳过并计数）。
//
// 原则：
// - **坏条目跳过、坏文件报错**，绝不因单个条目 / 单个文件中断整批导入；
// - 播客单集（episode/show）、`spotify:local:`、无音乐数据的条目 **跳过并计数**；
// - 曲目顺序 **原样保留**；时长只在 `duration` / `durationMs` 可得时记录
//   （`msPlayed` 是试听时长，不是曲目时长，不当作匹配信号）。

public struct SpotifyParseResult: Equatable {
    public var fileName: String
    public var playlists: [SpotifyImportedPlaylist]
    public var artists: [SpotifyImportedArtist]
    /// 无法解析 / 非导出文件等原因（面向用户展示）。
    public var issues: [String]
    public var skippedTrackCount: Int
    public var skippedPlaylistCount: Int
    public var skippedShowCount: Int

    public static let empty = SpotifyParseResult(
        fileName: "", playlists: [], artists: [], issues: [],
        skippedTrackCount: 0, skippedPlaylistCount: 0, skippedShowCount: 0
    )

    public var isEmpty: Bool {
        playlists.isEmpty && artists.isEmpty && issues.isEmpty
            && skippedTrackCount == 0 && skippedPlaylistCount == 0 && skippedShowCount == 0
    }
}

/// 多文件解析后的 **批次草稿**（用户确认后才写入持久存储）。
public struct SpotifyImportSummary: Equatable {
    public var playlists: [SpotifyImportedPlaylist]
    public var artists: [SpotifyImportedArtist]
    public var issues: [String]
    public var skippedTrackCount: Int
    public var skippedPlaylistCount: Int
    public var skippedShowCount: Int
    /// 实际读取并尝试解析的文件数。
    public var fileCount: Int

    public init(
        playlists: [SpotifyImportedPlaylist] = [],
        artists: [SpotifyImportedArtist] = [],
        issues: [String] = [],
        skippedTrackCount: Int = 0,
        skippedPlaylistCount: Int = 0,
        skippedShowCount: Int = 0,
        fileCount: Int = 0
    ) {
        self.playlists = playlists
        self.artists = artists
        self.issues = issues
        self.skippedTrackCount = skippedTrackCount
        self.skippedPlaylistCount = skippedPlaylistCount
        self.skippedShowCount = skippedShowCount
        self.fileCount = fileCount
    }

    /// 批次里有没有任何可导入内容。
    public var hasContent: Bool { !playlists.isEmpty || !artists.isEmpty }
}

public enum SpotifyDataParser {
    /// 单文件解析（Data → 结果；**不抛错**，问题进 `issues`）。
    public static func parse(data: Data, fileName: String) -> SpotifyParseResult {
        var result = SpotifyParseResult.empty
        result.fileName = fileName
        guard !data.isEmpty else {
            result.issues.append("\(fileName) is empty.")
            return result
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            result.issues.append("\(fileName) is not valid JSON.")
            return result
        }
        guard let root = object as? [String: Any] else {
            result.issues.append("\(fileName) is not a Spotify account data file.")
            return result
        }

        let playlists = JSONValue.array(root["playlists"])
        let artists = JSONValue.array(root["artists"])
        guard !playlists.isEmpty || !artists.isEmpty else {
            result.issues.append("\(fileName) contains no Spotify playlists or artists.")
            return result
        }

        // 播客节目（YourLibrary 的 shows）与收藏专辑不在本次导入范围：
        // 如实计数说明，不静默丢弃。
        let shows = JSONValue.array(root["shows"])
        result.skippedShowCount = shows.count
        let albums = JSONValue.array(root["albums"])
        if shows.count > 0, albums.count > 0 {
            result.issues.append(
                "Skipped \(shows.count) podcast shows and \(albums.count) saved albums (not music track data)."
            )
        } else if shows.count > 0 {
            result.issues.append("Skipped \(shows.count) podcast shows (not music track data).")
        } else if albums.count > 0 {
            result.issues.append("Skipped \(albums.count) saved albums (not music track data).")
        }

        for entry in playlists {
            if let playlist = parsePlaylistEntry(entry, fileName: fileName, result: &result) {
                result.playlists.append(playlist)
            }
        }
        for entry in artists {
            if let artist = parseArtistEntry(entry) {
                result.artists.append(artist)
            }
        }
        return result
    }

    /// 多文件解析并 **按身份合并**（同身份的歌单 / 艺人取后出现的版本，
    /// 与存储层的幂等 upsert 口径一致）。
    public static func aggregate(_ files: [(name: String, data: Data)]) -> SpotifyImportSummary {
        var summary = SpotifyImportSummary(fileCount: files.count)
        var playlistByID: [String: SpotifyImportedPlaylist] = [:]
        var playlistOrder: [String] = []
        var artistByID: [String: SpotifyImportedArtist] = [:]
        var artistOrder: [String] = []

        for file in files {
            let result = parse(data: file.data, fileName: file.name)
            summary.issues.append(contentsOf: result.issues)
            summary.skippedTrackCount += result.skippedTrackCount
            summary.skippedPlaylistCount += result.skippedPlaylistCount
            summary.skippedShowCount += result.skippedShowCount
            for playlist in result.playlists {
                if playlistByID[playlist.id] == nil { playlistOrder.append(playlist.id) }
                playlistByID[playlist.id] = playlist
            }
            for artist in result.artists {
                if var existing = artistByID[artist.id] {
                    // 名字升级：只有 URI 的旧条目，遇到带名字的条目补上名字。
                    if existing.name.isEmpty, !artist.name.isEmpty {
                        existing.name = artist.name
                        artistByID[artist.id] = existing
                    }
                } else {
                    artistByID[artist.id] = artist
                    artistOrder.append(artist.id)
                }
            }
        }
        summary.playlists = playlistOrder.compactMap { playlistByID[$0] }
        summary.artists = artistOrder.compactMap { artistByID[$0] }
        return summary
    }

    // MARK: - 内部：歌单条目

    /// 解析 `playlists[]` 里的一项；没有曲目列表（YourLibrary 形态）→ 计数跳过。
    private static func parsePlaylistEntry(
        _ entry: Any?,
        fileName: String,
        result: inout SpotifyParseResult
    ) -> SpotifyImportedPlaylist? {
        let dict = JSONValue.dictionary(entry)
        let name = JSONValue.string(dict["name"]) ?? "Untitled Playlist"
        let uri = JSONValue.string(dict["uri"]) ?? ""
        let items = JSONValue.array(dict["items"])

        guard !items.isEmpty else {
            // YourLibrary.json 里的歌单只有概要没有曲目：跳过并如实计数。
            result.skippedPlaylistCount += 1
            return nil
        }

        var tracks: [SpotifyImportedTrack] = []
        var skipped = 0
        for item in items {
            if let track = parsePlaylistItem(item) {
                tracks.append(track)
            } else {
                skipped += 1
            }
        }
        guard !tracks.isEmpty else {
            // 整个歌单都是不可播放内容（纯播客等）：跳过整个歌单。
            result.skippedPlaylistCount += 1
            result.issues.append("Skipped playlist “\(name)” from \(fileName): no playable music tracks.")
            return nil
        }
        result.skippedTrackCount += skipped
        return SpotifyImportedPlaylist(
            id: playlistIdentity(uri: uri, name: name),
            name: name,
            sourceFileName: fileName,
            tracks: tracks,
            skippedTrackCount: skipped,
            importedAt: Date(),
            updatedAt: Date()
        )
    }

    /// 解析一个 `items[]` 条目；播客 / 本地文件 / 无音乐数据 → nil（跳过）。
    private static func parsePlaylistItem(_ item: Any?) -> SpotifyImportedTrack? {
        let dict = JSONValue.dictionary(item)
        var track = JSONValue.dictionary(dict["track"])
        if track.isEmpty { track = dict }
        // trackMetadata（较新导出格式）：字段都挪到它下面。
        let metadata = JSONValue.dictionary(track["trackMetadata"])
        if !metadata.isEmpty {
            for (key, value) in metadata where track[key] == nil { track[key] = value }
        }

        // 播客单集：episode/show 字段或 episode URI。
        let hasEpisodeFields = track["episodeName"] != nil || track["showName"] != nil
            || track["episodeUri"] != nil || track["showUri"] != nil
            || metadata["episodeName"] != nil || metadata["showName"] != nil
        let uri = JSONValue.string(track["trackUri"]) ?? JSONValue.string(track["uri"]) ?? ""
        let type = SpotifyEntityURI.entityType(from: uri)
        if hasEpisodeFields || type == "episode" || type == "show" {
            return nil
        }
        // Spotify 本地文件（不在 Spotify 服务器上，无法匹配）。
        if type == "local" { return nil }

        let name = JSONValue.string(track["trackName"]) ?? JSONValue.string(track["name"]) ?? ""
        guard !name.isEmpty else { return nil }

        return SpotifyImportedTrack(
            uri: uri,
            name: name,
            artistName: JSONValue.string(track["artistName"]) ?? "",
            albumName: JSONValue.string(track["albumName"]) ?? "",
            durationMs: JSONValue.int64(track["duration"])
                ?? JSONValue.int64(track["durationMs"])
                ?? JSONValue.int64(track["duration_ms"])
                ?? 0
        )
    }

    // MARK: - 内部：艺人条目

    /// 解析 `artists[]` 里的一项（名字可能只有 URI；两者都缺 → 跳过）。
    private static func parseArtistEntry(_ entry: Any?) -> SpotifyImportedArtist? {
        let dict = JSONValue.dictionary(entry)
        let uri = JSONValue.string(dict["artistUri"]) ?? JSONValue.string(dict["uri"]) ?? ""
        let name = JSONValue.string(dict["artistName"]) ?? JSONValue.string(dict["name"]) ?? ""
        guard !uri.isEmpty || !name.isEmpty else { return nil }
        return SpotifyImportedArtist(
            id: artistIdentity(uri: uri, name: name),
            uri: uri,
            name: name,
            importedAt: Date()
        )
    }

    // MARK: - 内部：稳定身份

    static func playlistIdentity(uri: String, name: String) -> String {
        if let id = SpotifyEntityURI.entityID(from: uri), SpotifyEntityURI.entityType(from: uri) == "playlist" {
            return "spotify:playlist:\(id)"
        }
        return "name:" + SpotifyTextKey.normalizedCompact(name)
    }

    static func artistIdentity(uri: String, name: String) -> String {
        if let id = SpotifyEntityURI.entityID(from: uri), SpotifyEntityURI.entityType(from: uri) == "artist" {
            return "spotify:artist:\(id)"
        }
        return "artist-name:" + SpotifyTextKey.normalizedCompact(name)
    }
}
