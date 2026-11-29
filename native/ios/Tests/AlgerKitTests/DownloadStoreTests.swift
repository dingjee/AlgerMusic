import AlgerKit
import Foundation
import XCTest

/// 下载中心回归（第二阶段）：**尝试与桥接响应的顺序**。
///
/// 覆盖：立即完成（不会被重写成 pending）、重复回调（不重复计数）、
/// 同首歌重试（新的尝试次数）、入队被拒（不计假尝试）、
/// 下载完成可被上层感知（刷新本机曲库）。
@MainActor
final class DownloadStoreTests: XCTestCase {
    /// 假下载服务（生产 = 桥接）。
    final class FakeService: DownloadServicing {
        var tasks: [DownloadTask] = []
        var enqueueError: Error?
        var retryError: Error?
        var enqueueCount = 0
        var retryCount = 0
        /// 入队后立刻完成（模拟「秒下」）。
        var completesImmediately = true

        func downloadTasks() async throws -> [DownloadTask] { tasks }

        func enqueueDownload(song: RemoteSong, directory: String?) async throws {
            enqueueCount += 1
            if let enqueueError { throw enqueueError }
            tasks.append(
                DownloadTask(
                    id: song.id,
                    name: song.name,
                    artist: song.artistText,
                    album: song.album.name,
                    path: completesImmediately ? "/tmp/\(song.id).mp3" : "",
                    percent: completesImmediately ? 100 : 0,
                    status: completesImmediately ? "done" : "queued",
                    error: nil,
                    createdAt: Date(),
                    updatedAt: Date()
                )
            )
        }

        func retryDownload(id: Int64) async throws {
            retryCount += 1
            if let retryError { throw retryError }
            if let index = tasks.firstIndex(where: { $0.id == id }) {
                tasks[index].status = "done"
                tasks[index].percent = 100
                tasks[index].updatedAt = Date()
            }
        }

        func clearDownloads() async throws {
            tasks.removeAll { $0.status == "done" }
        }

        func downloadStatus() async throws -> DownloadQueueStatus {
            DownloadQueueStatus(available: true, loadIssue: nil, lastError: nil)
        }
    }

