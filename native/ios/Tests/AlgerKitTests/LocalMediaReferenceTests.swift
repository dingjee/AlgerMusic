import AlgerKit
import Foundation
import XCTest

/// 媒体根相对引用回归（阶段 3 集成验收）：
///
/// **沙盒容器路径会变**（升级 / 恢复 / 迁移到新设备）。持久化里若存绝对路径，
/// 歌单映射与导入元信息会整片失效。所以：
/// - 持久化只存 **媒体根相对路径**；
/// - 查找 **限定在媒体根内**（越界一律拒绝）；
/// - 旧数据（绝对路径）读盘时 **迁移**。
@MainActor
final class LocalMediaReferenceTests: XCTestCase {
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

    // MARK: - 引用本身

    func testRelativeReferenceRoundTrip() {
        let root = URL(fileURLWithPath: "/tmp/容器A/Documents/Downloads")
        let reference = LocalMediaReference(root: root)
        let file = root.appendingPathComponent("叶惠美/晴天.mp3")

        XCTAssertEqual(reference.reference(for: file), "叶惠美/晴天.mp3")
        XCTAssertEqual(
            reference.url(for: "叶惠美/晴天.mp3")?.standardizedFileURL.path,
            file.standardizedFileURL.path
        )
    }

    func testReferenceIsRejectedOutsideMediaRoot() {
        let root = URL(fileURLWithPath: "/tmp/容器A/Documents/Downloads")
        let reference = LocalMediaReference(root: root)
        XCTAssertNil(reference.reference(for: URL(fileURLWithPath: "/tmp/容器A/Documents/其他/x.mp3")))
        XCTAssertNil(reference.reference(for: URL(fileURLWithPath: "/tmp/别的/x.mp3")))
    }

    func testLookupRejectsEscapingAndAbsolutePaths() {
        let root = URL(fileURLWithPath: "/tmp/容器A/Documents/Downloads")
        let reference = LocalMediaReference(root: root)
        XCTAssertNil(reference.url(for: "../逃出容器.mp3"), "越界引用必须拒绝")
        XCTAssertNil(reference.url(for: "叶惠美/../../逃出容器.mp3"), "越界引用必须拒绝")
        XCTAssertNil(reference.url(for: "/etc/passwd"), "绝对路径必须拒绝")
        XCTAssertNil(reference.url(for: ""), "空引用必须拒绝")
        XCTAssertNotNil(reference.url(for: "叶惠美/晴天.mp3"))
    }

    func testStoredLegacyAbsolutePathMigrates() {
        let root = URL(fileURLWithPath: "/tmp/容器A/Documents/Downloads")
        let reference = LocalMediaReference(root: root)
        XCTAssertEqual(
            reference.normalizedStoredReference("/tmp/容器A/Documents/Downloads/晴天.mp3"),
            "晴天.mp3"
        )
        XCTAssertNil(
            reference.normalizedStoredReference("/tmp/容器A/Documents/其他/晴天.mp3"),
            "根外的旧路径迁移不了"
        )
        XCTAssertNil(reference.normalizedStoredReference("../逃出容器.mp3"))
    }

    // MARK: - 换根路径后的命中（核心回归）

    func testPlaylistsAndImportMetadataSurviveMediaRootChange() async throws {
        let dir = makeFixtureDirectory(tag: "root-change")
        // 两个「容器」：同样的相对结构，根路径不同。
        let rootA = dir.appendingPathComponent("容器A/Documents/Downloads", isDirectory: true)
        let rootB = dir.appendingPathComponent("容器B/Documents/Downloads", isDirectory: true)
        let fileA = rootA.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: fileA)

        let playlistFile = dir.appendingPathComponent("playlists.json")
        let indexFile = dir.appendingPathComponent("imports.json")

