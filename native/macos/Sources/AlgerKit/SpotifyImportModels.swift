import Foundation

// MARK: - Spotify 账号数据导入（模型）
//
// 数据来源是 **用户主动导出的官方账号数据文件**（Spotify → 账号 → 隐私 →
// 下载你的数据，解压后的 `Playlist*.json` 与 `YourLibrary.json`）。
//
// 边界（铁律）：
// - **无 OAuth、无 Spotify 私有接口**：只有用户手动选择并确认导入的文件；
// - **不导入音频 / 封面**：只导入曲目元数据，供后续匹配；
// - **Spotify ID 与网易数字 ID 互不强转**：匹配结果单独持久化
//   （`SpotifyConfirmedMatch`），网易侧 id 只来自网易目录（搜索 / 本机曲库）。
//
// 与 iOS 同源的移植说明：
// - iOS 的本机曲目类型是 `LocalTrack`（媒体根相对引用），macOS 的本机曲目
//   是 `TrackRecord`（绝对路径），因此 **本机匹配存绝对路径**；
// - 其余规则（身份键、归一化口径、跳过计数、多文件合并）完全一致。

/// 从 Spotify 导出文件解析出的一首曲目（纯元数据快照）。
public struct SpotifyImportedTrack: Codable, Equatable, Hashable, Identifiable {
    /// Spotify 曲目 URI（`spotify:track:…`；旧导出可能缺失 → 空串）。
    public var uri: String
    public var name: String
    /// 艺人名（导出里只有一个主名字串；可能为空 = 不明作者）。
    public var artistName: String
    public var albumName: String
    /// 曲目时长（毫秒；`duration` / `durationMs` 可得时才有，未知 = 0）。
    ///
    /// 注意：导出里另有 `msPlayed`（用户听过的时长），**不是**曲目时长，
    /// 这里刻意不把它当匹配信号。
    public var durationMs: Int64

    /// 稳定 id（= 匹配键；列表标识用途）。
    public var id: String { matchKey }

    public init(
        uri: String,
        name: String,
        artistName: String,
        albumName: String = "",
        durationMs: Int64 = 0
    ) {
        self.uri = uri
        self.name = name
        self.artistName = artistName
        self.albumName = albumName
        self.durationMs = durationMs
    }

    /// 匹配结果的持久化键：优先 Spotify URI；没有 URI 的条目用
    /// 「曲名｜艺人｜专辑」的紧凑归一化键兜底（同一首歌跨歌单共享同一结果）。
    public var matchKey: String {
        uri.isEmpty
            ? "name:" + SpotifyTextKey.normalizedCompact(name)
                + "|" + SpotifyTextKey.normalizedCompact(artistName)
                + "|" + SpotifyTextKey.normalizedCompact(albumName)
            : uri
    }

    /// 展示用艺人名（不明作者如实显示）。
    public var displayArtist: String { artistName.isEmpty ? "未知艺人" : artistName }
}

/// 导入的一首歌单（保持 **原曲序**；按 Spotify 身份幂等合并）。
public struct SpotifyImportedPlaylist: Codable, Equatable, Identifiable {
    /// 稳定身份：歌单 URI（`spotify:playlist:…`）优先，缺省用归一化歌单名。
    public var id: String
    public var name: String
    /// 来源文件名（展示用，标清数据来自哪次导出）。
    public var sourceFileName: String
    /// 曲目（保持 Spotify 导出顺序；**同一首歌重复出现也逐条保留**）。
    public var tracks: [SpotifyImportedTrack]
    /// 因不可播放（播客单集 / 本地文件 / 无音乐数据）被跳过的条目数。
    public var skippedTrackCount: Int
    public var importedAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        name: String,
        sourceFileName: String,
        tracks: [SpotifyImportedTrack],
        skippedTrackCount: Int = 0,
        importedAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.name = name
        self.sourceFileName = sourceFileName
        self.tracks = tracks
        self.skippedTrackCount = skippedTrackCount
        self.importedAt = importedAt
        self.updatedAt = updatedAt
    }
}

/// 导入的一个关注艺人（官方 `YourLibrary.json` 的 artists）。
///
/// 部分导出条目 **只有 URI 没有名字**：照常导入，界面显示「待补搜索词」。
public struct SpotifyImportedArtist: Codable, Equatable, Identifiable {
    /// 稳定身份：艺人 URI 优先，缺省用归一化艺人名。
    public var id: String
    public var uri: String
    /// 艺人名（可能为空 = 只有 URI）。
    public var name: String
    public var importedAt: Date

    public init(id: String, uri: String, name: String, importedAt: Date) {
        self.id = id
        self.uri = uri
        self.name = name
        self.importedAt = importedAt
    }

    /// 只有 URI、没有任何名字（需要用户补搜索词或打开 Spotify）。
    public var isURLOnly: Bool { name.isEmpty }
}

/// 已确认匹配的网易侧歌曲快照（持久化；`RemoteSong` 的 Codable 投影）。
public struct SpotifyStoredSong: Codable, Equatable {
    /// **网易数字 id**（只来自网易目录；绝不是 Spotify ID 转的）。
    public var id: Int64
    public var name: String
    /// 艺人展示串（「 / 」分隔）。
    public var artistText: String
    public var albumName: String
    public var durationMs: Int64

