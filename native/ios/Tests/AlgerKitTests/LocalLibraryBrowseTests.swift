import AlgerKit
import Foundation
import XCTest

/// 本机浏览回归（阶段 3）：**专辑 / 艺人派生**、**分类检索**、**本地歌单联动**。
@MainActor
final class LocalLibraryBrowseTests: XCTestCase {
    private func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url = url.deletingLastPathComponent() }
        return url
    }

    private func makeFixtureDirectory(tag: String) -> URL {
        let dir = repoRoot()
            .appendingPathComponent(".artifacts/phase3-local-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func write(_ content: String = "audio", to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: url)
    }

    // MARK: - 专辑 / 艺人派生

    func testSubfolderBecomesAlbumAndFilenameBecomesArtist() async throws {
        let dir = makeFixtureDirectory(tag: "album")
        try write(to: dir.appendingPathComponent("叶惠美/周杰伦 - 晴天.mp3"))
        try write(to: dir.appendingPathComponent("叶惠美/周杰伦 - 稻香.mp3"))
        try write(to: dir.appendingPathComponent("杂项/陈奕迅 - 富士山下.mp3"))
        try write(to: dir.appendingPathComponent("周杰伦 - 本机单曲.mp3"))

        let store = LocalLibraryStore(directory: dir)
        await store.rescan()

        XCTAssertEqual(store.tracks.count, 4)
        let albumNames = store.albums.map(\.name)
        XCTAssertTrue(albumNames.contains("叶惠美"), "第一层子目录即专辑")
        XCTAssertTrue(albumNames.contains("杂项"))
        XCTAssertTrue(albumNames.contains(LocalLibraryStore.unknownAlbumName), "根目录文件进兜底专辑")
        XCTAssertEqual(store.albums.last?.name, LocalLibraryStore.unknownAlbumName, "兜底专辑排最后")

        let leafAlbum = try XCTUnwrap(store.albums.first { $0.name == "叶惠美" })
        XCTAssertEqual(leafAlbum.trackCount, 2)
        XCTAssertEqual(leafAlbum.artistNames, ["周杰伦"])

        let artistNames = store.artists.map(\.name)
        XCTAssertTrue(artistNames.contains("周杰伦"))
        XCTAssertTrue(artistNames.contains("陈奕迅"))
        let jay = try XCTUnwrap(store.artists.first { $0.name == "周杰伦" })
        XCTAssertEqual(jay.trackCount, 3)
        XCTAssertTrue(jay.albumNames.contains("叶惠美"))
    }

    func testQueueMetadataAlbumWinsOverFolderName() async throws {
        let dir = makeFixtureDirectory(tag: "meta-album")
        let filePath = dir.appendingPathComponent("目录名/旧解析名.mp3").standardizedFileURL.path
        try write(to: URL(fileURLWithPath: filePath))

        let task = DownloadTask.parse([
            "id": NSNumber(value: Int64(11)),
            "name": "晴天",
            "artist": "周杰伦",
            "album": "叶惠美",
            "path": filePath,
            "percent": 100,
            "status": "done",
        ])
        let store = LocalLibraryStore(directory: dir)
        await store.rescan(metadata: task.map { [$0] } ?? [])

        let track = try XCTUnwrap(store.tracks.first)
        XCTAssertEqual(track.album, "叶惠美", "队列元数据的专辑优先")
        XCTAssertEqual(track.artist, "周杰伦")
        XCTAssertEqual(track.songID, 11)
    }

    func testTrackIDIsStableReference() async throws {
        let dir = makeFixtureDirectory(tag: "stable-id")
        let file = dir.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: file)

        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        let track = try XCTUnwrap(store.tracks.first)
        XCTAssertEqual(track.id, LocalLibraryStore.standardized(file.path))
        XCTAssertEqual(store.track(id: file.path)?.id, track.id, "按路径能取回同一首")
        XCTAssertNil(store.track(id: "/nowhere/other.mp3"))
    }

    // MARK: - 分类检索

    func testSearchLocalCategorizesSongsAlbumsArtistsAndPlaylists() async throws {
        let dir = makeFixtureDirectory(tag: "search")
        try write(to: dir.appendingPathComponent("叶惠美/周杰伦 - 晴天.mp3"))
        try write(to: dir.appendingPathComponent("叶惠美/周杰伦 - 稻香.mp3"))

        let playlistFile = dir.appendingPathComponent("playlists.json")
        let store = LocalLibraryStore(directory: dir, playlistFile: playlistFile)
        await store.rescan()
        let song = try XCTUnwrap(store.tracks.first { $0.name == "晴天" })
        let playlist = try XCTUnwrap(store.playlists.create(name: "周杰伦循环"))
        store.playlists.add(track: song, to: playlist.id)

        // 歌名命中 → 歌曲；歌单里有这首歌 → 歌单也命中（专辑名不含关键词就不命中）。
        let bySong = store.searchLocal("晴天")
        XCTAssertEqual(bySong.songs.map(\.name), ["晴天"])
        XCTAssertTrue(bySong.albums.isEmpty)
        XCTAssertTrue(bySong.artists.isEmpty)
        XCTAssertEqual(bySong.playlists.map(\.name), ["周杰伦循环"])
        XCTAssertFalse(bySong.isEmpty)

        // 专辑名命中 → 专辑（该专辑的歌曲也算命中）。
        let byAlbum = store.searchLocal("叶惠美")
        XCTAssertEqual(byAlbum.albums.map(\.name), ["叶惠美"])
        XCTAssertEqual(byAlbum.songs.count, 2)
        XCTAssertTrue(byAlbum.artists.isEmpty)

        // 艺人名命中 → 艺人（专辑的艺人名也算命中）。
        let byArtist = store.searchLocal("周杰伦")
        XCTAssertEqual(byArtist.artists.map(\.name), ["周杰伦"])
        XCTAssertEqual(byArtist.albums.map(\.name), ["叶惠美"])

        // 只命中歌单名。
        let byPlaylist = store.searchLocal("循环")
        XCTAssertTrue(byPlaylist.songs.isEmpty)
        XCTAssertEqual(byPlaylist.playlists.count, 1)
        XCTAssertTrue(byPlaylist.albums.isEmpty)

        // 没有匹配。
        let none = store.searchLocal("不存在的关键词")
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(none.totalCount, 0)

        // 空关键词 → 空结果（不返回全部）。
        XCTAssertTrue(store.searchLocal("  ").isEmpty)
    }

    func testPlaylistEntriesResolveAgainstLibrary() async throws {
        let dir = makeFixtureDirectory(tag: "entries")
        let file = dir.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: file)

        let store = LocalLibraryStore(directory: dir, playlistFile: dir.appendingPathComponent("playlists.json"))
        await store.rescan()
        let track = try XCTUnwrap(store.tracks.first)
        let playlist = try XCTUnwrap(store.playlists.create(name: "我的歌单"))
        store.playlists.add(track: track, to: playlist.id)

        // 重新取歌单（编辑后 store 里的版本才是最新的）。
        let updated = try XCTUnwrap(store.playlists.playlist(id: playlist.id))
        let entries = store.playlists.entries(of: updated, library: store)
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].isMissing)
        XCTAssertEqual(entries[0].name, "晴天")
        XCTAssertEqual(entries[0].track?.id, track.id)
    }
}
