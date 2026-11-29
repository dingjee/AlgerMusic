import AlgerKit
import Foundation
import XCTest

/// 下载中心回归（第二阶段）：统一近期状态、角标与入口、待联网任务。
///
/// 覆盖：角标计数（进行中 + 待联网）、入口显隐、近期列表 **独立保留**
/// （完成项 24 小时、失败项到显式隐藏）、清除近期 **只切展示**
/// （文件 / 下载历史 / 活跃任务都不动）、待联网任务持久化 + 去重 +
/// 同一身份恢复 + 并发推进互斥。
@MainActor
final class DownloadCenterTests: XCTestCase {
    final class TestClock {
        var now: Date
        init(_ now: Date) { self.now = now }
        func callAsFunction() -> Date { now }
    }

    private func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url = url.deletingLastPathComponent() }
        return url
    }

    private func makeFixtureDirectory(tag: String) -> URL {
        let dir = repoRoot()
            .appendingPathComponent(".artifacts/phase2-center-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeSong(id: Int64 = 42, name: String = "晴天") -> RemoteSong {
        RemoteSong(
            id: id,
            name: name,
            artists: [RemoteArtist(id: 1, name: "周杰伦")],
            album: RemoteAlbum(id: 2, name: "叶惠美", picUrl: ""),
            durationMs: 240_000
        )
    }

    private func makeTask(
        id: Int64 = 42,
        status: String = "running",
        path: String = "",
        updatedAt: Date? = nil
    ) -> DownloadTask {
        DownloadTask(
            id: id,
            name: "晴天",
            artist: "周杰伦",
            album: "叶惠美",
            path: path,
            percent: status == "done" ? 100 : 40,
            status: status,
            error: status == "failed" ? "下载失败：HTTP 503" : nil,
            updatedAt: updatedAt
        )
    }

    private func makeCenter(
        tag: String,
        clock: TestClock? = nil
    ) -> (DownloadCenter, RecentDownloadStore, PendingDownloadStore, DownloadHistoryStore) {
        let dir = makeFixtureDirectory(tag: tag)
        let now = clock?.callAsFunction ?? { Date() }
        let recent = RecentDownloadStore(
            fileURL: dir.appendingPathComponent("recent.json"),
            now: now
        )
        let pending = PendingDownloadStore(
            fileURL: dir.appendingPathComponent("pending.json"),
            now: now
        )
        let history = DownloadHistoryStore(
            fileURL: dir.appendingPathComponent("downloads.json"),
            now: now
        )
        let center = DownloadCenter(recent: recent, pending: pending, now: now)
        return (center, recent, pending, history)
    }

    // MARK: - 角标与入口

    func testBadgeCountsActiveAndPendingTasks() {
        let (center, _, pending, _) = makeCenter(tag: "badge")
        XCTAssertEqual(center.badgeCount, 0)
        XCTAssertFalse(center.showsEntry, "没有任何东西时不显示入口")

        center.setActiveTasks([makeTask(id: 1, status: "queued"), makeTask(id: 2, status: "running")])
        XCTAssertEqual(center.badgeCount, 2, "排队 + 下载中都算活动任务")
        XCTAssertTrue(center.showsEntry)

        pending.add(song: makeSong(id: 3))
        XCTAssertEqual(center.badgeCount, 3, "待联网任务也算活动")
        XCTAssertEqual(center.pendingItems.count, 1)
    }

    func testEntryShowsWhenOnlyRecentItemsExist() {
        let (center, recent, _, _) = makeCenter(tag: "entry")
        recent.apply(tasks: [makeTask(status: "done")])

        XCTAssertEqual(center.badgeCount, 0, "近期条目不是活动任务")
        XCTAssertTrue(center.showsEntry, "有近期条目时入口仍要显示")
        XCTAssertEqual(center.recentItems.count, 1)
    }

    func testTabIconShowsRealDownloadArrowOnlyWhenNeeded() {
        let (center, recent, pending, _) = makeCenter(tag: "tab-icon")
        XCTAssertEqual(center.tabIconName, "square.grid.2x2", "没有任务时用普通图标")

        center.setActiveTasks([makeTask(id: 1, status: "running")])
        XCTAssertEqual(center.tabIconName, "arrow.down.circle", "有进行中任务 → 下载箭头")

        center.setActiveTasks([])
        recent.apply(tasks: [makeTask(id: 2, status: "done")])
        XCTAssertEqual(center.tabIconName, "arrow.down.circle", "有近期项 → 下载箭头")

        center.clearRecent()
        XCTAssertEqual(center.tabIconName, "square.grid.2x2", "近期清空 → 回到普通图标")

        pending.add(song: makeSong(id: 3))
        XCTAssertEqual(center.tabIconName, "arrow.down.circle", "有待联网任务 → 下载箭头")
    }

    func testCompletedItemsExpireAfterTwentyFourHours() {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (center, recent, _, _) = makeCenter(tag: "window", clock: clock)
        recent.apply(tasks: [makeTask(status: "done", updatedAt: clock.now)])
        XCTAssertEqual(center.recentItems.count, 1)

        // 超过 24 小时 → 完成项过期。
        clock.now = clock.now.addingTimeInterval(24 * 3600 + 1)
        center.reloadRecent()
        XCTAssertTrue(center.recentItems.isEmpty, "完成项 24 小时后过期")
    }

    func testFailedItemsStayUntilHidden() {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (center, recent, _, _) = makeCenter(tag: "failed-keep", clock: clock)
        recent.apply(tasks: [makeTask(status: "failed", updatedAt: clock.now)])
        XCTAssertEqual(center.recentItems.count, 1)

        // 很久以后仍然在列表里（可反复重试）。
        clock.now = clock.now.addingTimeInterval(30 * 86_400)
        center.reloadRecent()
        XCTAssertEqual(center.recentItems.count, 1, "失败项不按时间过期")
        XCTAssertEqual(center.hasFailures, true)

        // 显式隐藏（清除近期）→ 才消失。
        center.clearRecent()
        XCTAssertTrue(center.recentItems.isEmpty)
    }

    func testRecentListIsIndependentFromHistory() {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let (center, recent, _, history) = makeCenter(tag: "independent", clock: clock)
        history.noteAttempt(song: makeSong(), at: clock.now)
        history.apply(task: makeTask(status: "done", updatedAt: clock.now))
        recent.apply(tasks: [makeTask(status: "done", updatedAt: clock.now)])
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(center.recentItems.count, 1)

        // 清除近期 → 历史不受影响。
        center.clearRecent()
        XCTAssertTrue(center.recentItems.isEmpty, "近期列表清空")
        XCTAssertEqual(history.entries.count, 1, "下载历史独立保留")
        XCTAssertEqual(center.badgeCount, 0)
        XCTAssertFalse(center.showsEntry, "没有活动与近期项 → 入口隐藏")
    }

    // MARK: - 清除近期只切展示

    func testClearRecentOnlyHidesDisplay() {
        let dir = makeFixtureDirectory(tag: "clear-recent")
        let audio = dir.appendingPathComponent("周杰伦 - 晴天.mp3")
        let payload = Data("audio".utf8)
        try? payload.write(to: audio)

        let (center, recent, _, history) = makeCenter(tag: "clear-recent")
        history.noteAttempt(song: makeSong())
        history.apply(
            task: DownloadTask(
                id: 42,
                name: "晴天",
                artist: "周杰伦",
                album: "叶惠美",
                path: audio.path,
                percent: 100,
                status: "done"
            )
        )
        recent.apply(tasks: [makeTask(status: "done", path: audio.path)])
        center.setActiveTasks([makeTask(id: 99, status: "running")])
        XCTAssertEqual(center.recentItems.count, 1)

        center.clearRecent()

        XCTAssertTrue(center.recentItems.isEmpty, "近期列表清空")
        XCTAssertEqual(history.entries.count, 1, "下载历史条目保留")
        XCTAssertEqual(center.activeTasks.count, 1, "活跃任务保留")
        XCTAssertEqual(try? Data(contentsOf: audio), payload, "文件保留、仍可读")
    }

    func testClearRecentDoesNotAffectBadge() {
        let (center, recent, _, _) = makeCenter(tag: "clear-badge")
        recent.apply(tasks: [makeTask(status: "done")])
        center.setActiveTasks([makeTask(id: 7, status: "running")])

        let badgeBefore = center.badgeCount
        center.clearRecent()
        XCTAssertEqual(center.badgeCount, badgeBefore, "清除近期不改变角标")
    }

    // MARK: - 待联网任务

    func testPendingDownloadsAreDeduplicated() {
        let (center, _, pending, _) = makeCenter(tag: "pending-dedupe")
        pending.add(song: makeSong(id: 5))
        pending.add(song: makeSong(id: 5))
        XCTAssertEqual(pending.items.count, 1, "同一首歌只留一条待联网任务")
        XCTAssertEqual(center.pendingItems.count, 1)
        XCTAssertTrue(pending.contains(id: 5))
    }

    func testPendingDownloadsPersistAcrossRestart() {
        let dir = makeFixtureDirectory(tag: "pending-restart")
        let file = dir.appendingPathComponent("pending.json")
        let store = PendingDownloadStore(fileURL: file)
        store.add(song: makeSong(id: 77, name: "稻香"))
        store.save()

        let reopened = PendingDownloadStore(fileURL: file)
        reopened.load()
        XCTAssertEqual(reopened.items.count, 1)
        XCTAssertEqual(reopened.items.first?.id, 77, "任务身份 = 歌曲 id")
        XCTAssertEqual(reopened.items.first?.name, "稻香")
        XCTAssertEqual(reopened.items.first?.song.id, 77, "恢复后仍是同一首歌")
    }

    func testPendingRemoveAndMarkAttempt() {
        let (center, _, pending, _) = makeCenter(tag: "pending-update")
        pending.add(song: makeSong(id: 9))
        pending.markAttempt(id: 9, error: "网络不可用")
        XCTAssertEqual(pending.items.first?.attempts, 1)
        XCTAssertEqual(pending.items.first?.lastError, "网络不可用")

        pending.remove(id: 9)
        XCTAssertTrue(pending.items.isEmpty)
        XCTAssertTrue(center.pendingItems.isEmpty)
    }

    func testPendingAttemptIsExclusive() {
        let (_, _, pending, _) = makeCenter(tag: "pending-busy")
        pending.add(song: makeSong(id: 11))

        // 第一次占位成功，第二次（前台 / 重连 / 手动重试并发）失败。
        XCTAssertTrue(pending.beginAttempt(id: 11))
        XCTAssertFalse(pending.beginAttempt(id: 11), "同一任务不会被并发推进")
        XCTAssertTrue(pending.isBusy(id: 11))

        pending.endAttempt(id: 11)
        XCTAssertFalse(pending.isBusy(id: 11))
        XCTAssertTrue(pending.beginAttempt(id: 11), "释放后可以再次推进")
        XCTAssertEqual(pending.items.count, 1, "占用期间任务保留（失败可重试）")
    }
}
