import AlgerKit
import Foundation
import XCTest

/// 阶段 3 目录编解码夹具回归：Swift 侧对既有 Rust dispatch 响应形状的解析。
///
/// 不发起任何 FFI 调用；形状与 `crates/alger-bridge` dispatch 的
/// serde 输出（camelCase）逐字段对齐。覆盖：
/// - `net.topPlaylists` / `net.userPlaylists` 的歌单条目（RemotePlaylist）
/// - `net.playlistDetail` 的歌单详情装配（PlaylistDetail.parse）
/// - `net.personalFm` / `net.artistTopSongs` 的歌曲数组（RemoteSong）
/// - `net.artistSublist` 的关注艺人条目（RemoteFollowedArtist）
/// - CatalogRequestTracker 过期响应裁决（代数 + 账号双维度）
final class CatalogBridgeTests: XCTestCase {
    // MARK: - 夹具（与 Rust serde 输出同形状）

    /// 标准歌曲条目（Rust `Song` camelCase）。
    private func songPayload(_ id: Int64, _ name: String) -> [String: Any] {
        [
            "id": id,
            "name": name,
            "artists": [["id": 6452, "name": "周杰伦"]],
            "album": ["id": 18877, "name": "叶惠美", "picUrl": "http://x/y.jpg"],
            "durationMs": 269_000,
            "fee": 0,
            "copyright": 0,
        ]
    }

    /// 标准歌单条目（Rust `Playlist` camelCase）。
    private func playlistPayload(_ id: Int64, _ name: String) -> [String: Any] {
        [
            "id": id,
            "name": name,
            "description": "描述文字",
            "coverImgUrl": "https://p1.music.126.net/cover.jpg",
            "trackCount": 20,
            "creator": [
                "userId": 42,
                "nickname": "创建者甲",
                "avatarUrl": "https://p1.music.126.net/avatar.jpg",
            ],
            "trackIds": [["id": 186016], ["id": 186017]],
            "subscribed": true,
        ]
    }

    /// 与桥接扩展同一条解析路径：取数组键并逐条 compactMap 解析。
    private func decodeList<T>(_ key: String, from response: [String: Any], parse: (Any) -> T?) -> [T] {
        ((response[key] as? [Any]) ?? []).compactMap(parse)
    }

    // MARK: - RemotePlaylist（topPlaylists / userPlaylists 条目）

    func testPlaylistParsesFullShape() {
        let playlist = RemotePlaylist.parse(playlistPayload(1001, "歌单甲"))
        XCTAssertEqual(playlist?.id, 1001)
        XCTAssertEqual(playlist?.name, "歌单甲")
        XCTAssertEqual(playlist?.description, "描述文字")
        XCTAssertEqual(playlist?.coverImgUrl, "https://p1.music.126.net/cover.jpg")
        XCTAssertEqual(playlist?.trackCount, 20)
        XCTAssertEqual(playlist?.creatorUserId, 42)
        XCTAssertEqual(playlist?.creatorNickname, "创建者甲")
        XCTAssertEqual(playlist?.subscribed, true)
    }

    /// 坏 ID（缺失 / 0 / 负数）剔除；description 为 null 时归一为 nil。
    func testPlaylistRejectsBadIDAndNullDescription() {
        XCTAssertNil(RemotePlaylist.parse(["name": "x"]))
        XCTAssertNil(RemotePlaylist.parse(["id": 0, "name": "x"]))
        XCTAssertNil(RemotePlaylist.parse(["id": -5, "name": "x"]))

        var payload = playlistPayload(1, "n")
        payload["description"] = NSNull()
        XCTAssertNil(RemotePlaylist.parse(payload)?.description)
    }

    /// 缺省字段兜底：creator 缺失 / description 缺失不崩。
    func testPlaylistDefaultsMissingFields() {
        let playlist = RemotePlaylist.parse(["id": 7, "name": "歌单乙"])
        XCTAssertEqual(playlist?.trackCount, 0)
        XCTAssertEqual(playlist?.creatorUserId, 0)
        XCTAssertEqual(playlist?.creatorNickname, "")
        XCTAssertEqual(playlist?.subscribed, false)
    }

    /// `net.topPlaylists` / `net.userPlaylists` 响应形状：{"playlists":[…]}。
    func testPlaylistsResponseDecodes() {
        let response: [String: Any] = ["playlists": [playlistPayload(1001, "甲"), playlistPayload(1002, "乙")]]
        let playlists = decodeList("playlists", from: response, parse: RemotePlaylist.parse)
        XCTAssertEqual(playlists.map(\.id), [1001, 1002])

        // 坏条目跳过、空数组是合法结果
        let mixed: [String: Any] = ["playlists": [playlistPayload(9, "好"), ["name": "无ID"]]]
        XCTAssertEqual(decodeList("playlists", from: mixed, parse: RemotePlaylist.parse).map(\.id), [9])
        XCTAssertTrue(decodeList("playlists", from: ["playlists": []], parse: RemotePlaylist.parse).isEmpty)
    }

    // MARK: - PlaylistDetail（net.playlistDetail）

    func testPlaylistDetailAssembly() {
        let response: [String: Any] = [
            "playlist": playlistPayload(1001, "歌单甲"),
            "songs": [songPayload(186016, "晴天"), songPayload(186017, "以父之名")],
            "missing": 3,
        ]
        let detail = PlaylistDetail.parse(response: response)
        XCTAssertEqual(detail.playlist.id, 1001)
        XCTAssertEqual(detail.playlist.name, "歌单甲")
        XCTAssertEqual(detail.songs.map(\.id), [186016, 186017])
        XCTAssertEqual(detail.songs[0].artistText, "周杰伦")
        XCTAssertEqual(detail.songs[0].album.picUrl, "http://x/y.jpg")
        XCTAssertEqual(detail.missingCount, 3)
    }

