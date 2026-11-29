import AlgerKit
import Foundation
import XCTest

/// 本机曲库扫描测试（第一阶段验收：下载文件不依赖队列也能找到并播放）。
///
/// 夹具只要求扩展名正确（扫描不解码音频）；夹具目录放在仓库
/// `.artifacts/phase1-local-library-tests/`（gitignored，clean 时清理）。
@MainActor
final class LocalLibraryStoreTests: XCTestCase {
    /// 从测试源文件路径定位仓库根（native/ios/Tests/AlgerKitTests/*.swift）。
    private func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url = url.deletingLastPathComponent() }
        return url
    }

    /// 建一个独立夹具目录（自动清理）。
    private func makeFixtureDirectory(tag: String) -> URL {
        let dir = repoRoot()
            .appendingPathComponent(".artifacts/phase1-local-library-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func write(_ content: Data, to url: URL) {
        try? content.write(to: url)
    }

    func testScanFindsAudioFilesWithoutQueueMetadata() throws {
        let dir = makeFixtureDirectory(tag: "scan")
        write(Data("mp3".utf8), to: dir.appendingPathComponent("周杰伦 - 晴天.mp3"))
        write(Data("flac".utf8), to: dir.appendingPathComponent("旅行的意义.flac"))
        write(Data("text".utf8), to: dir.appendingPathComponent("歌词.txt"))

        let (tracks, issue) = LocalLibraryStore.scan(directory: dir, metadata: [])
        XCTAssertNil(issue)
        XCTAssertEqual(tracks.count, 2, "非音频文件必须忽略")

        let sunnyTrack = try XCTUnwrap(tracks.first { $0.name == "晴天" })
        XCTAssertEqual(sunnyTrack.artist, "周杰伦", "Rust 下载命名约定：艺人 - 歌名")
        XCTAssertTrue(sunnyTrack.url.isFileURL)
        XCTAssertNil(sunnyTrack.songID, "没有队列元数据时歌曲 id 可为空，不影响播放")

        let noArtist = try XCTUnwrap(tracks.first { $0.name == "旅行的意义" })
        XCTAssertEqual(noArtist.artist, "", "无分隔符时整段视为歌名")
        XCTAssertEqual(noArtist.artistText, "Local file")
    }

    func testQueueMetadataOverridesFilenameAndLinksSongID() throws {
        let dir = makeFixtureDirectory(tag: "meta")
        let filePath = dir.appendingPathComponent("旧解析名.mp3").standardizedFileURL.path
        write(Data("mp3".utf8), to: URL(fileURLWithPath: filePath))
        write(Data("mp3".utf8), to: dir.appendingPathComponent("没人认领.flac"))

        let task = DownloadTask.parse([
            "id": NSNumber(value: Int64(42)),
            "name": "晴天",
            "artist": "周杰伦",
            "path": filePath,
            "percent": 100,
            "status": "done",
        ])
        let (tracks, _) = LocalLibraryStore.scan(directory: dir, metadata: [try XCTUnwrap(task)])

        let matched = try XCTUnwrap(tracks.first { $0.name == "晴天" })
        XCTAssertEqual(matched.songID, 42, "按路径匹配队列元数据")
        XCTAssertEqual(matched.artist, "周杰伦")

        let unmatched = try XCTUnwrap(tracks.first { $0.name == "没人认领" })
        XCTAssertNil(unmatched.songID, "对不上的文件不猜测 id")
    }

    func testSearchFiltersByNameAndArtistCaseInsensitive() async throws {
        let dir = makeFixtureDirectory(tag: "search")
        write(Data("a".utf8), to: dir.appendingPathComponent("周杰伦 - 晴天.mp3"))
        write(Data("b".utf8), to: dir.appendingPathComponent("Morrissey - Everyday.flac"))

        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertEqual(store.search("").count, 2, "空关键词返回全部")
        XCTAssertEqual(store.search("晴天").count, 1)
        XCTAssertEqual(store.search("周").count, 1, "艺人名参与匹配")
        XCTAssertEqual(store.search("everyday").count, 1, "大小写不敏感")
        XCTAssertEqual(store.search("不存在").count, 0)
    }

    func testLocalURLForSongID() async throws {
        let dir = makeFixtureDirectory(tag: "byid")
        let filePath = dir.appendingPathComponent("周杰伦 - 晴天.mp3").standardizedFileURL.path
        write(Data("a".utf8), to: URL(fileURLWithPath: filePath))
        let task = DownloadTask.parse([
            "id": NSNumber(value: Int64(7)),
            "name": "晴天",
            "artist": "周杰伦",
            "path": filePath,
            "percent": 100,
            "status": "done",
        ])
        let store = LocalLibraryStore(directory: dir)
        await store.rescan(metadata: task.map { [$0] } ?? [])
        XCTAssertEqual(store.localURL(forSongID: 7), URL(fileURLWithPath: filePath))
        XCTAssertNil(store.localURL(forSongID: 8))
    }

    func testMissingDirectoryYieldsEmptyWithoutIssue() async {
        let dir = makeFixtureDirectory(tag: "missing").appendingPathComponent("不存在")
        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertTrue(store.tracks.isEmpty, "目录未创建（首次使用）视为空曲库")
        XCTAssertNil(store.scanIssue)
    }

    func testNewestFileFirst() throws {
        let dir = makeFixtureDirectory(tag: "order")
        let older = dir.appendingPathComponent("旧歌.mp3")
        let newer = dir.appendingPathComponent("新歌.mp3")
        write(Data("a".utf8), to: older)
        write(Data("b".utf8), to: newer)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: older.path
        )

        let (tracks, _) = LocalLibraryStore.scan(directory: dir, metadata: [])
        XCTAssertEqual(tracks.first?.name, "新歌", "最近加入的排前面")
    }

    func testParseFilenameVariants() {
        XCTAssertEqual(LocalLibraryStore.parseFilename("周杰伦 - 晴天").artist, "周杰伦")
        XCTAssertEqual(LocalLibraryStore.parseFilename("周杰伦 - 晴天").name, "晴天")
        XCTAssertEqual(LocalLibraryStore.parseFilename("solo").artist, "")
        XCTAssertEqual(LocalLibraryStore.parseFilename("solo").name, "solo")
        // 缺艺人或缺歌名时不猜测，整段按歌名保留。
        XCTAssertEqual(LocalLibraryStore.parseFilename(" - 晴天").name, "- 晴天")
        XCTAssertEqual(LocalLibraryStore.parseFilename("周杰伦 - ").name, "周杰伦 -")
    }
}
