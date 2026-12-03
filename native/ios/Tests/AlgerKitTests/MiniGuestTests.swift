@testable import AlgerKit
import Foundation
import XCTest

final class MiniGuestTests: XCTestCase {
    func testGuestBridgeLeavesSavedCookieOnDisk() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let session = fixture.appendingPathComponent("session.json")
        let saved = Data(#"{"cookie":"MUSIC_U=fixture"}"#.utf8)
        try saved.write(to: session)

        let client = try FFIClient(sessionPath: session.path, guestOnline: false)
        let service = BridgeService(client: client)
        defer { client.shutdown() }
        let snapshot = try await service.sessionSnapshot()
        XCTAssertFalse(snapshot.loggedIn)
        XCTAssertFalse(snapshot.hasCookie)
        XCTAssertEqual(try Data(contentsOf: session), saved)
        do {
            _ = try await service.searchSongs(keywords: "offline")
            XCTFail("Offline guests must reject online search")
        } catch let FFIClientError.bridge(code, _) {
            XCTAssertEqual(code, "WiFiRequired")
        }

        client.shutdown()
        do {
            _ = try await service.sessionSnapshot()
            XCTFail("A replaced bridge must reject new calls")
        } catch FFIClientError.closed {
            XCTAssertEqual(client.pendingCount, 0)
        }

        let online = try FFIClient(sessionPath: session.path, guestOnline: true)
        defer { online.shutdown() }
        let onlineSnapshot = try await BridgeService(client: online).sessionSnapshot()
        XCTAssertFalse(onlineSnapshot.loggedIn)
        XCTAssertFalse(onlineSnapshot.hasCookie)
        XCTAssertNil(onlineSnapshot.account)
        XCTAssertEqual(try Data(contentsOf: session), saved)
    }

