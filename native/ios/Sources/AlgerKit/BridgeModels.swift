import Foundation

// MARK: - JSON 取值助手（与 macOS AlgerKit 同一套语义）

enum JSONValue {
    static func dictionary(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
    static func array(_ value: Any?) -> [Any] { value as? [Any] ?? [] }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        guard let number = int64(value) else { return nil }
        return Int(number)
    }

    static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String { return (text as NSString).boolValue }
        return nil
    }

    static func stringArray(_ value: Any?) -> [String] {
        array(value).compactMap { string($0) }
    }
}

// MARK: - 模型（极简版：只带妈妈版需要的字段）

public struct AccountInfo: Equatable {
    public var userId: Int64
    public var nickname: String
    public var avatarUrl: String

    public static func parse(_ value: Any?) -> AccountInfo? {
        let dict = JSONValue.dictionary(value)
        guard let userId = JSONValue.int64(dict["userId"]) ?? JSONValue.int64(dict["uid"]) else { return nil }
        return AccountInfo(
            userId: userId,
            nickname: JSONValue.string(dict["nickname"]) ?? "NetEase Cloud Music User",
            avatarUrl: JSONValue.string(dict["avatarUrl"]) ?? ""
        )
    }
}

public struct SessionSnapshot: Equatable {
    public var loggedIn: Bool
    public var hasCookie: Bool
    public var account: AccountInfo?
    public var quality: String
    public var downloadDirectory: String
    public var loadIssue: String?

    public static func parse(_ value: Any?) -> SessionSnapshot {
        let dict = JSONValue.dictionary(value)
        return SessionSnapshot(
            loggedIn: JSONValue.bool(dict["loggedIn"]) ?? false,
            hasCookie: JSONValue.bool(dict["hasCookie"]) ?? false,
            account: AccountInfo.parse(dict["account"]),
            quality: JSONValue.string(dict["quality"]) ?? "",
            downloadDirectory: JSONValue.string(dict["downloadDirectory"]) ?? "",
            loadIssue: JSONValue.string(dict["loadIssue"])
        )
    }
}

public struct RemoteArtist: Identifiable, Equatable {
    public var id: Int64
    public var name: String

    public init(id: Int64, name: String) {
        self.id = id
        self.name = name
    }

    public static func parse(_ value: Any?) -> RemoteArtist? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]) else { return nil }
        return RemoteArtist(id: id, name: JSONValue.string(dict["name"]) ?? "Unknown Artist")
    }
}

public struct RemoteAlbum: Equatable {
    public var id: Int64
    public var name: String
    public var picUrl: String

    public init(id: Int64, name: String, picUrl: String) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }

    public static func parse(_ value: Any?) -> RemoteAlbum? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]) else { return nil }
        return RemoteAlbum(
            id: id,
            name: JSONValue.string(dict["name"]) ?? "Unknown Album",
            picUrl: JSONValue.string(dict["picUrl"]) ?? ""
        )
    }
}

public struct RemoteSong: Identifiable, Equatable {
    public var id: Int64
    public var name: String
    public var artists: [RemoteArtist]
    public var album: RemoteAlbum
    public var durationMs: Int64

    public init(
        id: Int64,
        name: String,
        artists: [RemoteArtist],
        album: RemoteAlbum,
        durationMs: Int64
    ) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.durationMs = durationMs
    }

    public var artistText: String { artists.map(\.name).joined(separator: " / ") }
    public var durationSeconds: Double { Double(durationMs) / 1000 }

    public static func parse(_ value: Any?) -> RemoteSong? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]), id > 0 else { return nil }
        let artists = JSONValue.array(dict["artists"]).compactMap { RemoteArtist.parse($0) }
        let album = RemoteAlbum.parse(dict["album"]) ?? RemoteAlbum(id: 0, name: "Unknown Album", picUrl: "")
        return RemoteSong(
            id: id,
            name: JSONValue.string(dict["name"]) ?? "Unknown Song",
            artists: artists,
            album: album,
            durationMs: JSONValue.int64(dict["durationMs"]) ?? 0
        )
    }

    /// 转成桥接 `src.resolve` / `dl.enqueue` 需要的形状。
    public var bridgePayload: [String: Any] {
        [
            "id": id,
            "name": name,
            "artists": artists.map { ["id": $0.id, "name": $0.name] },
            "album": ["id": album.id, "name": album.name, "picUrl": album.picUrl],
            "durationMs": durationMs,
        ]
    }
}

