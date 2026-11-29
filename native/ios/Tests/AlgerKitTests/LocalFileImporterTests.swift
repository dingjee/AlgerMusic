import AlgerKit
import Foundation
import XCTest

/// 音频导入回归（阶段 3 本地管理）：**重名安全、不中途误报成功、稳定引用**。
@MainActor
final class LocalFileImporterTests: XCTestCase {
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

    // MARK: - 正常导入

    func testImportCopiesIntoLibraryFollowingNamingConvention() async throws {
        let dir = makeFixtureDirectory(tag: "import")
        let source = dir.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: source)
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        let importer = LocalFileImporter(libraryDirectory: library)
        let result = try await importer.importFile(at: source)

        XCTAssertTrue(result.isCopied)
        XCTAssertEqual(result.name, "晴天")
        XCTAssertEqual(result.artist, "周杰伦")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path), "导入后文件要真的在曲库里")
        XCTAssertTrue(
            result.url.deletingLastPathComponent().path.hasPrefix(library.path),
            "落位必须在曲库目录内（稳定引用）"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "源文件不被删")
    }

    func testImportKeepsOldDownloadsOnNameConflict() async throws {
        let dir = makeFixtureDirectory(tag: "conflict")
        let source = dir.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: source)
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        // 旧下载文件同名，必须原样保留。
        let existing = library.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write("old-download", to: existing)

        let importer = LocalFileImporter(libraryDirectory: library)
        let result = try await importer.importFile(at: source)

        XCTAssertNotEqual(result.url.lastPathComponent, existing.lastPathComponent, "重名要换名")
        XCTAssertEqual(result.url.lastPathComponent, "周杰伦 - 晴天 (1).mp3")
        let oldContent = try String(contentsOf: existing, encoding: .utf8)
        XCTAssertEqual(oldContent, "old-download", "旧下载文件不能被覆盖")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.url.path))
    }

    func testImportOfFileAlreadyInLibraryDoesNotCopy() async throws {
        let dir = makeFixtureDirectory(tag: "already")
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        let existing = library.appendingPathComponent("周杰伦 - 晴天.mp3")
        try write(to: existing)

        let importer = LocalFileImporter(libraryDirectory: library)
        let result = try await importer.importFile(at: existing)

        XCTAssertFalse(result.isCopied, "已经在曲库里的文件不重复复制")
        XCTAssertEqual(result.url.standardizedFileURL.path, existing.standardizedFileURL.path)
        let contents = try FileManager.default.contentsOfDirectory(atPath: library.path)
        XCTAssertEqual(contents.count, 1, "不该多出副本")
    }

    func testBatchImportReportsPerFileOutcome() async throws {
        let dir = makeFixtureDirectory(tag: "batch")
        let good = dir.appendingPathComponent("A - 歌一.mp3")
        try write(to: good)
        let bad = dir.appendingPathComponent("笔记.txt")
        try write("text", to: bad)
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        let importer = LocalFileImporter(libraryDirectory: library)
        let summary = await importer.importFiles([good, bad])

        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.failureCount, 1)
        XCTAssertFalse(summary.isSuccess, "有失败就不能报「全部成功」")
        XCTAssertTrue(summary.summaryText.contains("failed"), "总结文案要如实说明有失败")
    }

    // MARK: - 失败路径

    func testUnsupportedTypeFailsWithoutTouchingLibrary() async throws {
        let dir = makeFixtureDirectory(tag: "bad-type")
        let source = dir.appendingPathComponent("笔记.txt")
        try write("text", to: source)
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        let importer = LocalFileImporter(libraryDirectory: library)
        do {
            _ = try await importer.importFile(at: source)
            XCTFail("非音频文件必须失败")
        } catch let error as LocalImportError {
            guard case .unsupportedType = error else {
                return XCTFail("错误类型不对：\(error)")
            }
        }
        let contents = try FileManager.default.contentsOfDirectory(atPath: library.path)
        XCTAssertTrue(contents.isEmpty, "失败不能留下任何文件")
    }

    func testMissingSourceFails() async throws {
        let dir = makeFixtureDirectory(tag: "missing")
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        let importer = LocalFileImporter(libraryDirectory: library)
        let missing = dir.appendingPathComponent("不存在.mp3")
        do {
            _ = try await importer.importFile(at: missing)
            XCTFail("不存在的源文件必须失败")
        } catch let error as LocalImportError {
            guard case .unreadableSource = error else {
                return XCTFail("错误类型不对：\(error)")
            }
        }
    }

    func testFailedImportLeavesNoTemporaryFiles() async throws {
        let dir = makeFixtureDirectory(tag: "temp")
        let source = dir.appendingPathComponent("歌.mp3")
        try write(to: source)
        // 源文件不可读 → 复制必然失败（半截文件必须被清理）。
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        }
        let library = dir.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)

        let importer = LocalFileImporter(libraryDirectory: library)
        do {
            _ = try await importer.importFile(at: source)
            XCTFail("不可读的源文件必须失败，不能报成功")
        } catch {
            // 预期失败（权限错误）。
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: library.path)
        XCTAssertTrue(
            leftovers.isEmpty,
            "失败后不能留下临时文件或半截文件：\(leftovers)"
        )
    }

    // MARK: - 命名规则

    func testFilenameAndUniquePathMatchDownloadConvention() {
        XCTAssertEqual(LocalFileImporter.filename(artist: "周杰伦", name: "晴天", ext: "mp3"), "周杰伦 - 晴天.mp3")
        XCTAssertEqual(LocalFileImporter.filename(artist: "", name: "晴天", ext: "mp3"), "晴天.mp3")
        XCTAssertEqual(LocalFileImporter.sanitize("a/b:c*d?e\"f<g>h|i"), "a_b_c_d_e_f_g_h_i")
        XCTAssertEqual(LocalFileImporter.splitFilename("a.b.mp3").stem, "a.b")
        XCTAssertEqual(LocalFileImporter.splitFilename("a.b.mp3").ext, "mp3")
        XCTAssertEqual(LocalFileImporter.splitFilename("noext").ext, "")
    }
}
