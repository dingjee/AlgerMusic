import AlgerKit
import Foundation
import XCTest

/// 导出文件读取回归：**多文件**、单个文件失败不中断整批、大小上限。
final class SpotifyFileReaderTests: XCTestCase {
    func testReadsMultipleFilesInOrder() throws {
        let workspace = try TempWorkspace("spotify-files")
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let first = try workspace.write("{\"playlists\":[]}", to: "Playlist1.json")
        let second = try workspace.write("{\"playlists\":[]}", to: "Playlist2.json")

        let result = SpotifyFileReader.read([first, second])
        XCTAssertEqual(result.files.map(\.name), ["Playlist1.json", "Playlist2.json"])
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testMissingFileIsReportedWithoutBreakingTheBatch() throws {
        let workspace = try TempWorkspace("spotify-files-missing")
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let good = try workspace.write("{\"playlists\":[]}", to: "Good.json")
        let missing = workspace.url("Gone.json")

        let result = SpotifyFileReader.read([missing, good])
        XCTAssertEqual(result.files.map(\.name), ["Good.json"], "坏文件不能中断整批")
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertTrue(result.issues[0].contains("Gone.json"))
    }

    func testOversizedFileIsSkippedWithExplanation() throws {
        let workspace = try TempWorkspace("spotify-files-big")
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let big = workspace.url("Big.json")
        try FileManager.default.createDirectory(
            at: big.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: 0x20, count: SpotifyFileReader.maxFileBytes + 1).write(to: big)

        let result = SpotifyFileReader.read([big])
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertTrue(result.issues[0].contains("Big.json"))
    }
}