    @MainActor
    func testOfflineQueueUsesAllOnDiskAudioAndPreservesSelection() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent("Downloads")
        let nested = root.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let imports = ["First.mp3", "Folder/Second.M4A", "README.txt", ".hidden.mp3"]
        for name in imports {
            try Data([1, 2, 3]).write(to: root.appendingPathComponent(name))
        }
        _ = FileManager.default.createFile(atPath: root.appendingPathComponent("Empty.mp3").path, contents: nil)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Alias.mp3"),
                                                  withDestinationURL: root.appendingPathComponent("First.mp3"))

        let tracks = LocalMusicLibrary.scan(documentsDirectory: root, sharedFolders: []).owned
        XCTAssertEqual(tracks.map(\.lastPathComponent), ["First.mp3", "Second.M4A"])
        let items = tracks.map { url in
            PlayerController.QueueItem.local(
                RemoteSong(id: 0, name: url.lastPathComponent, artists: [],
                           album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0),
                url: url
            )
        }
        let player = PlayerController()
        player.prepareLocalQueue(items)
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertFalse(player.isPlaying)
        player.prepareLocalQueue(Array(items.reversed()))
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.nowPlaying?.title, "First.mp3")
        XCTAssertFalse(player.isPlaying)
    }

    func testCellularBridgeRejectsDownloadsAndAccountFeatures() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let client = try FFIClient(sessionPath: fixture.appendingPathComponent("session.json").path, miniNetwork: .cellular)
        defer { client.shutdown() }
        for method in ["dl.resolve", "dl.enqueue", "dl.retry", "net.personalFm", "net.lyric", "session.setCookie", "src.resolve",
                       "net.artistFollow", "net.artistSublist", "net.artistNewWorks"] {
            do {
                _ = try await client.call(method)
                XCTFail("Unexpected cellular access to \(method)")
            } catch let FFIClientError.bridge(code, _) {
                XCTAssertEqual(code, "WiFiRequired")
            }
        }
        let downloads = try await BridgeService(client: client).downloadTasks()
        XCTAssertTrue(downloads.isEmpty)
        XCTAssertEqual(client.networkBytes, 0)
    }

    func testCustomSourceCanBeAddedAndDisabled() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let sessionPath = fixture.appendingPathComponent("session.json").path
        let client = try FFIClient(sessionPath: sessionPath, miniNetwork: .wifi)
        defer { client.shutdown() }
        let service = BridgeService(client: client)
        let added = try await service.addCustomSource(CustomSourceEntry(
            id: "fixture", name: "Fixture", proto: "generic", baseUrl: "https://source.example/resolve",
            params: ["song": "{songId}"], responseUrlPath: "data.url"
        ))
        XCTAssertEqual(added.params, ["song": "{songId}"])
        try await service.setCustomSourceEnabled(id: added.id, enabled: false)
        client.shutdown()
        let reopened = try FFIClient(sessionPath: sessionPath, miniNetwork: .wifi)
        defer { reopened.shutdown() }
        let entries = try await BridgeService(client: reopened).customSources().sources
        XCTAssertEqual(entries.map(\.enabled), [false])
    }

    @MainActor
    func testTemporaryBatchReturnsToSelectedLocalTrack() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let localURL = fixture.appendingPathComponent("local.mp3")
        let remoteURL = fixture.appendingPathComponent("temporary.mp3")
        try Data([1, 2, 3]).write(to: localURL)
        try Data([1, 2, 3]).write(to: remoteURL)
        let player = PlayerController()
        func song(_ id: Int64, _ name: String) -> RemoteSong {
            RemoteSong(id: id, name: name, artists: [],
                       album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0)
        }
        player.prepareLocalQueue([.local(song(1, "Local"), url: localURL)])
        player.enqueueTemporary([song(2, "First"), song(3, "Second")]) { _ in
            PlayerController.TemporaryAudio(url: remoteURL, sourceLabel: "Fixture")
        }
        XCTAssertEqual(player.temporaryCount, 2)
        XCTAssertEqual(player.queue.count, 1)
        XCTAssertEqual(player.upcomingTracks(limit: 9).map(\.title), ["Second", "Local"])
        player.playNext()
        XCTAssertEqual(player.temporaryCount, 1)
        player.playNext()
        XCTAssertEqual(player.temporaryCount, 0)
        XCTAssertEqual(player.nowPlaying?.title, "Local")
        XCTAssertTrue(player.isPlaying)
    }

    @MainActor
    func testTemporaryPlaybackSkipsAShortAudioCandidate() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }

        func wave(seconds: UInt32) -> Data {
            let size = seconds * 16_000
            var data = Data("RIFF".utf8)
            func append<T: FixedWidthInteger>(_ number: T) {
                var littleEndian = number.littleEndian
                withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
            }
            append(36 + size)
            data.append(contentsOf: "WAVEfmt ".utf8)
            append(UInt32(16))
            append(UInt16(1))
            append(UInt16(1))
            append(UInt32(8_000))
            append(UInt32(16_000))
            append(UInt16(2))
            append(UInt16(16))
            data.append(contentsOf: "data".utf8)
            append(size)
            data.append(Data(count: Int(size)))
            return data
        }

        let short = fixture.appendingPathComponent("short.wav")
        let full = fixture.appendingPathComponent("full.wav")
        try wave(seconds: 2).write(to: short)
        try wave(seconds: 12).write(to: full)

        let player = PlayerController()
        let song = RemoteSong(id: 1, name: "Track", artists: [],
                              album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 12_000)
        player.enqueueTemporaryCandidates([song]) { _ in [
            .init(url: short, sourceLabel: "Short"), .init(url: full, sourceLabel: "Full"),
        ] }
        for _ in 0..<100 {
            if player.nowPlaying?.sourceLabel != nil { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(player.nowPlaying?.sourceLabel, "Full")
        player.stopRemotePlayback()
    }

    @MainActor
    func testShuffleVisitsEachLocalTrackBeforeStartingTheNextCycle() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let tracks = try (0..<4).map { index -> PlayerController.QueueItem in
            let url = fixture.appendingPathComponent("\(index).mp3")
            try Data([1, 2, 3]).write(to: url)
            return .local(RemoteSong(id: 0, name: "\(index)", artists: [],
                                     album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0), url: url)
        }
        let player = PlayerController()
        player.prepareLocalQueue(tracks)
        player.setOrder(.shuffled)
        var sequence = [try XCTUnwrap(player.currentIndex)]
        for _ in 0..<3 {
            let expected = player.upcomingTracks(limit: 9).first
            player.playNext()
            XCTAssertEqual(player.currentTrack, expected)
            sequence.append(try XCTUnwrap(player.currentIndex))
        }
        XCTAssertEqual(Set(sequence).count, tracks.count)
        let firstInNextCycle = player.upcomingTracks(limit: 9).first
        player.playNext()
        XCTAssertEqual(player.currentTrack, firstInNextCycle)
        XCTAssertNotEqual(player.currentIndex, sequence.last)
    }

    @MainActor
    func testUpcomingSequentialTracksStopAtNineAndWrapInPlaybackOrder() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let tracks = (0..<12).map { index in
            let song = RemoteSong(id: 0, name: String(index), artists: [],
                                  album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0)
            return PlayerController.QueueItem.local(song, url: fixture.appendingPathComponent("\(index).mp3"))
        }
        let player = PlayerController()
        player.prepareLocalQueue(tracks)
        player.play(at: 10)
        XCTAssertEqual(player.upcomingTracks(limit: 9).map(\.title), ["11", "0", "1", "2", "3", "4", "5", "6", "7"])
    }

    @MainActor
    func testLocalQueueRemovalSurvivesRescanAndPreservesCurrentTrackAndShuffle() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let tracks = try (0..<5).map { index -> PlayerController.QueueItem in
            let url = fixture.appendingPathComponent("\(index).mp3")
            try Data([1, 2, 3]).write(to: url)
            return .local(RemoteSong(id: 0, name: "\(index)", artists: [],
                                     album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0), url: url)
        }
        let player = PlayerController()
        player.prepareLocalQueue(tracks)
        player.play(at: 2)
        player.setOrder(.shuffled)
        let upcoming = player.upcomingEntries(limit: 9)
        let removed = try XCTUnwrap(upcoming.first)
        let removedPath = try XCTUnwrap(removed.item.localID)

        player.removeUpcoming(removed.id)
        player.prepareLocalQueue(tracks)
        XCTAssertTrue(FileManager.default.fileExists(atPath: removedPath))
        XCTAssertEqual(player.currentTrack, tracks[2])
        XCTAssertEqual(player.upcomingEntries(limit: 9).map(\.id), upcoming.dropFirst().map(\.id))

        player.removeUpcoming(.local(try XCTUnwrap(tracks[2].localID)))
        XCTAssertEqual(player.queue.count, 4)
        player.restoreLocalTrack(id: removedPath)
        player.prepareLocalQueue(tracks)
        XCTAssertTrue(player.queue.contains(removed.item))
        for _ in 0..<8 {
            player.playNext()
            let entries = player.upcomingEntries(limit: 9)
            XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        }
    }

    @MainActor
    func testTemporaryQueueCanRemoveOneOccurrenceWithoutInterruptingTheCurrentTrack() throws {
        let player = PlayerController()
        let song = RemoteSong(id: 1, name: "Same song", artists: [],
                              album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0)
        player.enqueueTemporary([song, song, song]) { _ in throw CancellationError() }
        let upcoming = player.upcomingEntries(limit: 9)
        XCTAssertEqual(Set(upcoming.map(\.id)).count, 2)
        let removed = try XCTUnwrap(upcoming.last)
        player.removeUpcoming(removed.id)
        player.removeUpcoming(removed.id)
        XCTAssertEqual(player.temporaryCount, 2)
        XCTAssertEqual(player.upcomingEntries(limit: 9).map(\.id), upcoming.dropLast().map(\.id))

        let becomesCurrent = try XCTUnwrap(player.upcomingEntries(limit: 9).first)
        player.playNext()
        player.removeUpcoming(becomesCurrent.id)
        XCTAssertEqual(player.temporaryCount, 1)
        player.stopRemotePlayback()
    }

    @MainActor
    func testRepeatedOnlineTapsKeepOneRequest() {
        let song = RemoteSong(id: 1, name: "Track", artists: [],
                              album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0)
        let player = PlayerController()
        XCTAssertTrue(player.enqueueTemporaryCandidates([song, song], deduplicate: true) { _ in
            throw CancellationError()
        })
        XCTAssertFalse(player.enqueueTemporaryCandidates([song], deduplicate: true) { _ in
            throw CancellationError()
        })
        XCTAssertEqual(player.onlinePlayback?.stage, .finding)
        XCTAssertEqual(player.temporaryCount, 1)
        player.stopRemotePlayback()
        XCTAssertNil(player.onlinePlayback)
    }

    @MainActor
    func testDeletingPlayingFileUpdatesQueueAndStopsThatTrack() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let files = try (1...2).map { id -> PlayerController.QueueItem in
            let url = fixture.appendingPathComponent("\(id).mp3")
            try Data([1]).write(to: url)
            let song = RemoteSong(id: Int64(id), name: "\(id)", artists: [],
                                  album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0)
            return .local(song, url: url)
        }
        let player = PlayerController()
        player.prepareLocalQueue(files)
        player.play(at: 0)
        player.removeDeletedLocalTrack(id: try XCTUnwrap(files[0].localID))
        XCTAssertEqual(player.queue, [files[1]])
        XCTAssertEqual(player.currentTrack, files[1])
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testDownloadDeletionRemovesAnOwnedFileAndRejectsExternalPaths() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let downloads = fixture.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let owned = downloads.appendingPathComponent("Owned.wav")
        let unrelated = fixture.appendingPathComponent("Unrelated.wav")
        let alias = downloads.appendingPathComponent("Alias.wav")
        try Data([1]).write(to: owned)
        try Data([2]).write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: unrelated)
        XCTAssertThrowsError(try DownloadStore.deleteOwnedFile(at: unrelated, in: downloads))
        XCTAssertThrowsError(try DownloadStore.deleteOwnedFile(at: alias, in: downloads))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        try DownloadStore.deleteOwnedFile(at: owned, in: downloads)
        try DownloadStore.deleteOwnedFile(at: owned, in: downloads)
        XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path))
    }

    private func makeFixture() throws -> URL {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("alger-mini-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        let project = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { root, _ in
            root.deletingLastPathComponent()
        }.resolvingSymlinksInPath()
        try Data(project.path.utf8).write(to: fixture.appendingPathComponent(".alger-project"))
        try Data(String(ProcessInfo.processInfo.processIdentifier).utf8)
            .write(to: fixture.appendingPathComponent(".alger-owner-pid"))
        return fixture
    }
}
