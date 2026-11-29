import AlgerKit
import Foundation
import XCTest

/// 本机歌单回归（阶段 3 本地管理）：持久化 + 常见编辑 + **媒体根相对引用**。
///
/// 夹具放在仓库 `.artifacts/phase3-local-tests/`（gitignored，测试结束自动清理）。
@MainActor
final class LocalPlaylistsTests: XCTestCase {
    /// 从测试源文件路径定位仓库根（native/ios/Tests/AlgerKitTests/*.swift）。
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

    /// 媒体根（= 曲库目录）。
    private func makeMediaRoot(tag: String) -> URL {
        let dir = makeFixtureDirectory(tag: tag).appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 在媒体根里造一个真实文件 + 对应曲目（id 与曲库口径一致）。
    @discardableResult
    private func makeTrack(
        in root: URL,
        name: String,
        artist: String = "本机歌手"
    ) throws -> LocalTrack {
        let url = root.appendingPathComponent("\(artist) - \(name).mp3")
        try Data("audio".utf8).write(to: url)
        return LocalTrack(
            id: LocalLibraryStore.standardized(url.path),
            name: name,
            artist: artist,
            album: "本机",
            url: url,
            fileSize: 5,
            modifiedAt: nil,
            songID: nil
        )
    }

    // MARK: - 持久化

    func testCreateRenameDeletePersistAcrossReloads() throws {
        let root = makeMediaRoot(tag: "playlist")
        let file = root.deletingLastPathComponent().appendingPathComponent("playlists.json")
        let store = LocalPlaylistStore(fileURL: file, root: root)
        store.load()
        XCTAssertTrue(store.playlists.isEmpty)

        let created = try XCTUnwrap(store.create(name: "通勤"))
        XCTAssertEqual(store.playlists.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "新建歌单要立即落盘")

        // 重新读盘（模拟重启）。
        let reloaded = LocalPlaylistStore(fileURL: file, root: root)
        reloaded.load()
        XCTAssertEqual(reloaded.playlists.count, 1)
        XCTAssertEqual(reloaded.playlists.first?.name, "通勤")

        store.rename(id: created.id, to: "路上听")
        let afterRename = LocalPlaylistStore(fileURL: file, root: root)
        afterRename.load()
        XCTAssertEqual(afterRename.playlists.first?.name, "路上听")

        store.delete(id: created.id)
        XCTAssertTrue(store.playlists.isEmpty)
        let afterDelete = LocalPlaylistStore(fileURL: file, root: root)
        afterDelete.load()
        XCTAssertTrue(afterDelete.playlists.isEmpty, "删除后重启也不该复活")
    }

    func testEmptyNameIsRejected() throws {
        let root = makeMediaRoot(tag: "empty-name")
        let store = LocalPlaylistStore(
            fileURL: root.deletingLastPathComponent().appendingPathComponent("playlists.json"),
            root: root
        )
        store.load()
        XCTAssertNil(store.create(name: "   "))
        XCTAssertTrue(store.playlists.isEmpty)
    }

    func testDuplicateNameLookup() throws {
        let root = makeMediaRoot(tag: "dup-name")
        let store = LocalPlaylistStore(
            fileURL: root.deletingLastPathComponent().appendingPathComponent("playlists.json"),
            root: root
        )
        store.load()
        let created = try XCTUnwrap(store.create(name: "通勤"))
        XCTAssertEqual(store.playlist(named: "通勤")?.id, created.id)
        XCTAssertNil(store.playlist(named: "不存在"))
    }

    // MARK: - 曲目编辑

    func testAddRemoveAndResolveTrackEntries() async throws {
        let root = makeMediaRoot(tag: "tracks")
        let library = LocalLibraryStore(
            directory: root,
            playlistFile: root.deletingLastPathComponent().appendingPathComponent("playlists.json"),
            importIndexFile: root.deletingLastPathComponent().appendingPathComponent("imports.json")
        )
        // 先有文件，再扫库（曲库只认磁盘上真实存在的文件）。
        let track = try makeTrack(in: root, name: "晴天", artist: "周杰伦")
        await library.rescan()
        let playlist = try XCTUnwrap(library.playlists.create(name: "歌单"))

        XCTAssertTrue(library.playlists.add(track: track, to: playlist.id))
        XCTAssertFalse(library.playlists.add(track: track, to: playlist.id), "重复加入不重复记录")
        let updated = try XCTUnwrap(library.playlists.playlist(id: playlist.id))
        XCTAssertEqual(updated.trackCount, 1)

        // 落盘的是 **媒体根相对路径**（不含容器绝对路径）。
        let reference = try XCTUnwrap(library.playlists.reference(for: track))
        XCTAssertEqual(reference, "周杰伦 - 晴天.mp3")
        XCTAssertEqual(updated.trackIDs, [reference])
        XCTAssertEqual(updated.snapshots.first?.id, reference)

        // 文件在 → 条目解析到本机曲目。
        let entries = library.playlists.entries(of: updated, library: library)
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].isMissing)
        XCTAssertEqual(entries[0].name, "晴天")

