import Foundation
import XCTest

@testable import AlgerKit

/// 队列导航与整理回归（阶段 3）。
///
/// 不变量：排序 / 移除 / 清空「稍后播放」**不打断当前播放**；当前下标按
/// 身份平移；移除当前项按「下一首」语义接替；**未完成的音源解析不回退**
/// （队列下标变化不算切歌）。
final class PlaybackQueueTests: XCTestCase {
    // MARK: - 纯计算（PlaybackQueuePlan）

    func testMoveTracksCurrentByIdentity() {
        let items = makeItems(ids: [1, 2, 3, 4])

        // 当前是第 2 首；把它移到队尾 → 当前下标跟到 3。
        var plan = PlaybackQueuePlan.move(items: items, currentIndex: 1, fromOffsets: [1], toOffset: 4)
        XCTAssertEqual(plan.items.map { $0.title }, ["曲1", "曲3", "曲4", "曲2"])
        XCTAssertEqual(plan.currentIndex, 3, "当前下标随身份平移")

        // 当前是最后一首，移动前面的项 → 当前下标不动。
        plan = PlaybackQueuePlan.move(items: items, currentIndex: 3, fromOffsets: [2], toOffset: 0)
        XCTAssertEqual(plan.items.map { $0.title }, ["曲3", "曲1", "曲2", "曲4"])
        XCTAssertEqual(plan.currentIndex, 3)
    }

    func testRemoveBeforeCurrentShiftsIndex() {
        let items = makeItems(ids: [1, 2, 3, 4])
        let plan = PlaybackQueuePlan.remove(items: items, currentIndex: 2, offsets: [0])
        XCTAssertFalse(plan.removedCurrent)
        XCTAssertEqual(plan.currentIndex, 1, "移除当前项之前的条目 → 当前下标前移")
        XCTAssertEqual(plan.items.map { $0.title }, ["曲2", "曲3", "曲4"])
    }

    func testRemoveCurrentGivesFallbackSlot() {
        let items = makeItems(ids: [1, 2, 3])
        let plan = PlaybackQueuePlan.remove(items: items, currentIndex: 1, offsets: [1])
        XCTAssertTrue(plan.removedCurrent)
        XCTAssertEqual(plan.fallbackIndex, 1, "接替位 = 移除后同一位置")
        XCTAssertEqual(plan.items.map { $0.title }, ["曲1", "曲3"])
    }

    func testRemoveCurrentWithEmptyResultHasNoFallback() {
        let items = makeItems(ids: [1])
        let plan = PlaybackQueuePlan.remove(items: items, currentIndex: 0, offsets: [0])
        XCTAssertTrue(plan.removedCurrentWithoutFallback)
        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertNil(plan.fallbackIndex)
    }

    func testClearUpcomingKeepsCurrentAndEarlier() {
        let items = makeItems(ids: [1, 2, 3, 4])
        XCTAssertEqual(
            PlaybackQueuePlan.clearUpcoming(items: items, currentIndex: 1).map { $0.title },
            ["曲1", "曲2"],
            "保留到当前曲目为止"
        )
        // 没有当前曲目 → 清空整队。
        XCTAssertTrue(PlaybackQueuePlan.clearUpcoming(items: items, currentIndex: nil).isEmpty)
    }

    func testMoveWithDuplicateTitlesTracksRightInstance() {
        let first = PlayerController.QueueItem.remote(song(id: 7, name: "重复曲"))
        let second = PlayerController.QueueItem.remote(song(id: 7, name: "重复曲"))
        let items = [first, second, PlayerController.QueueItem.remote(song(id: 8, name: "别首"))]
        // 当前是第二份「重复曲」（下标 1）；移到队尾 → 当前下标应为 2。
        let plan = PlaybackQueuePlan.move(items: items, currentIndex: 1, fromOffsets: [1], toOffset: 3)
        XCTAssertEqual(plan.currentIndex, 2, "按身份跟踪，不按下标猜")
        XCTAssertEqual(plan.items.count, 3)
    }

    // MARK: - PlayerController 集成（真实音频）

    @MainActor
    func testMoveQueueKeepsPlaybackAndAttribution() async throws {
        let dir = try makeFixtureDirectory(tag: "move-keep")
        let a = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 4)
        let b = try TestAudio.writeWAV(to: dir.appendingPathComponent("b.wav"), seconds: 4)

