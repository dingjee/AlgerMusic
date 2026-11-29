import AlgerKit
import Foundation
import XCTest

/// 封面加载器回归：**缓存键 / 尺寸解码 / 本机内嵌封面 / 持久化**。
///
/// 全部用 **本地夹具**（临时目录里的真实文件），不依赖网络与账号。
final class ArtworkLoaderTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("artwork-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: - 夹具

    /// 一张 **真实可解码** 的 PNG（1×1 像素）。
    private func tinyPNG() -> Data {
        // 最小合法 PNG：8 字节签名 + IHDR + 1 个像素 + IEND。
        let bytes: [UInt8] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82,
        ]
        return Data(bytes)
    }

    private func writeFixture(name: String, data: Data) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    // MARK: - 解码与尺寸

    func testDecodesRealImageAtTargetSize() throws {
        let data = tinyPNG()
        let image = ArtworkLoader.decode(data, maxPixelSize: 64)
        XCTAssertNotNil(image, "真实 PNG 必须能解码")
        XCTAssertGreaterThan(image?.width ?? 0, 0)
    }

    func testRejectsNonImageData() {
        XCTAssertNil(
            ArtworkLoader.decode(Data("<html>not an image</html>".utf8), maxPixelSize: 64),
            "非图片数据不得解出图"
        )
        XCTAssertNil(ArtworkLoader.decode(Data(), maxPixelSize: 64), "空数据不得解出图")
    }

    func testPixelSizeScalesWithRequestedSize() {
        XCTAssertEqual(ArtworkLoader.pixelSize(for: 44), 88)
        XCTAssertEqual(ArtworkLoader.pixelSize(for: 24), 48)
        // 极小尺寸也有下限（避免 0 像素解码失败）。
        XCTAssertGreaterThanOrEqual(ArtworkLoader.pixelSize(for: 1), 16)
    }

    // MARK: - 本机文件身份（缓存键）

    func testLocalIdentityTracksPathSizeAndModificationTime() throws {
        let url = try writeFixture(name: "a.bin", data: Data(repeating: 1, count: 10))
        let first = try XCTUnwrap(ArtworkLoader.localIdentity(for: url))
        XCTAssertTrue(first.contains(url.path))

        // 改内容 → 大小变了 → 身份变了（旧缓存不会命中）。
        try Data(repeating: 2, count: 20).write(to: url)
        let second = try XCTUnwrap(ArtworkLoader.localIdentity(for: url))
        XCTAssertNotEqual(first, second, "文件内容变了，身份必须变（不能拿旧图）")
    }

    func testLocalIdentityIsNilForMissingFile() {
        let missing = scratch.appendingPathComponent("nope.mp3")
        XCTAssertNil(ArtworkLoader.localIdentity(for: missing))
    }

    // MARK: - 本机内嵌封面（不走网络）

    func testLocalFileArtworkUsesInjectedProvider() async throws {
        let loader = ArtworkLoader()
        let url = try writeFixture(name: "b.mp3", data: Data(repeating: 3, count: 32))
        let expected = tinyPNG()

        var requested: [URL] = []
        loader.setLocalArtworkProvider { fileURL in
            requested.append(fileURL)
            return expected
        }
        defer { loader.clearLocalArtworkProvider() }

        let image = await loader.image(forLocalFile: url, size: 40)
        XCTAssertNotNil(image, "注入的兜底读取器必须能给出封面")
        XCTAssertEqual(requested.count, 1)
        XCTAssertEqual(requested.first, url)
    }

    func testLocalFileArtworkIsCachedByIdentity() async throws {
        let loader = ArtworkLoader()
        let url = try writeFixture(name: "c.mp3", data: Data(repeating: 4, count: 32))
        var calls = 0
        loader.setLocalArtworkProvider { _ in
            calls += 1
            return self.tinyPNG()
        }
        defer { loader.clearLocalArtworkProvider() }

        _ = await loader.image(forLocalFile: url, size: 40)
        _ = await loader.image(forLocalFile: url, size: 40)
        XCTAssertEqual(calls, 1, "同一文件同一尺寸只该读一次（共用缓存）")

        // 尺寸不同 → 另一档缓存（按目标尺寸解码）。
        _ = await loader.image(forLocalFile: url, size: 120)
        XCTAssertEqual(calls, 2, "不同尺寸是另一档缓存")
    }

    func testLocalFileWithoutArtworkReturnsNil() async throws {
        let loader = ArtworkLoader()
        let url = try writeFixture(name: "d.mp3", data: Data(repeating: 5, count: 32))
        loader.setLocalArtworkProvider { _ in
            throw FFIClientError.bridge(code: "Business", message: "no cover")
        }
        defer { loader.clearLocalArtworkProvider() }

        let image = await loader.image(forLocalFile: url, size: 40)
        XCTAssertNil(image, "没有内嵌封面时返回 nil（占位顶上，文件照常可播）")
    }

    // MARK: - 封面请求模型（opt-in）

    func testArtworkRequestFromSongUsesAlbumCover() {
        let song = RemoteSong(
            id: 1,
            name: "晴天",
            artists: [RemoteArtist(id: 2, name: "周杰伦")],
            album: RemoteAlbum(id: 3, name: "叶惠美", picUrl: "https://example.invalid/cover.jpg"),
            durationMs: 1000
        )
        let request = ArtworkRequest(song: song)
        XCTAssertEqual(request?.url?.absoluteString, "https://example.invalid/cover.jpg")
        XCTAssertEqual(request?.albumID, 3)
        XCTAssertTrue(request?.isUsable == true)
    }

    func testArtworkRequestIsNilWhenSongHasNoCover() {
        let song = RemoteSong(
            id: 1,
            name: "晴天",
            artists: [],
            album: RemoteAlbum(id: 0, name: "未知专辑", picUrl: ""),
            durationMs: 0
        )
        XCTAssertNil(ArtworkRequest(song: song), "没有封面信息就不该发起封面请求")
    }

    func testArtworkRequestRestoresFromPersistedFields() {
        let request = ArtworkRequest(artworkURL: "https://example.invalid/c.png", albumID: 9)
        XCTAssertEqual(request?.url?.absoluteString, "https://example.invalid/c.png")
        XCTAssertEqual(request?.albumID, 9)
        XCTAssertNil(ArtworkRequest(artworkURL: nil, albumID: nil))
    }
}