    private func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url = url.deletingLastPathComponent() }
        return url
    }

    private func makeFixtureDirectory(tag: String) -> URL {
        let dir = repoRoot()
            .appendingPathComponent(".artifacts/phase2-download-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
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

    func testImmediateCompletionKeepsTerminalOutcome() async {
        let dir = makeFixtureDirectory(tag: "immediate")
        let history = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let service = FakeService()
        service.completesImmediately = true
        let store = DownloadStore(service: service, history: history)

        let ok = await store.enqueue(song: makeSong(), directory: nil)
        XCTAssertTrue(ok)
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(
            history.entries.first?.outcome,
            .succeeded,
            "下载瞬间完成时，终态不能被后记的尝试重写成 pending"
        )
        XCTAssertEqual(history.entries.first?.attempts, 1, "只记一次尝试")
    }

    func testRepeatedRefreshDoesNotDuplicateAttempts() async {
        let dir = makeFixtureDirectory(tag: "repeat")
        let history = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let service = FakeService()
        let store = DownloadStore(service: service, history: history)

        await store.enqueue(song: makeSong(), directory: nil)
        await store.refresh()
        await store.refresh()

        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries.first?.attempts, 1, "重复回调不重复计数")
    }

    func testRetrySameSongCountsNewAttempt() async {
        let dir = makeFixtureDirectory(tag: "retry")
        let history = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let service = FakeService()
        service.completesImmediately = false
        let store = DownloadStore(service: service, history: history)

        await store.enqueue(song: makeSong(), directory: nil)
        XCTAssertEqual(history.entries.first?.attempts, 1)
        XCTAssertEqual(history.entries.first?.outcome, .pending)

        // 模拟失败后重试。
        service.tasks[0].status = "failed"
        service.tasks[0].error = "下载失败：HTTP 503"
        await store.refresh()
        XCTAssertEqual(history.entries.first?.outcome, .failed)

        await store.retry(id: 42)
        XCTAssertEqual(service.retryCount, 1)
        XCTAssertEqual(history.entries.first?.attempts, 2, "同首歌重试 = 新的尝试")
        XCTAssertEqual(history.entries.first?.outcome, .succeeded, "重试完成后是完成态")
    }

    func testRejectedEnqueueDoesNotCountAttempt() async {
        let dir = makeFixtureDirectory(tag: "rejected")
        let history = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let service = FakeService()
        service.enqueueError = FFIClientError.bridge(code: "Business", message: "该歌曲正在下载中")
        let store = DownloadStore(service: service, history: history)

        let ok = await store.enqueue(song: makeSong(), directory: nil)
        XCTAssertFalse(ok)
        XCTAssertEqual(history.entries.count, 0, "入队被拒不计尝试，也不产生假失败")
        XCTAssertNotNil(store.lastError)
    }

    func testCompletionIsSurfacedForLocalLibraryRefresh() async {
        let dir = makeFixtureDirectory(tag: "completion")
        let service = FakeService()
        service.completesImmediately = false
        let store = DownloadStore(service: service)

        await store.refresh()
        XCTAssertNil(store.lastCompletedTask)

        service.tasks = [
            DownloadTask(
                id: 7,
                name: "晴天",
                artist: "周杰伦",
                album: "叶惠美",
                path: "/tmp/7.mp3",
                percent: 100,
                status: "done"
            ),
        ]
        await store.refresh()
        XCTAssertEqual(store.lastCompletedTask?.id, 7, "下载完成要能被上层感知（本机曲库刷新）")

        // 重复刷新不重复上报。
        let first = store.lastCompletedTask
        await store.refresh()
        XCTAssertEqual(store.lastCompletedTask?.id, first?.id)
    }

    /// 认识 `targets` 的假服务（记录目标歌单 id）。
    final class TargetAwareService: DownloadServicing {
        var tasks: [DownloadTask] = []
        var enqueuedTargets: [[String]] = []
        var enqueuedSongs: [RemoteSong] = []

        func downloadTasks() async throws -> [DownloadTask] { tasks }
        func enqueueDownload(song: RemoteSong, directory: String?) async throws {
            enqueuedSongs.append(song)
            enqueuedTargets.append([])
        }
        func enqueueDownload(song: RemoteSong, directory: String?, targets: [String]) async throws {
            enqueuedSongs.append(song)
            enqueuedTargets.append(targets)
        }
        func retryDownload(id: Int64) async throws {}
        func clearDownloads() async throws {}
        func downloadStatus() async throws -> DownloadQueueStatus {
            DownloadQueueStatus(available: true, loadIssue: nil, lastError: nil)
        }
    }

    func testEnqueueForwardsPlaylistTargets() async {
        let dir = makeFixtureDirectory(tag: "targets")
        let service = TargetAwareService()
        let store = DownloadStore(service: service)

        let ok = await store.enqueue(
            song: makeSong(),
            directory: nil,
            targets: ["playlist-a", "playlist-b"]
        )

        XCTAssertTrue(ok)
        XCTAssertEqual(service.enqueuedTargets.count, 1)
        XCTAssertEqual(service.enqueuedTargets.first, ["playlist-a", "playlist-b"], "目标歌单要传给桥接")
    }

    func testActiveTaskLookupFindsRunningDownload() async {
        let dir = makeFixtureDirectory(tag: "active")
        let service = FakeService()
        service.completesImmediately = false
        let store = DownloadStore(service: service)

        await store.enqueue(song: makeSong(id: 42), directory: nil)
        XCTAssertTrue(store.isActive(songID: 42), "在下载中的任务要能查到（避免重复下载）")
        XCTAssertNil(store.activeTask(forSongID: 99))

        service.tasks[0].status = "done"
        service.tasks[0].percent = 100
        await store.refresh()
        XCTAssertFalse(store.isActive(songID: 42), "完成后不再算在途")
    }

    func testFailureIsSurfacedForRetry() async {
        let dir = makeFixtureDirectory(tag: "failure")
        let service = FakeService()
        service.completesImmediately = false
        let store = DownloadStore(service: service)

        await store.enqueue(song: makeSong(), directory: nil)
        service.tasks[0].status = "failed"
        service.tasks[0].error = "下载失败：HTTP 503"
        await store.refresh()

        XCTAssertEqual(store.lastFailedTask?.id, 42, "失败要能被上层感知（提示 + 下载中心可重试）")
        XCTAssertEqual(store.lastFailedTask?.error, "下载失败：HTTP 503")
    }
}