/// 封面嵌入请求（**opt-in**）：下载完成后把封面写进音频文件。
///
/// - `url`：**专辑封面地址**（网易云 `album.picUrl`）；
/// - `albumID`：专辑 id（同一录音发行的封面来源；仅作可追溯），
///   队列层拿不到 id → 图片地址的映射，实际取图一律走 `url`。
///
/// **不传这个参数 = 不嵌封面**（macOS / Tauri 的既有下载行为不变）。
public struct ArtworkRequest: Equatable {
    /// 封面图片地址。
    public var url: URL?
    /// 专辑 id。
    public var albumID: Int64?

    public init(url: URL? = nil, albumID: Int64? = nil) {
        self.url = url
        self.albumID = albumID
    }

    /// 从曲目派生（专辑封面）。
    ///
    /// 没有封面地址也没有专辑 id → `nil`（不值得发起封面请求）。
    public init?(song: RemoteSong) {
        let raw = song.album.picUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = raw.isEmpty ? nil : URL(string: raw)
        let albumID: Int64? = song.album.id > 0 ? song.album.id : nil
        guard url != nil || albumID != nil else { return nil }
        self.url = url
        self.albumID = albumID
    }

    /// 是否值得请求（有图地址或专辑 id）。
    public var isUsable: Bool { url != nil || albumID != nil }

    /// 从「封面地址字符串 + 专辑 id」还原（持久化模型用）。
    public init?(artworkURL: String?, albumID: Int64?) {
        let raw = (artworkURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let url = raw.isEmpty ? nil : URL(string: raw)
        let id: Int64? = (albumID ?? 0) > 0 ? albumID : nil
        guard url != nil || id != nil else { return nil }
        self.url = url
        self.albumID = id
    }
}

/// 解析出的可播放音频。
public struct ResolvedAudio: Equatable {
    public var url: String
    public var source: String
    public var sourceLabel: String
    public var note: String?
    /// 实际编码（桥接给出时才有；如 `flac` / `mp3`）。
    public var codec: String?
    /// 实际音质档位（桥接给出时才有；如 `320k` / `lossless`）。
    public var quality: String?
    /// 实际码率（kbps；桥接给出时才有）。
    public var bitrateKbps: Int?
    /// 实际文件大小（字节；桥接给出时才有）。
    public var sizeBytes: Int64?

    public init(
        url: String,
        source: String,
        sourceLabel: String,
        note: String? = nil,
        codec: String? = nil,
        quality: String? = nil,
        bitrateKbps: Int? = nil,
        sizeBytes: Int64? = nil
    ) {
        self.url = url
        self.source = source
        self.sourceLabel = sourceLabel
        self.note = note
        self.codec = codec
        self.quality = quality
        self.bitrateKbps = bitrateKbps
        self.sizeBytes = sizeBytes
    }

    public static func parse(_ value: Any?) -> ResolvedAudio? {
        let dict = JSONValue.dictionary(value)
        guard let url = JSONValue.string(dict["url"]), !url.isEmpty else { return nil }
        return ResolvedAudio(
            url: url,
            source: JSONValue.string(dict["source"]) ?? "",
            sourceLabel: JSONValue.string(dict["sourceLabel"]) ?? "",
            note: JSONValue.string(dict["note"]),
            codec: JSONValue.string(dict["codec"]),
            quality: JSONValue.string(dict["quality"]),
            bitrateKbps: JSONValue.int(dict["br"]) ?? JSONValue.int(dict["bitrate"]),
            sizeBytes: JSONValue.int64(dict["size"])
        )
    }