        // 旧容器：建歌单 + 记导入。
        let storeA = LocalLibraryStore(
            directory: rootA,
            playlistFile: playlistFile,
            importIndexFile: indexFile
        )
        await storeA.rescan()
        let trackA = try XCTUnwrap(storeA.tracks.first)
        let playlist = try XCTUnwrap(storeA.playlists.create(name: "常听"))
        XCTAssertTrue(storeA.playlists.add(track: trackA, to: playlist.id))
        XCTAssertTrue(storeA.recordImport(LocalImportedFile(
            url: fileA,
            name: "晴天",
            artist: "周杰伦",
            album: "叶惠美",
            fileSize: 5,
            sourceName: "晴天.mp3",
            isCopied: true
        )))

        // 持久化文件里 **不能有绝对路径**。
        let rawPlaylist = try String(contentsOf: playlistFile, encoding: .utf8)
        XCTAssertFalse(rawPlaylist.contains(rootA.path), "歌单落盘不能含容器绝对路径")
        XCTAssertTrue(rawPlaylist.contains("周杰伦 - 晴天.mp3"), "歌单落盘用相对路径")
        let rawIndex = try String(contentsOf: indexFile, encoding: .utf8)
        XCTAssertFalse(rawIndex.contains(rootA.path), "导入索引落盘不能含容器绝对路径")

        // 容器路径变了：同一批文件搬到新根。
        try FileManager.default.createDirectory(
            at: rootB.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: rootA, to: rootB)

        // 新容器根：歌单映射与导入元信息 **仍然命中**。
        let storeB = LocalLibraryStore(
            directory: rootB,
            playlistFile: playlistFile,
            importIndexFile: indexFile
        )
        await storeB.rescan()
        let trackB = try XCTUnwrap(storeB.tracks.first)
        XCTAssertEqual(trackB.name, "晴天")
        XCTAssertEqual(trackB.album, "叶惠美", "导入元信息按相对引用仍命中")
        XCTAssertEqual(trackB.artist, "周杰伦")

        let playlistB = try XCTUnwrap(storeB.playlists.playlist(named: "常听"))
        let entries = storeB.playlists.entries(of: playlistB, library: storeB)
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].isMissing, "换根路径后歌单条目仍指向新根下的文件")
        XCTAssertEqual(entries[0].track?.id, trackB.id)
        XCTAssertEqual(entries[0].name, "晴天")
    }

    func testLegacyAbsolutePlaylistDataIsMigratedOnLoad() async throws {
        let dir = makeFixtureDirectory(tag: "legacy")
        let root = dir.appendingPathComponent("Downloads", isDirectory: true)
        let file = root.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: file)

        // 旧版本写的是绝对路径。
        let playlistFile = dir.appendingPathComponent("playlists.json")
        let legacy = """
        {
          "version": 1,
          "playlists": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "name": "旧歌单",
              "createdAt": "2026-01-01T00:00:00Z",
              "updatedAt": "2026-01-01T00:00:00Z",
              "trackIDs": ["\(file.standardizedFileURL.path)"],
              "snapshots": [
                {"id": "\(file.standardizedFileURL.path)", "name": "晴天", "artist": "周杰伦", "album": "本机"}
              ]
            }
          ]
        }
        """
        try Data(legacy.utf8).write(to: playlistFile)

        let store = LocalLibraryStore(
            directory: root,
            playlistFile: playlistFile,
            importIndexFile: dir.appendingPathComponent("imports.json")
        )
        await store.rescan()
        let playlist = try XCTUnwrap(store.playlists.playlist(named: "旧歌单"))
        XCTAssertEqual(playlist.trackIDs, ["周杰伦 - 晴天.mp3"], "旧绝对路径要迁移成相对路径")

        // 迁移后仍然命中文件。
        let entries = store.playlists.entries(of: playlist, library: store)
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].isMissing)

        // 迁移结果已回写（文件里不再有绝对路径）。
        let raw = try String(contentsOf: playlistFile, encoding: .utf8)
        XCTAssertFalse(raw.contains(root.path), "迁移后落盘只剩相对路径")
    }
}