        // 文件被移走 → 条目降级为快照（名字还在）。
        try FileManager.default.removeItem(at: track.url)
        await library.rescan()
        let missing = library.playlists.entries(of: updated, library: library)
        XCTAssertEqual(missing.count, 1)
        XCTAssertTrue(missing[0].isMissing)
        XCTAssertEqual(missing[0].name, "晴天")

        XCTAssertTrue(library.playlists.remove(trackID: reference, from: playlist.id))
        XCTAssertEqual(library.playlists.playlist(id: playlist.id)?.trackCount, 0)
        XCTAssertFalse(library.playlists.remove(trackID: reference, from: playlist.id))
    }

    func testTrackOutsideMediaRootIsNotAdded() throws {
        let root = makeMediaRoot(tag: "outside")
        let store = LocalPlaylistStore(
            fileURL: root.deletingLastPathComponent().appendingPathComponent("playlists.json"),
            root: root
        )
        store.load()
        let playlist = try XCTUnwrap(store.create(name: "歌单"))
        // 根外的文件 → 没有相对引用 → 不入歌单（避免存下无效绝对路径）。
        let outside = LocalTrack(
            id: "/tmp/outside.mp3",
            name: "外部",
            artist: "某人",
            album: "本机",
            url: URL(fileURLWithPath: "/tmp/outside.mp3"),
            fileSize: 1,
            modifiedAt: nil,
            songID: nil
        )
        XCTAssertFalse(store.add(track: outside, to: playlist.id))
        XCTAssertEqual(store.playlist(id: playlist.id)?.trackCount, 0)
    }

    func testMoveReordersTracks() throws {
        let root = makeMediaRoot(tag: "move")
        let store = LocalPlaylistStore(
            fileURL: root.deletingLastPathComponent().appendingPathComponent("playlists.json"),
            root: root
        )
        store.load()
        let playlist = try XCTUnwrap(store.create(name: "顺序"))
        let first = try makeTrack(in: root, name: "A")
        let second = try makeTrack(in: root, name: "B")
        store.add(tracks: [first, second], to: playlist.id)

        let firstRef = try XCTUnwrap(store.reference(for: first))
        let secondRef = try XCTUnwrap(store.reference(for: second))
        XCTAssertTrue(store.move(trackID: secondRef, in: playlist.id, offset: -1))
        let updated = try XCTUnwrap(store.playlist(id: playlist.id))
        XCTAssertEqual(updated.trackIDs, [secondRef, firstRef])
        XCTAssertEqual(updated.snapshots.map(\.name), ["B", "A"], "顺序调整后快照同步")
        XCTAssertFalse(store.move(trackID: secondRef, in: playlist.id, offset: -1), "已在首位不能继续上移")
    }

    func testRemoveAllTracksKeepsPlaylist() throws {
        let root = makeMediaRoot(tag: "clear")
        let store = LocalPlaylistStore(
            fileURL: root.deletingLastPathComponent().appendingPathComponent("playlists.json"),
            root: root
        )
        store.load()
        let playlist = try XCTUnwrap(store.create(name: "清空"))
        store.add(track: try makeTrack(in: root, name: "A"), to: playlist.id)
        XCTAssertTrue(store.removeAllTracks(from: playlist.id))
        XCTAssertEqual(store.playlist(id: playlist.id)?.trackCount, 0)
        XCTAssertNotNil(store.playlist(id: playlist.id), "清空只删曲目，歌单保留")
    }

    // MARK: - 健壮性

    func testCorruptedFileIsBackedUpAndReported() throws {
        let dir = makeFixtureDirectory(tag: "corrupt")
        let file = dir.appendingPathComponent("playlists.json")
        try Data("{ 这不是合法 JSON".utf8).write(to: file)

        let store = LocalPlaylistStore(fileURL: file, root: dir)
        store.load()
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertNotNil(store.loadIssue, "损坏要如实报告")

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(
            files.contains { $0.contains(".corrupt-") },
            "损坏文件要备份，不直接丢掉"
        )
    }
}
