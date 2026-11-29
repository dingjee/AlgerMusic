import Foundation

// MARK: - 阶段 3 目录桥接（独立扩展文件；既有 `BridgeService` 不动）
//
// 全部复用 crates 侧既有 dispatch（只读、语义不变）：
// - `net.topPlaylists`   歌单雷达（**匿名可用**）
// - `net.playlistDetail` 歌单详情（匿名可读；网络歌单只读）
// - `net.personalFm`     私人 FM（需登录）
// - `net.userPlaylists`  账号歌单（需登录；uid 省略 = 当前账号）
// - `net.artistSublist`  关注艺人（需登录；Rust 侧分页取全）
// - `net.artistTopSongs` 艺人热门歌曲（匿名可用）
//
// 每日推荐 / 收藏专辑 / 专辑曲目走 OC 并行的 `OnlineCatalogBridge.swift`
// 接缝（`dailyRecommendedSongs` / `subscribedAlbums` / `albumCatalogSongs`）。

extension BridgeService {
    /// 歌单雷达：公开热门歌单（`net.topPlaylists`，匿名可用）。
    public func topPlaylists(
        category: String = "全部",
        order: String = "hot",
        limit: Int = 12,
        offset: Int = 0
    ) async throws -> [RemotePlaylist] {
        let response = try await callDictionary(
            "net.topPlaylists",
            params: ["cat": category, "order": order, "limit": limit, "offset": offset]
        )
        return JSONValue.array(response["playlists"]).compactMap { RemotePlaylist.parse($0) }
    }

    /// 歌单详情（`net.playlistDetail`，匿名可读）。
    public func playlistDetail(id: Int64) async throws -> PlaylistDetail {
        let response = try await callDictionary("net.playlistDetail", params: ["id": id])
        return PlaylistDetail.parse(response: response)
    }

    /// 私人 FM（`net.personalFm`，需登录）。
    public func personalFmSongs() async throws -> [RemoteSong] {
        let response = try await callDictionary("net.personalFm")
        return JSONValue.array(response["songs"]).compactMap { RemoteSong.parse($0) }
    }

    /// 账号下的网络歌单（`net.userPlaylists`，需登录；uid 省略时用当前账号）。
    public func userPlaylists(uid: Int64? = nil) async throws -> [RemotePlaylist] {
        var params: [String: Any] = [:]
        if let uid { params["uid"] = uid }
        let response = try await callDictionary("net.userPlaylists", params: params)
        return JSONValue.array(response["playlists"]).compactMap { RemotePlaylist.parse($0) }
    }

    /// 关注的艺人（`net.artistSublist`，需登录）。
    public func followedArtists() async throws -> [RemoteFollowedArtist] {
        let response = try await callDictionary("net.artistSublist")
        return JSONValue.array(response["artists"]).compactMap { RemoteFollowedArtist.parse($0) }
    }

    /// 艺人热门歌曲（`net.artistTopSongs`，匿名可用）。
    public func artistTopSongs(id: Int64) async throws -> [RemoteSong] {
        let response = try await callDictionary("net.artistTopSongs", params: ["id": id])
        return JSONValue.array(response["songs"]).compactMap { RemoteSong.parse($0) }
    }
}