    /// playlist 概要缺失：歌曲不丢、占位兜底、missing 缺省为 0。
    func testPlaylistDetailToleratesMissingPlaylist() {
        let response: [String: Any] = ["songs": [songPayload(1, "x")]]
        let detail = PlaylistDetail.parse(response: response)
        XCTAssertEqual(detail.playlist.name, "Playlist")
        XCTAssertEqual(detail.songs.map(\.id), [1])
        XCTAssertEqual(detail.missingCount, 0)
    }

    // MARK: - 歌曲数组（net.personalFm / net.artistTopSongs）

    /// `net.personalFm` / `net.artistTopSongs` 响应形状：{"songs":[…]}。
    func testSongsResponseDecodes() {
        let response: [String: Any] = ["songs": [songPayload(186016, "晴天"), songPayload(347230, "海阔天空")]]
        let songs = decodeList("songs", from: response, parse: RemoteSong.parse)
        XCTAssertEqual(songs.map(\.id), [186016, 347230])
        XCTAssertEqual(songs[0].durationMs, 269_000)

        // 坏条目跳过、空数组合法
        let mixed: [String: Any] = ["songs": [songPayload(5, "好"), ["name": "没有ID"], ["id": 0]]]
        XCTAssertEqual(decodeList("songs", from: mixed, parse: RemoteSong.parse).map(\.id), [5])
        XCTAssertTrue(decodeList("songs", from: ["songs": []], parse: RemoteSong.parse).isEmpty)
    }

    // MARK: - RemoteFollowedArtist（net.artistSublist）

    /// `net.artistSublist` 条目形状（Rust `FollowArtist` camelCase）。
    func testFollowedArtistParses() {
        let artist = RemoteFollowedArtist.parse([
            "id": 6452,
            "name": "周杰伦",
            "picUrl": "https://p1.music.126.net/artist.jpg",
            "albumCount": 34,
            "musicCount": 412,
        ])
        XCTAssertEqual(artist?.id, 6452)
        XCTAssertEqual(artist?.name, "周杰伦")
        XCTAssertEqual(artist?.picUrl, "https://p1.music.126.net/artist.jpg")
        XCTAssertEqual(artist?.albumCount, 34)
        XCTAssertEqual(artist?.musicCount, 412)
    }

    func testFollowedArtistRejectsBadIDAndDefaults() {
        XCTAssertNil(RemoteFollowedArtist.parse(["name": "x"]))
        XCTAssertNil(RemoteFollowedArtist.parse(["id": 0, "name": "x"]))
        let artist = RemoteFollowedArtist.parse(["id": 7, "name": "艺人乙"])
        XCTAssertEqual(artist?.picUrl, "")
        XCTAssertEqual(artist?.albumCount, 0)
        XCTAssertEqual(artist?.musicCount, 0)
    }

    /// `net.artistSublist` 响应形状：{"artists":[…]}。
    func testArtistSublistResponseDecodes() {
        let response: [String: Any] = ["artists": [
            ["id": 6452, "name": "周杰伦", "picUrl": "u", "albumCount": 34, "musicCount": 412],
            ["id": 7760, "name": "五月天", "picUrl": "", "albumCount": 20, "musicCount": 200],
        ]]
        let artists = decodeList("artists", from: response, parse: RemoteFollowedArtist.parse)
        XCTAssertEqual(artists.map(\.id), [6452, 7760])
        XCTAssertTrue(decodeList("artists", from: ["artists": []], parse: RemoteFollowedArtist.parse).isEmpty)
    }

    // MARK: - CatalogRequestTracker（过期响应裁决）

    func testTrackerLatestGenerationWins() {
        let tracker = CatalogRequestTracker()
        let first = tracker.begin(accountUserId: 1)
        let second = tracker.begin(accountUserId: 1)
        XCTAssertFalse(tracker.isCurrent(first, accountUserId: 1), "旧代数响应丢弃")
        XCTAssertTrue(tracker.isCurrent(second, accountUserId: 1))
    }

    /// 换账号：旧账号的响应绝不落地（核心回归）。
    func testTrackerAccountSwitchDiscardsStaleResult() {
        let tracker = CatalogRequestTracker()
        let ticket = tracker.begin(accountUserId: 100)
        XCTAssertTrue(tracker.isCurrent(ticket, accountUserId: 100))
        XCTAssertFalse(tracker.isCurrent(ticket, accountUserId: 200), "旧账号结果显示给新账号 = 过期")
        XCTAssertFalse(tracker.isCurrent(ticket, accountUserId: nil), "登录态变化也视为过期")
    }

    /// 匿名请求（nil 账号）在途时用户登录 → 响应过期。
    func testTrackerAnonymousRequestInvalidatedByLogin() {
        let tracker = CatalogRequestTracker()
        let ticket = tracker.begin(accountUserId: nil)
        XCTAssertTrue(tracker.isCurrent(ticket, accountUserId: nil))
        XCTAssertFalse(tracker.isCurrent(ticket, accountUserId: 100))
    }

    func testTrackerTicketEquatable() {
        let tracker = CatalogRequestTracker()
        let a = tracker.begin(accountUserId: nil)
        let b = tracker.begin(accountUserId: nil)
        XCTAssertEqual(a, CatalogRequestTicket(generation: 1, accountUserId: nil))
        XCTAssertNotEqual(a, b)
    }
}
