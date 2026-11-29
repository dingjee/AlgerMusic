import AlgerKit
import Foundation
import XCTest

/// OnlineCatalogBridge 纯解码测试：只验证 Swift 侧对桥接协议形状的解析，
/// 不发起任何 FFI 调用（新 dispatch 方法由 crates 侧协议回归覆盖）。
final class OnlineCatalogBridgeTests: XCTestCase {
    // MARK: - OnlineCatalogItem

    func testItemParsesFullShape() {
        let item = OnlineCatalogItem.parse([
            "id": 1000,
            "name": "歌单甲",
            "detail": "描述文字",
            "picUrl": "https://p1.music.126.net/cover.jpg",
        ])
        XCTAssertEqual(
            item,
            OnlineCatalogItem(
                id: 1000,
                name: "歌单甲",
                detail: "描述文字",
                picUrl: "https://p1.music.126.net/cover.jpg"
            )
        )
    }

    /// 坏 ID（缺失 / 0 / 负数）必须剔除——与 RemoteSong.parse 同语义。
    func testItemRejectsBadIDs() {
        XCTAssertNil(OnlineCatalogItem.parse(["name": "x"]))
        XCTAssertNil(OnlineCatalogItem.parse(["id": 0, "name": "x"]))
        XCTAssertNil(OnlineCatalogItem.parse(["id": -1, "name": "x"]))
    }

    /// 缺省字段兜底：detail / picUrl 缺失或 null → 空串，绝不崩溃。
    func testItemDefaultsMissingDetailAndPic() {
        let item = OnlineCatalogItem.parse(["id": 7, "name": "艺人乙"])
        XCTAssertEqual(item?.detail, "")
        XCTAssertEqual(item?.picUrl, "")
        let nulls = OnlineCatalogItem.parse(["id": 8, "name": "n", "detail": NSNull(), "picUrl": NSNull()])
        XCTAssertEqual(nulls?.detail, "")
        XCTAssertEqual(nulls?.picUrl, "")
    }

    /// kind 原始值与桥接 `net.searchCatalog` 参数一一对应。
    func testKindRawValues() {
        XCTAssertEqual(OnlineCatalogKind.playlist.rawValue, "playlist")
        XCTAssertEqual(OnlineCatalogKind.artist.rawValue, "artist")
        XCTAssertEqual(OnlineCatalogKind.album.rawValue, "album")
    }

    // MARK: - 桥接响应形状（与 Rust dispatch 输出逐字段对齐的纯解码）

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

    /// `net.dailySongs` / `net.searchCatalog` 等返回的标准歌曲数组。
    func testSongsArrayDecodesToRemoteSongs() {
        let payload: [String: Any] = ["songs": [songPayload(186016, "晴天"), songPayload(1, "x")]]
        let raw = payload["songs"] as? [Any] ?? []
        let songs = raw.compactMap { RemoteSong.parse($0) }
        XCTAssertEqual(songs.count, 2)
        XCTAssertEqual(songs[0].id, 186016)
        XCTAssertEqual(songs[0].name, "晴天")
        XCTAssertEqual(songs[0].artistText, "周杰伦")
        XCTAssertEqual(songs[0].album.picUrl, "http://x/y.jpg")
        XCTAssertEqual(songs[0].durationMs, 269_000)
    }

    /// 歌曲数组中的坏条目跳过、不整体失败；空数组是合法结果。
    func testSongsArraySkipsBadEntriesAndAcceptsEmpty() {
        let songsRaw: [Any] = [songPayload(5, "好"), ["name": "没有ID"], ["id": 0]]
        let payload: [String: Any] = ["songs": songsRaw]
        let raw = payload["songs"] as? [Any] ?? []
        let songs = raw.compactMap { RemoteSong.parse($0) }
        XCTAssertEqual(songs.map { $0.id }, [5])

        let empty: [String: Any] = ["songs": []]
        XCTAssertTrue((empty["songs"] as? [Any] ?? []).isEmpty)
    }

    /// `net.albumSublist` 返回的标准专辑数组（id/name/picUrl）。
    func testAlbumsArrayDecodesToRemoteAlbums() {
        let payload: [String: Any] = ["albums": [
            ["id": 18877, "name": "叶惠美", "picUrl": "http://x/y.jpg"],
            ["id": 9, "name": "无封面", "picUrl": ""],
        ]]
        let raw = payload["albums"] as? [Any] ?? []
        let albums = raw.compactMap { RemoteAlbum.parse($0) }
        XCTAssertEqual(albums.count, 2)
        XCTAssertEqual(albums[0].id, 18877)
        XCTAssertEqual(albums[0].picUrl, "http://x/y.jpg")
        XCTAssertEqual(albums[1].picUrl, "")
    }

    /// `net.searchCatalog` 返回 items + total（total 缺失时回退 items.count，
    /// 与 BridgeService.searchSongs 的 total 语义一致）。
    func testSearchCatalogShape() {
        let response: [String: Any] = [
            "items": [
                ["id": 1000, "name": "歌单", "detail": "d", "picUrl": "u"],
                ["id": 0, "name": "坏条目", "detail": "", "picUrl": ""],
            ] as [Any],
            "total": 12345,
        ]
        let raw = response["items"] as? [Any] ?? []
        let items = raw.compactMap { OnlineCatalogItem.parse($0) }
        XCTAssertEqual(items.count, 1, "坏 ID 条目剔除")
        XCTAssertEqual(items[0].id, 1000)
        XCTAssertEqual((response["total"] as? NSNumber).map { $0.intValue } ?? items.count, 12345)

        // total 缺失 → 回退为可见条目数
        let noTotal: [String: Any] = ["items": [["id": 3, "name": "n", "detail": "", "picUrl": ""]]]
        let fallbackRaw = noTotal["items"] as? [Any] ?? []
        let fallback = fallbackRaw.compactMap { OnlineCatalogItem.parse($0) }
        XCTAssertEqual((noTotal["total"] as? NSNumber).map { $0.intValue } ?? fallback.count, fallback.count)
    }

    /// `net.albumDetail` 返回的专辑曲目数组（albumCatalogSongs 的形状）。
    func testAlbumDetailSongsShape() {
        let response: [String: Any] = [
            "album": ["id": 18877, "name": "叶惠美", "picUrl": "http://x/y.jpg", "artists": []],
            "songs": [songPayload(186016, "晴天")],
        ]
        let raw = response["songs"] as? [Any] ?? []
        let songs = raw.compactMap { RemoteSong.parse($0) }
        XCTAssertEqual(songs.count, 1)
        XCTAssertEqual(songs[0].id, 186016)
    }
}
