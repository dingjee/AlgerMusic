import AlgerKit
import Foundation
import XCTest

/// Spotify 导入存储回归（iOS 夹具移植）：**幂等导入**、**重启恢复**、
/// 匹配持久化、损坏文件兜底。
@MainActor
final class SpotifyImportStoreTests: XCTestCase {
    private var clock = SpotifyTestClock(start: Date(timeIntervalSince1970: 1_000_000))

    private func makeStore(tag: String) throws -> (store: SpotifyImportStore, file: URL) {
        let workspace = try TempWorkspace("spotify-\(tag)")
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.url("library/spotify-import.json")
        let store = SpotifyImportStore(fileURL: file, now: { self.clock.tick() })
        return (store, file)
    }

    private func track(
        _ uri: String,
        _ name: String,
        artist: String = "Luna Vale",
        album: String = "Album"
    ) -> SpotifyImportedTrack {
        SpotifyImportedTrack(uri: uri, name: name, artistName: artist, albumName: album, durationMs: 200_000)
    }

    private func playlist(
        id: String,
        name: String,
        tracks: [SpotifyImportedTrack],
        skipped: Int = 0
    ) -> SpotifyImportedPlaylist {
        SpotifyImportedPlaylist(
            id: id,
            name: name,
            sourceFileName: "Playlist1.json",
            tracks: tracks,
            skippedTrackCount: skipped,
            importedAt: clock.tick(),
            updatedAt: clock.tick()
        )
    }

    private func summary(
        playlists: [SpotifyImportedPlaylist] = [],
        artists: [SpotifyImportedArtist] = []
    ) -> SpotifyImportSummary {
        SpotifyImportSummary(playlists: playlists, artists: artists)
    }

    // MARK: - 首次导入 + 重启恢复

    func testImportThenReloadRestoresEverything() throws {
        let (store, file) = try makeStore(tag: "reload")
        let result = store.apply(summary(
            playlists: [playlist(id: "spotify:playlist:p1", name: "Mix", tracks: [
                track("spotify:track:t1", "One"),
                track("spotify:track:t2", "Two"),
            ], skipped: 2)],
            artists: [
                SpotifyImportedArtist(id: "spotify:artist:a1", uri: "spotify:artist:a1", name: "Alpha", importedAt: clock.tick()),
                SpotifyImportedArtist(id: "spotify:artist:a2", uri: "spotify:artist:a2", name: "", importedAt: clock.tick()),
            ]
        ))
        XCTAssertEqual(result.counts.newPlaylists, 1)
        XCTAssertEqual(result.counts.newArtists, 2)
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "导入要立即落盘")

