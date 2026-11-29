import AlgerKit
import Foundation
import XCTest

/// 「加入本地歌单」回归：
///
/// - **去重**：同一首歌 + 同一个歌单只留一条待办，歌单里也只入一次；
/// - **重启**：待办持久化，新实例读盘后目标仍在；
/// - **一曲多目标**：同一首歌可以进多个歌单（各自一条待办）；
/// - **下载失败**：入队失败 → 待办保留（可重试），歌单不被写坏；
/// - **已删除的歌单**：待办作废，**绝不重建歌单**；
/// - **文件已就位**：直接入单，**不触发下载**；
/// - **已经在下载**：只追加目标，**不重复下载**；
/// - **断网**：目标照样持久化，并登记待联网任务。
@MainActor
final class PlaylistAddCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AlgerKitTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // ios
            .deletingLastPathComponent()   // native
            .deletingLastPathComponent()   // 仓库根
            .appendingPathComponent(".artifacts/oc-ios/playlist-add-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        root = dir
    }

    // MARK: - 夹具

    /// 调用记录（引用类型：闭包在之后才被调用）。
    private final class Recorder {
        /// 入队调用（歌曲 id + 目标歌单 id）。
        var enqueued: [(songID: Int64, targets: [String])] = []
        /// 断网时登记的待联网任务。
        var pending: [Int64] = []
    }

    private func makeMediaRoot() -> URL {
        let dir = root.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePlaylists(mediaRoot: URL) -> LocalPlaylistStore {
        LocalPlaylistStore(
            fileURL: root.appendingPathComponent("playlists.json"),
            root: mediaRoot
        )
    }

    private func makeIntents() -> PlaylistAddIntentStore {
        PlaylistAddIntentStore(fileURL: root.appendingPathComponent("playlist-add-intents.json"))
    }

    private func makeSong(id: Int64 = 42) -> RemoteSong {
        RemoteSong(
            id: id,
            name: "晴天",
            artists: [RemoteArtist(id: 1, name: "周杰伦")],
            album: RemoteAlbum(id: 2, name: "叶惠美", picUrl: ""),
            durationMs: 240_000
        )
    }

    /// 在媒体根里造一个真实音频文件（并返回对应曲目）。
    private func makeLocalTrack(mediaRoot: URL, songID: Int64) -> LocalTrack {
        let dir = mediaRoot.appendingPathComponent("叶惠美", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("晴天.mp3")
        try? Data("fake-audio".utf8).write(to: url)
        return LocalTrack(
            id: LocalLibraryStore.standardized(url.path),
            name: "晴天",
            artist: "周杰伦",
            album: "叶惠美",
            url: url,
            fileSize: 10,
            modifiedAt: Date(),
            songID: songID
        )
    }

    /// 编排夹具：依赖全部可控（便于断言「有没有重复下载」）。
    private func makeCoordinator(
        playlists: LocalPlaylistStore,
        intents: PlaylistAddIntentStore,
        localTrack: LocalTrack?,
        online: Bool = true,
        downloadActive: Bool = false,
        enqueueError: Error? = nil,
        recorder: Recorder
    ) -> PlaylistAddCoordinator {
        PlaylistAddCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: { _ in localTrack },
            isOnline: { online },
            isDownloadActive: { _ in downloadActive },
            enqueue: { song, targets in
                recorder.enqueued.append((song.id, targets))
                if let enqueueError { throw enqueueError }
            },
            savePending: { song in recorder.pending.append(song.id) }
        )
    }

    // MARK: - 用例

    func testExistingLocalFileAddsDirectlyWithoutDownload() async {
        let mediaRoot = makeMediaRoot()
        let track = makeLocalTrack(mediaRoot: mediaRoot, songID: 42)
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: track,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!

        let outcome = await coordinator.add(song: makeSong(), to: playlist.id)

        guard case .added(let name, _) = outcome else {
            return XCTFail("文件已就位时应直接入单，实际：\(outcome)")
        }
        XCTAssertEqual(name, "Morning")
        XCTAssertEqual(playlists.playlist(id: playlist.id)?.trackCount, 1)
        XCTAssertTrue(recorder.enqueued.isEmpty, "文件已就位不应触发下载")
        XCTAssertTrue(intents.items.isEmpty, "直接入单不留待办")
    }

    func testSameSongSamePlaylistIsDeduplicated() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!

        _ = await coordinator.add(song: makeSong(), to: playlist.id)
        _ = await coordinator.add(song: makeSong(), to: playlist.id)

        XCTAssertEqual(intents.items.count, 1, "同一首歌 + 同一歌单只留一条待办")
    }

    func testOneSongCanTargetSeveralPlaylists() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            recorder: recorder
        )
        let morning = playlists.create(name: "Morning")!
        let quiet = playlists.create(name: "Quiet")!

        _ = await coordinator.add(song: makeSong(), to: morning.id)
        _ = await coordinator.add(song: makeSong(), to: quiet.id)

        XCTAssertEqual(intents.items.count, 2, "一曲多目标 → 两条待办")
        XCTAssertEqual(
            Set(recorder.enqueued.flatMap { $0.targets }),
            Set([morning.id.uuidString, quiet.id.uuidString]),
            "两个歌单都要作为下载目标传下去"
        )
    }

    func testIntentsSurviveRestart() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!
        _ = await coordinator.add(song: makeSong(), to: playlist.id)
        XCTAssertEqual(intents.items.count, 1)

        // 「重启」：新实例读同一个文件。
        let reloaded = PlaylistAddIntentStore(fileURL: intents.fileURL)
        reloaded.load()
        XCTAssertEqual(reloaded.items.count, 1, "重启后目标仍在")
        XCTAssertEqual(reloaded.items.first?.songID, 42)
        XCTAssertEqual(reloaded.items.first?.playlistID, playlist.id)
    }

    func testReconcileWritesPlaylistAfterDownloadCompletes() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!
        _ = await coordinator.add(song: makeSong(), to: playlist.id)
        XCTAssertEqual(playlists.playlist(id: playlist.id)?.trackCount, 0)

        // 下载完成 → 文件出现（同一次运行里对账）。
        let track = makeLocalTrack(mediaRoot: mediaRoot, songID: 42)
        let ready = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: track,
            recorder: recorder
        )

        let report = ready.reconcile()

        XCTAssertEqual(report.added.count, 1)
        XCTAssertEqual(playlists.playlist(id: playlist.id)?.trackCount, 1, "文件就位后写歌单")
        XCTAssertTrue(intents.items.isEmpty, "入单后待办销掉")
    }

    func testReconcileDropsIntentWhenPlaylistWasDeleted() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!
        _ = await coordinator.add(song: makeSong(), to: playlist.id)

        // 用户删掉歌单。
        playlists.delete(id: playlist.id)
        let track = makeLocalTrack(mediaRoot: mediaRoot, songID: 42)
        let ready = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: track,
            recorder: recorder
        )

        let report = ready.reconcile()

        XCTAssertEqual(report.dropped.count, 1, "歌单已删 → 待办作废")
        XCTAssertTrue(intents.items.isEmpty)
        XCTAssertNil(playlists.playlist(id: playlist.id), "绝不重建已删除的歌单")
        XCTAssertTrue(playlists.playlists.isEmpty)
    }

    func testFailedDownloadKeepsIntentForRetry() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            enqueueError: FFIClientError.bridge(code: "Network", message: "network unreachable"),
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!

        let outcome = await coordinator.add(song: makeSong(), to: playlist.id)

        guard case .failed = outcome else {
            return XCTFail("入队失败应如实失败，实际：\(outcome)")
        }
        XCTAssertEqual(intents.items.count, 1, "失败保留待办（可重试）")
        XCTAssertEqual(playlists.playlist(id: playlist.id)?.trackCount, 0)
    }

    func testAlreadyDownloadingDoesNotEnqueueAgain() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            downloadActive: true,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!

        let outcome = await coordinator.add(song: makeSong(), to: playlist.id)

        guard case .queued = outcome else {
            return XCTFail("已在下载应直接排队等完成，实际：\(outcome)")
        }
        XCTAssertTrue(recorder.enqueued.isEmpty, "已在下载 → 不重复下载")
        XCTAssertEqual(intents.items.count, 1, "目标歌单照样持久化")
    }

    func testOfflineKeepsIntentAndRegistersPendingTask() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            online: false,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!

        let outcome = await coordinator.add(song: makeSong(), to: playlist.id)

        guard case .waitingForNetwork = outcome else {
            return XCTFail("断网应等待联网，实际：\(outcome)")
        }
        XCTAssertEqual(intents.items.count, 1, "断网也保存目标")
        XCTAssertEqual(recorder.pending, [42], "断网登记待联网任务")
        XCTAssertTrue(recorder.enqueued.isEmpty, "断网不直接入队")
    }

    func testMissingPlaylistIsNotRecreated() async {
        let mediaRoot = makeMediaRoot()
        let playlists = makePlaylists(mediaRoot: mediaRoot)
        let intents = makeIntents()
        let recorder = Recorder()
        let coordinator = makeCoordinator(
            playlists: playlists,
            intents: intents,
            localTrack: nil,
            recorder: recorder
        )
        let playlist = playlists.create(name: "Morning")!
        playlists.delete(id: playlist.id)

        let outcome = await coordinator.add(song: makeSong(), to: playlist.id)

        guard case .failed = outcome else {
            return XCTFail("歌单已删应失败，实际：\(outcome)")
        }
        XCTAssertTrue(playlists.playlists.isEmpty, "不重建已删除的歌单")
        XCTAssertTrue(recorder.enqueued.isEmpty)
    }
}
