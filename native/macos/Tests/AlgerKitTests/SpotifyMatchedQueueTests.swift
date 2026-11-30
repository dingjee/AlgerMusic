import AlgerKit
import Foundation
import XCTest

/// 已匹配队列回归：**重复曲目按原始行号定位**（点第二条从第二条开始，
/// 不跳回第一条）、本机文件消失的条目跳过。
final class SpotifyMatchedQueueTests: XCTestCase {
    private func track(_ uri: String, _ name: String) -> SpotifyImportedTrack {
        SpotifyImportedTrack(uri: uri, name: name, artistName: "Luna Vale", albumName: "Album", durationMs: 200_000)
    }

    private func playlist(_ tracks: [SpotifyImportedTrack]) -> SpotifyImportedPlaylist {
        SpotifyImportedPlaylist(
            id: "spotify:playlist:p1",
            name: "Mix",
            sourceFileName: "Playlist1.json",
            tracks: tracks,
            importedAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
    }

    private func neteaseMatch(_ key: String, id: Int64, name: String) -> SpotifyConfirmedMatch {
        SpotifyConfirmedMatch(
            spotifyKey: key,
            source: SpotifyConfirmedMatch.sourceNetease,
            song: SpotifyStoredSong(
                id: id,
                name: name,
                artistText: "Luna Vale",
                albumName: "Album",
                durationMs: 200_000
            ),
            localPath: nil,
            confirmedAt: Date(timeIntervalSince1970: 1)
        )
    }

    // MARK: - 重复曲目：按原始行号定位

    func testDuplicateTrackRowsMapToTheirOwnQueuePositions() throws {
        // 歌单里同一首歌出现两次（第 1 行与第 3 行），中间还有一首别的歌。
        let playlist = self.playlist([
            track("spotify:track:a", "Hook"),
            track("spotify:track:b", "Verse"),
            track("spotify:track:a", "Hook"),
        ])
        let matches = [
            "spotify:track:a": neteaseMatch("spotify:track:a", id: 11, name: "Hook"),
            "spotify:track:b": neteaseMatch("spotify:track:b", id: 22, name: "Verse"),
        ]

        let queue = SpotifyMatchedQueue.build(
            playlist: playlist,
            matches: matches,
            localTrack: { _ in nil }
        )

        XCTAssertEqual(queue.items.count, 3, "重复曲目各自占一个队列位置")
        XCTAssertEqual(queue.entries.map(\.trackIndex), [0, 1, 2])
        XCTAssertEqual(queue.entries.map(\.queueIndex), [0, 1, 2])
        XCTAssertEqual(
            queue.queueIndex(forTrackIndex: 2),
            2,
            "点第三条（重复的那一条）要从队列第三个位置开始，不能跳回第一条"
        )
        XCTAssertEqual(queue.queueIndex(forTrackIndex: 0), 0)
    }

    func testUnmatchedRowsDoNotShiftTheMapping() throws {
        let playlist = self.playlist([
            track("spotify:track:a", "Hook"),
            track("spotify:track:x", "Not matched"),
            track("spotify:track:b", "Verse"),
        ])
        let matches = [
            "spotify:track:a": neteaseMatch("spotify:track:a", id: 11, name: "Hook"),
            "spotify:track:b": neteaseMatch("spotify:track:b", id: 22, name: "Verse"),
        ]

        let queue = SpotifyMatchedQueue.build(
            playlist: playlist,
            matches: matches,
            localTrack: { _ in nil }
        )

        XCTAssertEqual(queue.items.count, 2)
        XCTAssertEqual(queue.queueIndex(forTrackIndex: 0), 0)
        XCTAssertEqual(queue.queueIndex(forTrackIndex: 2), 1, "未匹配的行不进队列，但已匹配行的位置仍要对得上")
        XCTAssertNil(queue.queueIndex(forTrackIndex: 1), "未匹配的行没有队列位置")
    }

    // MARK: - 本机文件消失：跳过，不留悬空队列项

    func testMissingLocalFileIsSkipped() throws {
        let playlist = self.playlist([
            track("spotify:track:a", "Local"),
            track("spotify:track:b", "Remote"),
        ])
        let localMatch = SpotifyConfirmedMatch(
            spotifyKey: "spotify:track:a",
            source: SpotifyConfirmedMatch.sourceLocal,
            song: SpotifyStoredSong(id: 0, name: "Local", artistText: "", albumName: "", durationMs: 0),
            localPath: "/gone/missing.mp3",
            confirmedAt: Date(timeIntervalSince1970: 1)
        )
        let matches = [
            "spotify:track:a": localMatch,
            "spotify:track:b": neteaseMatch("spotify:track:b", id: 22, name: "Verse"),
        ]

        // 解析器说文件不在了（返回 nil）→ 这条要被跳过。
        let queue = SpotifyMatchedQueue.build(
            playlist: playlist,
            matches: matches,
            localTrack: { _ in nil }
        )
        XCTAssertEqual(queue.items.count, 1, "本机文件消失的条目不进队列")
        XCTAssertNil(queue.queueIndex(forTrackIndex: 0))
        XCTAssertEqual(queue.queueIndex(forTrackIndex: 1), 0)
    }

    func testExistingLocalFileIsQueued() throws {
        let playlist = self.playlist([track("spotify:track:a", "Local")])
        let matches = [
            "spotify:track:a": SpotifyConfirmedMatch(
                spotifyKey: "spotify:track:a",
                source: SpotifyConfirmedMatch.sourceLocal,
                song: SpotifyStoredSong(id: 0, name: "Local", artistText: "", albumName: "", durationMs: 0),
                localPath: "/music/local.mp3",
                confirmedAt: Date(timeIntervalSince1970: 1)
            ),
        ]
        let queue = SpotifyMatchedQueue.build(
            playlist: playlist,
            matches: matches,
            localTrack: { path in
                TrackRecord(path: path, title: "Local")
            }
        )
        XCTAssertEqual(queue.items.count, 1)
        XCTAssertEqual(queue.queueIndex(forTrackIndex: 0), 0)
        XCTAssertEqual(queue.items.first?.id, "path:/music/local.mp3")
    }
}