        let player = PlayerController()
        player.play(items: [
            .local(song(id: 1, name: "甲"), url: a),
            .local(song(id: 2, name: "乙"), url: b),
            .remote(song(id: 3, name: "丙")),
        ], startAt: 0)
        await waitUntil { player.isPlaying && player.nowPlaying?.title == "甲" }

        // 把当前项（甲）移到队尾：播放不打断，当前下标跟过去。
        player.moveQueue(fromOffsets: [0], toOffset: 3)
        XCTAssertEqual(player.queue.map { $0.title }, ["乙", "丙", "甲"])
        XCTAssertEqual(player.currentIndex, 2, "当前下标随身份平移")
        XCTAssertTrue(player.isPlaying, "整理不打断当前播放")
        XCTAssertEqual(player.nowPlaying?.title, "甲", "音源归属保持")
    }

    @MainActor
    func testJumpToQueueItemSwitchesTrack() async throws {
        let dir = try makeFixtureDirectory(tag: "jump")
        let a = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 4)
        let b = try TestAudio.writeWAV(to: dir.appendingPathComponent("b.wav"), seconds: 4)

        let player = PlayerController()
        player.play(items: [
            .local(song(id: 1, name: "甲"), url: a),
            .local(song(id: 2, name: "乙"), url: b),
        ], startAt: 0)
        await waitUntil { player.isPlaying }

        player.play(at: 1)
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.nowPlaying?.title, "乙")
        await waitUntil { player.isPlaying && player.nowPlaying?.sourceLabel == "Local file" }
    }

    @MainActor
    func testAppendDoesNotInterruptPlayback() async throws {
        let dir = try makeFixtureDirectory(tag: "append")
        let a = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 4)

        let player = PlayerController()
        player.play(items: [.local(song(id: 1, name: "甲"), url: a)], startAt: 0)
        await waitUntil { player.isPlaying }

        player.append(song: song(id: 9, name: "新曲"))
        XCTAssertEqual(player.queue.count, 2)
        XCTAssertEqual(player.currentIndex, 0, "追加不改当前曲目")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.upcomingEntries.count, 1, "稍后播放含追加项")
        XCTAssertEqual(player.upcomingEntries.first?.title, "新曲")
    }

    @MainActor
    func testRemoveCurrentPlaysSuccessor() async throws {
        let dir = try makeFixtureDirectory(tag: "remove-current")
        let a = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 4)
        let b = try TestAudio.writeWAV(to: dir.appendingPathComponent("b.wav"), seconds: 4)

        let player = PlayerController()
        player.play(items: [
            .local(song(id: 1, name: "甲"), url: a),
            .local(song(id: 2, name: "乙"), url: b),
        ], startAt: 0)
        await waitUntil { player.isPlaying && player.nowPlaying?.title == "甲" }

        player.removeQueueItems(at: [0])
        XCTAssertEqual(player.currentIndex, 0, "接替位 = 同一下标")
        XCTAssertEqual(player.nowPlaying?.title, "乙", "移除当前项 → 播接替曲")
        XCTAssertTrue(player.isPlaying)
    }

    @MainActor
    func testRemoveLastRemainingStopsPlayback() async throws {
        let dir = try makeFixtureDirectory(tag: "remove-last")
        let a = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 4)

        let player = PlayerController()
        player.play(items: [.local(song(id: 1, name: "甲"), url: a)], startAt: 0)
        await waitUntil { player.isPlaying }

        player.removeQueueItems(at: [0])
        XCTAssertNil(player.currentIndex)
        XCTAssertNil(player.nowPlaying, "队列清空 → 停止")
        XCTAssertTrue(player.queue.isEmpty)
    }

    @MainActor
    func testClearUpcomingKeepsCurrentPlaying() async throws {
        let dir = try makeFixtureDirectory(tag: "clear-upcoming")
        let a = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 4)
        let b = try TestAudio.writeWAV(to: dir.appendingPathComponent("b.wav"), seconds: 4)

        let player = PlayerController()
        player.play(items: [
            .local(song(id: 1, name: "甲"), url: a),
            .local(song(id: 2, name: "乙"), url: b),
            .remote(song(id: 3, name: "丙")),
        ], startAt: 1)
        await waitUntil { player.isPlaying && player.nowPlaying?.title == "乙" }

        player.clearUpcoming()
        XCTAssertEqual(player.queue.map { $0.title }, ["甲", "乙"])
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertTrue(player.isPlaying, "清空稍后播放不影响当前曲目")
        XCTAssertTrue(player.upcomingEntries.isEmpty)
    }

    // MARK: - 未完成解析不回退

    @MainActor
    func testInFlightResolutionSurvivesQueueMove() async throws {
        let dir = try makeFixtureDirectory(tag: "resolve-move")
        let b = try TestAudio.writeWAV(to: dir.appendingPathComponent("b.wav"), seconds: 4)

        let gate = ResolveGate()
        let player = PlayerController()
        let remote = song(id: 100, name: "远端甲")
        player.remoteSourceResolver = { _ in
            try await gate.wait()
        }
        player.play(items: [
            .remote(remote),
            .local(song(id: 2, name: "乙"), url: b),
            .remote(song(id: 3, name: "丙")),
        ], startAt: 0)
        XCTAssertEqual(player.nowPlaying?.title, "远端甲", "解析期间先显示占位标题")

        // 解析挂起中：把当前项移到队尾（下标 0 → 2）。
        player.moveQueue(fromOffsets: [0], toOffset: 3)
        XCTAssertEqual(player.currentIndex, 2)

        // 解析落地：仍归属同一首歌，不回退成占位 / 错误。
        // 用 **本机文件** 当音源（测试不依赖网络；不可达地址现在会如实报
        // AV 层失败 —— 见 `PlayerController.onPlaybackFailed`）。
        gate.release(PlayerController.ResolvedRemoteSource(
            url: b,
            sourceLabel: "测试音源"
        ))
        await waitUntil { player.nowPlaying?.sourceLabel == "测试音源" }
        XCTAssertEqual(player.nowPlaying?.title, "远端甲")
        XCTAssertNil(player.lastError)
        XCTAssertEqual(player.currentIndex, 2)
    }

    @MainActor
    func testInFlightResolutionDroppedAfterRealTrackSwitch() async throws {
        let dir = try makeFixtureDirectory(tag: "resolve-switch")
        let b = try TestAudio.writeWAV(to: dir.appendingPathComponent("b.wav"), seconds: 4)

        let gate = ResolveGate()
        let player = PlayerController()
        player.remoteSourceResolver = { _ in
            try await gate.wait()
        }
        player.play(items: [
            .remote(song(id: 100, name: "远端甲")),
            .local(song(id: 2, name: "乙"), url: b),
        ], startAt: 0)

        // 真正切到本地乙：旧解析作废。
        player.play(at: 1)
        XCTAssertEqual(player.nowPlaying?.title, "乙")

        gate.release(PlayerController.ResolvedRemoteSource(
            url: URL(string: "https://example.invalid/stale.mp3")!,
            sourceLabel: "过期音源"
        ))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(player.nowPlaying?.title, "乙", "迟到解析不得落地")
        XCTAssertEqual(player.nowPlaying?.sourceLabel, "Local file")
        XCTAssertNil(player.lastError)
    }

    // MARK: - 夹具

    private func makeItems(ids: [Int64]) -> [PlayerController.QueueItem] {
        ids.map { .remote(song(id: $0, name: "曲\($0)")) }
    }

    private func song(id: Int64, name: String) -> RemoteSong {
        RemoteSong(
            id: id,
            name: name,
            artists: [RemoteArtist(id: 1, name: "艺人")],
            album: RemoteAlbum(id: 2, name: "专辑", picUrl: ""),
            durationMs: 0
        )
    }

    private func makeFixtureDirectory(tag: String) throws -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url = url.deletingLastPathComponent() }
        let dir = url
            .appendingPathComponent(".artifacts/phase3-player-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// 轮询等待条件成立（AVPlayer 异步开始出声 / 解析落地都有延迟）。
    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// 挂起解析的闸门（测试「未完成解析」跨队列整理存活）。
private final class ResolveGate {
    private var pending: CheckedContinuation<PlayerController.ResolvedRemoteSource, Error>?
    private var buffered: PlayerController.ResolvedRemoteSource?
    private let lock = NSLock()

    func wait() async throws -> PlayerController.ResolvedRemoteSource {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let buffered {
                lock.unlock()
                continuation.resume(returning: buffered)
                return
            }
            pending = continuation
            lock.unlock()
        }
    }

    func release(_ source: PlayerController.ResolvedRemoteSource) {
        lock.lock()
        if let waiting = pending {
            pending = nil
            lock.unlock()
            waiting.resume(returning: source)
            return
        }
        buffered = source
        lock.unlock()
    }
}