/// 待联网任务 / 入单意图的封面 **持久化** 回归。
@MainActor
final class ArtworkPersistenceTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("artwork-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func makeSong() -> RemoteSong {
        RemoteSong(
            id: 42,
            name: "晴天",
            artists: [RemoteArtist(id: 1, name: "周杰伦")],
            album: RemoteAlbum(id: 7, name: "叶惠美", picUrl: "https://example.invalid/cover.jpg"),
            durationMs: 240_000
        )
    }

    func testPendingDownloadKeepsCoverAcrossRestart() throws {
        let file = scratch.appendingPathComponent("pending.json")
        let store = PendingDownloadStore(fileURL: file)
        store.add(song: makeSong())

        XCTAssertEqual(store.items.first?.artworkURL, "https://example.invalid/cover.jpg")
        XCTAssertEqual(store.items.first?.albumID, 7)

        // 重启读盘：封面信息仍在（断网期间也不丢）。
        let reloaded = PendingDownloadStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.items.first?.artworkURL, "https://example.invalid/cover.jpg")
        XCTAssertEqual(reloaded.items.first?.albumID, 7)
        // 还原成曲目时封面地址也要带上（入队才能带封面）。
        XCTAssertEqual(reloaded.items.first?.song.album.picUrl, "https://example.invalid/cover.jpg")
        XCTAssertNotNil(reloaded.items.first?.artworkRequest)
    }

    func testPendingDownloadReadsLegacyJSONWithoutCoverFields() throws {
        let file = scratch.appendingPathComponent("legacy-pending.json")
        let legacy = """
        {
          "version": 1,
          "items": [
            {
              "id": 42,
              "name": "晴天",
              "artists": ["周杰伦"],
              "album": "叶惠美",
              "durationMs": 240000,
              "createdAt": "2026-01-01T00:00:00Z",
              "attempts": 0
            }
          ]
        }
        """
        try Data(legacy.utf8).write(to: file)
        let store = PendingDownloadStore(fileURL: file)
        store.load()
        XCTAssertEqual(store.items.count, 1, "旧 JSON 必须能读")
        XCTAssertNil(store.items.first?.artworkURL)
        XCTAssertNil(store.items.first?.artworkRequest)
    }

    func testPlaylistAddIntentKeepsCoverAcrossRestart() throws {
        let file = scratch.appendingPathComponent("intents.json")
        let store = PlaylistAddIntentStore(fileURL: file)
        let playlistID = UUID()
        store.add(song: makeSong(), playlistID: playlistID)

        XCTAssertEqual(store.items.first?.artworkURL, "https://example.invalid/cover.jpg")
        XCTAssertEqual(store.items.first?.albumID, 7)

        let reloaded = PlaylistAddIntentStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.items.first?.artworkURL, "https://example.invalid/cover.jpg")
        XCTAssertEqual(reloaded.items.first?.song.album.picUrl, "https://example.invalid/cover.jpg")
    }

    func testPlaylistAddIntentReadsLegacyJSONWithoutCoverFields() throws {
        let file = scratch.appendingPathComponent("legacy-intents.json")
        let legacy = """
        {
          "version": 1,
          "items": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "songID": 42,
              "songName": "晴天",
              "artists": ["周杰伦"],
              "album": "叶惠美",
              "durationMs": 240000,
              "playlistID": "66666666-7777-8888-9999-000000000000",
              "createdAt": "2026-01-01T00:00:00Z"
            }
          ]
        }
        """
        try Data(legacy.utf8).write(to: file)
        let store = PlaylistAddIntentStore(fileURL: file)
        store.load()
        XCTAssertEqual(store.items.count, 1, "旧 JSON 必须能读")
        XCTAssertNil(store.items.first?.artworkURL)
    }
}