        // 模拟重启：新实例读盘。
        let reloaded = SpotifyImportStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.playlists.count, 1)
        XCTAssertEqual(reloaded.playlists.first?.tracks.map(\.name), ["One", "Two"], "重启后仍保持原曲序")
        XCTAssertEqual(reloaded.playlists.first?.skippedTrackCount, 2)
        XCTAssertEqual(reloaded.artists.count, 2)
        XCTAssertEqual(reloaded.artists.last?.isURLOnly, true)
        XCTAssertNil(reloaded.loadIssue)
    }

    // MARK: - 幂等（重复导入同一份）

    func testRepeatedImportIsIdempotent() throws {
        let (store, file) = try makeStore(tag: "idempotent")
        let batch = summary(playlists: [playlist(id: "spotify:playlist:p1", name: "Mix", tracks: [
            track("spotify:track:t1", "One"),
            track("spotify:track:t2", "Two"),
            track("spotify:track:t3", "Three"),
        ])])
        XCTAssertEqual(store.apply(batch).counts.totalChanged, 1, "一首新歌单 = 一次变更")

        // 同一份导出再导一次：内容一致 → 什么都不变。
        let second = store.apply(batch)
        XCTAssertEqual(second.counts.newPlaylists, 0)
        XCTAssertEqual(second.counts.updatedPlaylists, 0)
        XCTAssertEqual(second.counts.unchangedPlaylists, 1)
        XCTAssertEqual(second.counts.totalChanged, 0)
        XCTAssertTrue(second.succeeded)

        let reloaded = SpotifyImportStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.playlists.count, 1, "重复导入不得产生重复歌单")
        XCTAssertEqual(reloaded.playlists.first?.tracks.count, 3, "曲目不得重复")
    }

    // MARK: - 内容有变的再导入（更新自己的歌单）

    func testChangedContentUpdatesExistingPlaylistKeepingImportDate() throws {
        let (store, _) = try makeStore(tag: "update")
        let first = playlist(id: "spotify:playlist:p1", name: "Mix", tracks: [track("spotify:track:t1", "One")])
        store.apply(summary(playlists: [first]))
        // 存储在首次导入时打自己的时间戳；更新路径必须 **保留这个时间**。
        let storedPlaylist = try XCTUnwrap(store.playlists.first)
        let originalImportedAt = storedPlaylist.importedAt

        clock.advance(seconds: 100)
        let updated = SpotifyImportedPlaylist(
            id: "spotify:playlist:p1",
            name: "Mix",
            sourceFileName: "Playlist2.json",
            tracks: [track("spotify:track:t1", "One"), track("spotify:track:t2", "Two")],
            skippedTrackCount: 0,
            importedAt: originalImportedAt,
            updatedAt: clock.tick()
        )
        let outcome = store.apply(summary(playlists: [updated]))
        XCTAssertEqual(outcome.counts.updatedPlaylists, 1)
        XCTAssertEqual(store.playlists.first?.tracks.count, 2)
        XCTAssertEqual(store.playlists.first?.importedAt, originalImportedAt, "importedAt 保留首次导入时间")
        XCTAssertGreaterThan(store.playlists.first?.updatedAt ?? .distantPast, originalImportedAt)
    }

    // MARK: - 匹配（确认 / 清除 / 重启恢复）

    func testConfirmedMatchPersistsAcrossReload() throws {
        let (store, file) = try makeStore(tag: "match")
        store.apply(summary(playlists: [playlist(id: "p", name: "Mix", tracks: [track("spotify:track:t1", "One")])]))
        let key = try XCTUnwrap(store.playlists.first?.tracks.first?.matchKey)
        XCTAssertEqual(key, "spotify:track:t1")

        let song = RemoteSong(
            id: 12345,
            name: "One",
            artists: [RemoteArtist(id: 0, name: "Luna Vale")],
            album: RemoteAlbum(id: 0, name: "Album", picUrl: ""),
            durationMs: 200_000
        )
        store.confirmMatch(key: key, song: song)
        XCTAssertEqual(store.match(for: key)?.isNetease, true)
        XCTAssertEqual(store.match(for: key)?.song.id, 12345)

        let reloaded = SpotifyImportStore(fileURL: file)
        reloaded.load()
        let restored = try XCTUnwrap(reloaded.match(for: key), "匹配要跨重启恢复")
        XCTAssertEqual(restored.song.id, 12345)
        let remote = restored.song.remoteSong
        XCTAssertEqual(remote.id, 12345)
        XCTAssertEqual(remote.name, "One")
        XCTAssertEqual(remote.artistText, "Luna Vale")

        reloaded.clearMatch(key: key)
        XCTAssertNil(reloaded.match(for: key))
        let reloadedAgain = SpotifyImportStore(fileURL: file)
        reloadedAgain.load()
        XCTAssertNil(reloadedAgain.match(for: key), "清除也要落盘")
    }

    func testLocalMatchStoresAbsolutePath() throws {
        let (store, file) = try makeStore(tag: "localmatch")
        store.apply(summary(playlists: [playlist(id: "p", name: "Mix", tracks: [track("", "One")])]))
        let key = try XCTUnwrap(store.playlists.first?.tracks.first?.matchKey)
        let path = "/Users/test/Music/AlgerMusic/One.mp3"
        let local = TrackRecord(
            path: path,
            neteaseId: 77,
            title: "One",
            artist: "Luna Vale",
            album: "Album",
            durationMs: 200_000
        )
        store.confirmMatch(key: key, track: local)
        XCTAssertTrue(store.match(for: key)?.isLocal ?? false)
        XCTAssertEqual(store.match(for: key)?.localPath, path)

        let reloaded = SpotifyImportStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.match(for: key)?.localPath, path, "本机匹配存绝对路径")
        XCTAssertEqual(reloaded.match(for: key)?.song.id, 77)
    }

    func testMatchedCountReflectsSharedKeysAcrossPlaylists() throws {
        let (store, _) = try makeStore(tag: "matchedcount")
        let shared = track("spotify:track:shared", "Same Song")
        store.apply(summary(playlists: [
            playlist(id: "spotify:playlist:1", name: "One", tracks: [shared, track("spotify:track:x", "X")]),
            playlist(id: "spotify:playlist:2", name: "Two", tracks: [shared]),
        ]))
        store.confirmMatch(key: "spotify:track:shared", song: RemoteSong(
            id: 1, name: "Same Song", artists: [], album: RemoteAlbum(id: 0, name: "", picUrl: ""), durationMs: 0
        ))
        let one = try XCTUnwrap(store.playlists.first { $0.id == "spotify:playlist:1" })
        let two = try XCTUnwrap(store.playlists.first { $0.id == "spotify:playlist:2" })
        XCTAssertEqual(store.matchedCount(of: one), 1)
        XCTAssertEqual(store.matchedCount(of: two), 1, "同一 Spotify 曲目跨歌单共享匹配")
    }

    // MARK: - 删除与排序

    func testRemovePlaylistAndArtistPersists() throws {
        let (store, file) = try makeStore(tag: "remove")
        store.apply(summary(
            playlists: [
                playlist(id: "spotify:playlist:1", name: "One", tracks: []),
                playlist(id: "spotify:playlist:2", name: "Two", tracks: []),
            ],
            artists: [SpotifyImportedArtist(id: "spotify:artist:1", uri: "spotify:artist:1", name: "A", importedAt: clock.tick())]
        ))
        store.removePlaylist(id: "spotify:playlist:1")
        store.removeArtist(id: "spotify:artist:1")
        let reloaded = SpotifyImportStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.playlists.map(\.name), ["Two"])
        XCTAssertTrue(reloaded.artists.isEmpty)
    }

    func testPlaylistsOrderNewestUpdateFirst() throws {
        let (store, _) = try makeStore(tag: "ordering")
        let old = SpotifyImportedPlaylist(
            id: "spotify:playlist:old", name: "Old", sourceFileName: "a.json",
            tracks: [], importedAt: clock.tick(), updatedAt: clock.tick()
        )
        store.apply(summary(playlists: [old]))
        clock.advance(seconds: 50)
        let newer = SpotifyImportedPlaylist(
            id: "spotify:playlist:new", name: "New", sourceFileName: "b.json",
            tracks: [], importedAt: clock.tick(), updatedAt: clock.tick()
        )
        store.apply(summary(playlists: [newer]))
        XCTAssertEqual(store.playlists.map(\.name), ["New", "Old"], "最近更新的在前")
    }

    // MARK: - 艺人名字升级（URI-only → 带名字）

    func testArtistNameUpgradeFromLaterImport() throws {
        let (store, file) = try makeStore(tag: "upgrade")
        store.apply(summary(artists: [
            SpotifyImportedArtist(id: "spotify:artist:1", uri: "spotify:artist:1", name: "", importedAt: clock.tick()),
        ]))
        let outcome = store.apply(summary(artists: [
            SpotifyImportedArtist(id: "spotify:artist:1", uri: "spotify:artist:1", name: "Now Named", importedAt: clock.tick()),
        ]))
        XCTAssertEqual(outcome.counts.newArtists, 0)
        XCTAssertEqual(outcome.counts.updatedArtists, 1, "补名字算一次变更（要落盘）")
        XCTAssertEqual(outcome.counts.unchangedArtists, 0)
        XCTAssertEqual(store.artists.first?.name, "Now Named", "补名字但不产生重复条目")

        let reloaded = SpotifyImportStore(fileURL: file)
        reloaded.load()
        XCTAssertEqual(reloaded.artists.first?.name, "Now Named")
    }

    // MARK: - 损坏文件兜底

    func testCorruptedFileIsBackedUpAndLibraryStartsEmpty() throws {
        let (store, file) = try makeStore(tag: "corrupt")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not json at all".utf8).write(to: file)
        store.load()
        XCTAssertNotNil(store.loadIssue, "损坏文件要给出可读问题")
        XCTAssertTrue(store.playlists.isEmpty)
        let backups = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            atPath: file.deletingLastPathComponent().path
        ).filter { $0.contains("corrupt") })
        XCTAssertEqual(backups.count, 1, "原文件要备份，不直接丢弃")
    }

    // MARK: - 落盘位置（隔离路径）

    func testDefaultFileURLStaysInsideDataRoot() {
        let url = SpotifyImportStore.defaultFileURL()
        XCTAssertEqual(url.lastPathComponent, "spotify-import.json")
        XCTAssertTrue(
            url.path.hasPrefix(AppPaths.appSupportDir.path),
            "导入文件必须落在当前数据根目录内（隔离运行不写用户真实 profile）"
        )
    }

    // MARK: - 写盘失败：事务回滚（不留未落盘的内存变动）

    /// 造一个 **写不进去** 的导入库路径（父路径是一个普通文件 → 建不了目录）。
    private func makeUnwritableStore(tag: String) throws -> (store: SpotifyImportStore, workspace: TempWorkspace) {
        let workspace = try TempWorkspace("spotify-\(tag)")
        let blocker = workspace.url("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let store = SpotifyImportStore(
            fileURL: blocker.appendingPathComponent("spotify-import.json", isDirectory: false),
            now: { self.clock.tick() }
        )
        return (store, workspace)
    }

    func testFailedWriteRollsBackImportAndKeepsError() throws {
        let (store, workspace) = try makeUnwritableStore(tag: "rollback-import")
        defer { try? FileManager.default.removeItem(at: workspace.root) }

        let result = store.apply(summary(playlists: [
            playlist(id: "spotify:playlist:p1", name: "Mix", tracks: [track("spotify:track:t1", "One")]),
        ]))

        XCTAssertFalse(result.succeeded, "写盘失败不能算成功")
        XCTAssertNotNil(result.write.message, "失败要有具体原因")
        XCTAssertNotNil(store.saveIssue, "保存问题要留得住（界面优先显示它）")
        XCTAssertTrue(store.playlists.isEmpty, "写盘失败必须回滚：内存不留未落盘的歌单")
        XCTAssertTrue(store.artists.isEmpty)
    }

    func testFailedWriteRollsBackConfirmedMatch() throws {
        let (store, workspace) = try makeUnwritableStore(tag: "rollback-match")
        defer { try? FileManager.default.removeItem(at: workspace.root) }

        let write = store.confirmMatch(key: "spotify:track:t1", song: RemoteSong(
            id: 42,
            name: "One",
            artists: [RemoteArtist(id: 0, name: "Luna Vale")],
            album: RemoteAlbum(id: 0, name: "Album", picUrl: ""),
            durationMs: 200_000
        ))
        XCTAssertFalse(write.succeeded)
        XCTAssertNil(store.match(for: "spotify:track:t1"), "写盘失败必须回滚：不能显示成已匹配")
    }

    func testFailedWriteKeepsPlaylistOnDelete() throws {
        let workspace = try TempWorkspace("spotify-rollback-delete")
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let directory = workspace.url("library")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = SpotifyImportStore(
            fileURL: directory.appendingPathComponent("spotify-import.json", isDirectory: false)
        )
        // 先正常落盘一个歌单。
        let applied = store.apply(summary(playlists: [
            playlist(id: "spotify:playlist:p1", name: "Mix", tracks: []),
        ]))
        XCTAssertTrue(applied.succeeded)
        XCTAssertEqual(store.playlists.count, 1)

        // 把目录改成只读 → 之后的写盘必然失败（原子写要在同目录建临时文件）。
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: directory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        }
        try XCTSkipUnless(
            !FileManager.default.isWritableFile(atPath: directory.path),
            "当前进程可以无视目录权限（root），跳过只读目录用例"
        )

        let write = store.removePlaylist(id: "spotify:playlist:p1")
        XCTAssertFalse(write.succeeded, "写盘失败不能算删除成功")
        XCTAssertEqual(store.playlists.count, 1, "写盘失败必须回滚：歌单仍在列表里")
        XCTAssertNotNil(store.saveIssue, "保存问题要留得住（界面优先显示它）")
    }
}

/// 非隔离的步进时钟（只被测试与 store 的注入闭包同步调用）。
private final class SpotifyTestClock {
    private var current: Date

    init(start: Date) {
        self.current = start
    }

    func tick() -> Date {
        current = current.addingTimeInterval(1)
        return current
    }

    func advance(seconds: TimeInterval) {
        current = current.addingTimeInterval(seconds)
    }
}