    /// 面向用户的音质摘要（`FLAC · 320k` 这样；没有就 nil）。
    public var qualitySummary: String? {
        var parts: [String] = []
        if let codec, !codec.isEmpty { parts.append(codec.uppercased()) }
        if let quality, !quality.isEmpty {
            parts.append(quality)
        } else if let bitrateKbps, bitrateKbps > 0 {
            parts.append("\(bitrateKbps)k")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// 下载任务（字段语义同 macOS；时间戳一律归一化到 Unix 秒）。
public struct DownloadTask: Identifiable, Equatable {
    public var id: Int64
    public var name: String
    public var artist: String
    public var album: String
    public var path: String
    public var percent: Int
    public var status: String
    public var error: String?
    /// 任务创建时间（Rust 侧毫秒；缺失为 nil）。
    public var createdAt: Date?
    /// 任务最近更新时间（Rust 侧毫秒；缺失为 nil）。
    public var updatedAt: Date?
    /// 目标歌单 id 列表（Rust `dl.enqueue` 的 `targets`；跨重启保留）。
    ///
    /// 这是 **Rust 侧**记录的目标；iOS 侧另有一份持久化意图
    /// （`PlaylistAddIntentStore`），两者互补：Rust 侧能跨重启保留，
    /// iOS 侧能在「下载已在进行中」时追加目标而不重复下载。
    public var targets: [String]
    /// 封面图片地址（Rust 侧随任务持久化；opt-in 下载才有）。
    public var artworkURL: String?
    /// 专辑 id（封面来源；仅作可追溯）。
    public var artworkAlbumID: Int64?
    /// 封面嵌入失败的原因（**音频照常交付**，这里只是让失败可见）。
    public var artworkError: String?

    public var isDone: Bool { status == "done" }
    public var isFailed: Bool { status == "failed" }
    public var isActive: Bool { status == "queued" || status == "running" }

    public init(
        id: Int64,
        name: String,
        artist: String,
        album: String = "",
        path: String = "",
        percent: Int = 0,
        status: String = "queued",
        error: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        targets: [String] = [],
        artworkURL: String? = nil,
        artworkAlbumID: Int64? = nil,
        artworkError: String? = nil
    ) {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
        self.path = path
        self.percent = percent
        self.status = status
        self.error = error
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.targets = targets
        self.artworkURL = artworkURL
        self.artworkAlbumID = artworkAlbumID
        self.artworkError = artworkError
    }

    /// Rust 侧createdAt/updatedAt 是毫秒，旧数据可能是秒。
    static func normalizedTimestamp(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return value > 100_000_000_000 ? value / 1000 : value
    }

    /// 时间戳字段 → Date（秒 / 毫秒都认；缺失或非法为 nil）。
    static func date(_ value: Any?) -> Date? {
        guard let number = JSONValue.double(value), number > 0 else { return nil }
        let seconds = normalizedTimestamp(number)
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public static func parse(_ value: Any?) -> DownloadTask? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]) else { return nil }
        return DownloadTask(
            id: id,
            name: JSONValue.string(dict["name"]) ?? "Unknown Track",
            artist: JSONValue.string(dict["artist"]) ?? "",
            album: JSONValue.string(dict["album"]) ?? "",
            path: JSONValue.string(dict["path"]) ?? "",
            percent: JSONValue.int(dict["percent"]) ?? 0,
            status: JSONValue.string(dict["status"]) ?? "queued",
            error: JSONValue.string(dict["error"]),
            createdAt: date(dict["createdAt"]),
            updatedAt: date(dict["updatedAt"]),
            targets: JSONValue.stringArray(dict["targets"]),
            artworkURL: JSONValue.string(dict["artworkUrl"]),
            artworkAlbumID: JSONValue.int64(dict["artworkAlbumId"]),
            artworkError: JSONValue.string(dict["artworkError"])
        )
    }
}
