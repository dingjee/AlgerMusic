import Foundation

// MARK: - 阶段 3 在线目录模型（发现 / 收藏竖切）
//
// 形状与 Rust `crates/alger-bridge` dispatch 的 serde 输出逐字段对齐
// （全部 camelCase）。解析语义与既有 `RemoteSong.parse` 一致：
// 坏 ID 条目剔除、缺省字段兜底、空数组是合法结果。

/// 网络歌单概要（`net.topPlaylists` / `net.userPlaylists` 条目，
/// Rust `Playlist`：id / name / description? / coverImgUrl / trackCount /
/// creator{userId,nickname,avatarUrl} / subscribed）。
public struct RemotePlaylist: Identifiable, Equatable {
    public var id: Int64
    public var name: String
    public var description: String?
    public var coverImgUrl: String
    public var trackCount: Int
    public var creatorUserId: Int64
    public var creatorNickname: String
    /// 是否为当前用户创建的歌单（Rust `subscribed`）。
    public var subscribed: Bool

    public init(
        id: Int64,
        name: String,
        description: String? = nil,
        coverImgUrl: String = "",
        trackCount: Int = 0,
        creatorUserId: Int64 = 0,
        creatorNickname: String = "",
        subscribed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.coverImgUrl = coverImgUrl
        self.trackCount = trackCount
        self.creatorUserId = creatorUserId
        self.creatorNickname = creatorUserId == 0 ? "" : creatorNickname
        self.subscribed = subscribed
    }

    public static func parse(_ value: Any?) -> RemotePlaylist? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]), id > 0 else { return nil }
        let creator = JSONValue.dictionary(dict["creator"])
        return RemotePlaylist(
            id: id,
            name: JSONValue.string(dict["name"]) ?? "Untitled Playlist",
            description: JSONValue.string(dict["description"]),
            coverImgUrl: JSONValue.string(dict["coverImgUrl"]) ?? "",
            trackCount: JSONValue.int(dict["trackCount"]) ?? 0,
            creatorUserId: JSONValue.int64(creator["userId"]) ?? 0,
            creatorNickname: JSONValue.string(creator["nickname"]) ?? "",
            subscribed: JSONValue.bool(dict["subscribed"]) ?? false
        )
    }
}

/// 关注的艺人（`net.artistSublist` 条目，Rust `FollowArtist`：
/// id / name / picUrl / albumCount / musicCount；Rust 侧已分页取全）。
public struct RemoteFollowedArtist: Identifiable, Equatable {
    public var id: Int64
    public var name: String
    public var picUrl: String
    /// 专辑数量（展示用）。
    public var albumCount: Int
    /// 歌曲数量（展示用）。
    public var musicCount: Int

    public init(id: Int64, name: String, picUrl: String = "", albumCount: Int = 0, musicCount: Int = 0) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.albumCount = albumCount
        self.musicCount = musicCount
    }

    public static func parse(_ value: Any?) -> RemoteFollowedArtist? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]), id > 0 else { return nil }
        return RemoteFollowedArtist(
            id: id,
            name: JSONValue.string(dict["name"]) ?? "Unknown Artist",
            picUrl: JSONValue.string(dict["picUrl"]) ?? "",
            albumCount: JSONValue.int(dict["albumCount"]) ?? 0,
            musicCount: JSONValue.int(dict["musicCount"]) ?? 0
        )
    }
}

/// 歌单详情（`net.playlistDetail` 响应：playlist + songs + missing）。
///
/// **网络歌单完全只读**：这里只承接展示与播放，不提供任何写入口。
public struct PlaylistDetail: Equatable {
    public var playlist: RemotePlaylist
    public var songs: [RemoteSong]
    /// 歌单声明的曲目数里没能取到详情的数量（如实展示，不静默截断）。
    public var missingCount: Int

    public init(playlist: RemotePlaylist, songs: [RemoteSong], missingCount: Int) {
        self.playlist = playlist
        self.songs = songs
        self.missingCount = missingCount
    }

    /// 从 `net.playlistDetail` 响应字典装配（扩展方法与测试共用同一条路径）。
    public static func parse(response: [String: Any]) -> PlaylistDetail {
        // playlist 概要缺失/坏 ID 时不丢歌曲：用占位概要兜底（不应发生）。
        let playlist = RemotePlaylist.parse(response["playlist"])
            ?? RemotePlaylist(id: 0, name: "Playlist")
        let songs = JSONValue.array(response["songs"]).compactMap { RemoteSong.parse($0) }
        return PlaylistDetail(
            playlist: playlist,
            songs: songs,
            missingCount: JSONValue.int(response["missing"]) ?? 0
        )
    }
}

/// 目录加载状态（发现 / 收藏各分区共用：空与错分明，都给可行动提示）。
public enum CatalogLoadState: Equatable {
    /// 尚未触发（页签内由 `.task` 自动进入加载）。
    case idle
    case loading
    /// 拿到真实非空结果。
    case loaded
    /// 请求成功但结果为空（与失败区分，不显示重试）。
    case empty
    /// 断网（恢复联网后由 `.task(id: isOnline)` 自动重载）。
    case offline
    /// 需要登录（给登录入口）。
    case needLogin
    /// 音乐服务未连接（给「重试连接」）。
    case unavailable
    /// 请求失败（带原因，可重试）。
    case failed(String)
}