    public init(id: Int64, name: String, artistText: String, albumName: String, durationMs: Int64) {
        self.id = id
        self.name = name
        self.artistText = artistText
        self.albumName = albumName
        self.durationMs = durationMs
    }

    /// 从网易目录条目（搜索结果）生成快照。
    public init(song: RemoteSong) {
        self.init(
            id: song.id,
            name: song.name,
            artistText: song.artistText,
            albumName: song.album.name,
            durationMs: song.durationMs
        )
    }

    /// 还原成 `RemoteSong`（封面 / 艺人 id 不持久化，播放与下载不依赖它们）。
    public var remoteSong: RemoteSong {
        RemoteSong(
            id: id,
            name: name,
            artists: artistText.isEmpty ? [] : [RemoteArtist(id: 0, name: artistText)],
            album: RemoteAlbum(id: 0, name: albumName, picUrl: ""),
            durationMs: durationMs
        )
    }
}

/// 一条已确认的匹配：Spotify 条目 ↔ 网易歌曲（或本机文件）。
///
/// - `source == "netease"`：`song.id` 是网易数字 id，可播 / 可下载 / 可入单；
/// - `source == "local"`：匹配到本机曲库文件，`localPath` 是 **绝对路径**
///   （macOS 的本地索引以绝对路径记录文件）。
public struct SpotifyConfirmedMatch: Codable, Equatable {
    public static let sourceNetease = "netease"
    public static let sourceLocal = "local"

    public var spotifyKey: String
    public var source: String
    public var song: SpotifyStoredSong
    /// 本机匹配时的文件绝对路径（网易匹配为 nil）。
    public var localPath: String?
    public var confirmedAt: Date

    public init(
        spotifyKey: String,
        source: String,
        song: SpotifyStoredSong,
        localPath: String? = nil,
        confirmedAt: Date
    ) {
        self.spotifyKey = spotifyKey
        self.source = source
        self.song = song
        self.localPath = localPath
        self.confirmedAt = confirmedAt
    }

    public var isLocal: Bool { source == Self.sourceLocal }
    public var isNetease: Bool { source == Self.sourceNetease }
}

// MARK: - Spotify URI 工具

/// Spotify URI（`spotify:artist:<base62>`）→ 展示 / 打开用的 Web 链接。
///
/// 只做纯文本换算（公开网页链接，用户手动点开），不访问任何接口。
public enum SpotifyEntityURI {
    /// URI 末段 id（`spotify:artist:4tZ…` → `4tZ…`；非法为 nil）。
    public static func entityID(from uri: String) -> String? {
        let parts = uri.split(separator: ":")
        guard parts.count >= 3, parts[0].lowercased() == "spotify" else { return nil }
        let id = String(parts[2])
        guard !id.isEmpty else { return nil }
        return id
    }

    /// URI 类型段（`artist` / `track` / `playlist`；非法为 nil）。
    public static func entityType(from uri: String) -> String? {
        let parts = uri.split(separator: ":")
        guard parts.count >= 3, parts[0].lowercased() == "spotify" else { return nil }
        return String(parts[1]).lowercased()
    }

    /// 公开网页链接（`https://open.spotify.com/<type>/<id>`）。
    public static func webURL(from uri: String) -> URL? {
        guard let type = entityType(from: uri), let id = entityID(from: uri) else { return nil }
        return URL(string: "https://open.spotify.com/\(type)/\(id)")
    }
}

// MARK: - 文本归一化（匹配与稳定键共用同一条口径）

/// 归一化工具：大小写 / 变音符号 / 空白折叠后比较。
public enum SpotifyTextKey {
    public static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        // 标点整段剔除（不留空位）："Don't" 与 "Dont" 归一，"（Live）" 与 "Live" 归一；
        // 空白折叠成单空格，两端大小写一致。
        let stripped = folded.unicodeScalars.filter { scalar in
            !(CharacterSet.punctuationCharacters.contains(scalar) || CharacterSet.symbols.contains(scalar))
        }
        let text2 = String(String.UnicodeScalarView(stripped))
        return text2
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    public static func normalizedName(_ text: String) -> String { normalized(text) }
    public static func normalizedArtist(_ text: String) -> String { normalized(text) }
    public static func normalizedAlbum(_ text: String) -> String { normalized(text) }

    /// 稳定身份键用的紧凑归一化：标点与空白都不参与（"AC/DC" 与
    /// "AC DC" 同键）。匹配打分仍用 `normalized`（保留词边界）。
    public static func normalizedCompact(_ text: String) -> String {
        normalized(text).replacingOccurrences(of: " ", with: "")
    }

    /// 艺人名拆分（`A / B`、`A, B`、`A & B`、`A feat. B` 都拆成独立部分）。
    public static func artistParts(_ text: String) -> [String] {
        let separators = CharacterSet(charactersIn: "/,&、×;；")
        let base = text.components(separatedBy: separators)
        var parts: [String] = []
        for chunk in base {
            for piece in chunk.components(separatedBy: "feat.") where !piece.isEmpty {
                let normalized = normalized(piece)
                if !normalized.isEmpty { parts.append(normalized) }
            }
        }
        return parts
    }
}
