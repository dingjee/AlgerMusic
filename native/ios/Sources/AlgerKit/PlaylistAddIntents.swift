import Foundation

/// 「加入本地歌单」的待办意图：**远端曲目 → 本地歌单**（文件可能还没下载好）。
///
/// 存在的理由：远端曲目的本地文件 **可能不存在**（没下载过 / 还在下载 /
/// 断网）。这时不能直接写歌单 —— 歌单条目必须指向一个 **真实存在的文件**
/// （媒体根相对引用）。所以先把「要加到哪个歌单 + 哪首歌」**持久化**，
/// 等下载完成且文件验证通过后再写歌单。
///
/// - **去重键**：`歌曲 id + 歌单 id`（同一首歌加进同一个歌单只留一条）；
/// - **重启不丢**：落盘在 `Application Support/AlgerMusic/library/`
///   下的独立 JSON（与 `playlists.json` 分开，互不牵连）；
/// - **歌单被删**：意图作废（**绝不重建已删除的歌单**）。
public struct PlaylistAddIntent: Identifiable, Codable, Equatable {
    /// 意图 id（UUID）。
    public var id: UUID
    /// 网易云歌曲 id（去重键之一）。
    public var songID: Int64
    /// 歌名（下载完成前的展示名）。
    public var songName: String
    /// 艺人名。
    public var artists: [String] = []
    /// 专辑名。
    public var album: String = ""
    /// 时长（毫秒）。
    public var durationMs: Int64 = 0
    /// 目标歌单 id（本地歌单的稳定 id）。
    public var playlistID: UUID
    /// 首次加入时间。
    public var createdAt: Date
    /// 最近一次失败原因（可重试；失败项保留）。
    public var lastError: String?
    /// 封面图片地址（专辑封面）。
    ///
    /// 入单意图要能触发 **带封面的下载**（封面嵌进音频文件）。
    /// 旧 JSON 没有这个字段 → `nil`（**旧数据能读**）。
    public var artworkURL: String?
    /// 专辑 id（封面来源；仅作可追溯）。
    public var albumID: Int64?

    public init(
        id: UUID = UUID(),
        songID: Int64,
        songName: String,
        artists: [String] = [],
        album: String = "",
        durationMs: Int64 = 0,
        playlistID: UUID,
        createdAt: Date = Date(),
        lastError: String? = nil,
        artworkURL: String? = nil,
        albumID: Int64? = nil
    ) {
        self.id = id
        self.songID = songID
        self.songName = songName
        self.artists = artists
        self.album = album
        self.durationMs = durationMs
        self.playlistID = playlistID
        self.createdAt = createdAt
        self.lastError = lastError
        self.artworkURL = artworkURL
        self.albumID = albumID
    }

    /// 还原成桥接需要的曲目形状（下载用；**带上封面信息**）。
    public var song: RemoteSong {
        RemoteSong(
            id: songID,
            name: songName,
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

/// 待办意图存储：**持久化 + 去重**（同一首歌 + 同一歌单只留一条）。
///
/// 落盘位置：`Application Support/AlgerMusic/library/playlist-add-intents.json`。
/// 与 `playlists.json` **分开存放**：歌单数据与「待办」互不覆盖，
/// 旧版本的歌单 JSON 格式不受影响。
@MainActor
public final class PlaylistAddIntentStore: ObservableObject {
    /// 待办意图（按加入时间排序）。
    @Published public private(set) var items: [PlaylistAddIntent] = []
    /// 最近一次读 / 写盘问题。
    @Published public private(set) var lastError: String?

    /// 落盘文件。
    public let fileURL: URL
    private let now: () -> Date

    public init(fileURL: URL, now: @escaping () -> Date = Date.init) {
        self.fileURL = fileURL
        self.now = now
    }

    /// 默认位置：`Application Support/AlgerMusic/library/playlist-add-intents.json`。
    ///
    /// 容器取不到时退回临时目录（不影响启动）。
    public static func defaultFileURL() -> URL {
        let base = (try? ContainerPaths.applicationSupport())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("library", isDirectory: true)
            .appendingPathComponent("playlist-add-intents.json")
    }

    private struct Envelope: Codable {
        var version: Int = 1
        var items: [PlaylistAddIntent] = []
    }

    // MARK: - 读 / 写

    /// 读盘（重启后待办仍在）。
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
                .sorted { $0.createdAt < $1.createdAt }
            lastError = nil
        } catch {
            items = []
            lastError = "Failed to read playlist add intents: \(error.localizedDescription)"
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
            lastError = "Failed to save playlist add intents: \(error.localizedDescription)"
        }
    }

    // MARK: - 编辑

    /// 加入一条待办（**同歌 + 同歌单去重**：已存在只更新元数据，不重复建）。
    @discardableResult
    public func add(song: RemoteSong, playlistID: UUID, at date: Date? = nil) -> PlaylistAddIntent {
        let stamp = date ?? now()
        var list = items
        if let index = list.firstIndex(where: { $0.songID == song.id && $0.playlistID == playlistID }) {
            list[index].songName = song.name
            list[index].artists = song.artists.map(\.name)
            list[index].album = song.album.name
            list[index].durationMs = song.durationMs
            // 封面信息一并留住（下载完成后音频里有封面）。
            if !song.album.picUrl.isEmpty { list[index].artworkURL = song.album.picUrl }
            if song.album.id > 0 { list[index].albumID = song.album.id }
            list[index].lastError = nil
        } else {
            list.append(PlaylistAddIntent(
                songID: song.id,
                songName: song.name,
                artists: song.artists.map(\.name),
                album: song.album.name,
                durationMs: song.durationMs,
                playlistID: playlistID,
                createdAt: stamp,
                artworkURL: song.album.picUrl.isEmpty ? nil : song.album.picUrl,
                albumID: song.album.id > 0 ? song.album.id : nil
            ))
        }
        items = list.sorted { $0.createdAt < $1.createdAt }
        save()
        return items.first { $0.songID == song.id && $0.playlistID == playlistID } ?? list[0]
    }

    /// 移除一条待办（已入单 / 歌单被删 / 用户放弃）。
    public func remove(id: UUID) {
        let before = items.count
        items = items.filter { $0.id != id }
        if items.count != before { save() }
    }

    /// 记录一次失败原因（**保留待办**：可重试，不丢目标歌单）。
    public func markError(id: UUID, message: String?) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastError = message
        save()
    }

    /// 是否已有这首歌 → 这个歌单的待办。
    public func contains(songID: Int64, playlistID: UUID) -> Bool {
        items.contains { $0.songID == songID && $0.playlistID == playlistID }
    }

    /// 某首歌的待办。
    public func intents(forSongID songID: Int64) -> [PlaylistAddIntent] {
        items.filter { $0.songID == songID }
    }

    /// 某首歌的目标歌单 id 列表（**Rust `dl.enqueue` 的 `targets`**）。
    public func playlistIDs(forSongID songID: Int64) -> [String] {
        intents(forSongID: songID).map { $0.playlistID.uuidString }
    }
}
