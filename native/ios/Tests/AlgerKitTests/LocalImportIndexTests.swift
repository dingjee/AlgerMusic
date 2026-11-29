import AlgerKit
import Foundation
import XCTest

/// 导入记录回归：导入后的 **展示元数据** 要落盘并进曲库（专辑 / 艺人不再退化）。
@MainActor
final class LocalImportIndexTests: XCTestCase {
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

    func testRecordPersistsAndMergesIntoLibrary() async throws {
        let dir = makeFixtureDirectory(tag: "index")
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        let file = library.appendingPathComponent("未知 - 名字.mp3")
        try write(to: file)

        let indexFile = dir.appendingPathComponent("imports.json")
        let store = LocalLibraryStore(directory: library, importIndexFile: indexFile)
        store.recordImport(LocalImportedFile(
            url: file,
            name: "晴天",
            artist: "周杰伦",
            album: "叶惠美",
            fileSize: 5,
            sourceName: "晴天.mp3",
            isCopied: true
        ))
        await store.rescan()

        let track = try XCTUnwrap(store.tracks.first)
        XCTAssertEqual(track.name, "晴天", "导入记录的歌名优先于文件名解析")
        XCTAssertEqual(track.artist, "周杰伦")
        XCTAssertEqual(track.album, "叶惠美")
        XCTAssertEqual(store.albums.map(\.name), ["叶惠美"], "导入的文件有自己的专辑")

        // 重启后仍在（新 store 读同一个索引文件）。
        let reopened = LocalLibraryStore(directory: library, importIndexFile: indexFile)
        await reopened.rescan()
        let reloaded = try XCTUnwrap(reopened.tracks.first)
        XCTAssertEqual(reloaded.album, "叶惠美")
    }

    func testCorruptedIndexIsBackedUp() throws {
        let dir = makeFixtureDirectory(tag: "index-corrupt")
        let file = dir.appendingPathComponent("imports.json")
        try Data("不是 JSON".utf8).write(to: file)

        let index = LocalImportIndex(fileURL: file, root: dir)
        index.load()
        XCTAssertTrue(index.all.isEmpty)
        XCTAssertNotNil(index.loadIssue)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(files.contains { $0.contains(".corrupt-") }, "损坏文件要备份")
    }
}
