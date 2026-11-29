import AlgerKit
import Foundation
import XCTest

/// 历史存储回归（第二阶段验收）。
///
/// 覆盖：两个 7 天默认、过期边界、清除水位（不复活 / 重启后仍不复活）、
/// 重复事件幂等、重启恢复、时间戳未知不刷新时间、清除后文件仍可读、
/// 收听历史按真实有效开始计数。
@MainActor
final class HistoryStoreTests: XCTestCase {
    // MARK: - 夹具

    /// 可推进的测试时钟。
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
            .appendingPathComponent(".artifacts/phase2-history-tests", isDirectory: true)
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
        name: String = "晴天",
        status: String = "done",
        path: String = "",
        updatedAt: Date? = nil,
        createdAt: Date? = nil,
        error: String? = nil
    ) -> DownloadTask {
        DownloadTask(
            id: id,
            name: name,
            artist: "周杰伦",
            album: "叶惠美",
            path: path,
            percent: status == "done" ? 100 : 0,
            status: status,
            error: error,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    // MARK: - 默认策略

    func testBothHistoriesDefaultToSevenDays() {
        let dir = makeFixtureDirectory(tag: "defaults")
        let downloads = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let listens = ListeningHistoryStore(fileURL: dir.appendingPathComponent("listens.json"))

        XCTAssertEqual(HistoryRetention.default.dayCount, 7)
        XCTAssertEqual(downloads.retention, .days(7), "下载历史默认 7 天")
        XCTAssertEqual(listens.retention, .days(7), "收听历史默认 7 天")
    }

    func testRetentionIsIndependentPerHistory() {
        let dir = makeFixtureDirectory(tag: "independent")
        let downloads = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let listens = ListeningHistoryStore(fileURL: dir.appendingPathComponent("listens.json"))

        downloads.setRetention(.days(90))
        XCTAssertEqual(downloads.retention, .days(90))
        XCTAssertEqual(listens.retention, .days(7), "改下载历史不影响收听历史")

        listens.setRetention(.never)
        XCTAssertEqual(listens.retention, .never)
        XCTAssertEqual(downloads.retention, .days(90), "改收听历史不影响下载历史")
    }

    // MARK: - 过期边界

    func testExpiryBoundaryKeepsExactlySevenDays() {
        let dir = makeFixtureDirectory(tag: "boundary")
        let file = dir.appendingPathComponent("downloads.json")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(start)
        let store = DownloadHistoryStore(fileURL: file, now: clock.callAsFunction)

        let sevenDays = 7 * 86_400.0
        store.noteAttempt(song: makeSong(id: 1), at: start)
        XCTAssertEqual(store.entries.count, 1)

        // 正好第 7 天 → 仍然保留。
        clock.now = start.addingTimeInterval(sevenDays)
        store.pruneExpired()
        XCTAssertEqual(store.entries.count, 1, "正好第 7 天的记录保留")

        // 超过 1 秒 → 过期。
        clock.now = start.addingTimeInterval(sevenDays + 1)
        store.pruneExpired()
        XCTAssertEqual(store.entries.count, 0, "超出保留期即清理")
    }

    func testWriteAlsoPrunesExpiredRecords() {
        let dir = makeFixtureDirectory(tag: "write-prune")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(start)
        let store = DownloadHistoryStore(
            fileURL: dir.appendingPathComponent("downloads.json"),
            now: clock.callAsFunction
        )
        store.noteAttempt(song: makeSong(id: 1), at: start)

        // 写入时按记录时间清理：超期的旧记录当场被清掉。
        clock.now = start.addingTimeInterval(8 * 86_400)
        store.noteAttempt(song: makeSong(id: 2), at: clock.now)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.id, 2)
    }

    func testNeverRetentionKeepsExpiredRecords() {
        let dir = makeFixtureDirectory(tag: "never")
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = DownloadHistoryStore(
            fileURL: dir.appendingPathComponent("downloads.json"),
            now: clock.callAsFunction
        )
        store.setRetention(.never)
        store.noteAttempt(song: makeSong(), at: clock.now.addingTimeInterval(-400 * 86_400))
        store.pruneExpired()
        XCTAssertEqual(store.entries.count, 1, "永不自动清除")
    }

    // MARK: - 重复事件 / 重启

    func testDuplicateEventsDoNotDuplicateRecordsOrAttempts() {
        let dir = makeFixtureDirectory(tag: "duplicate")
        let store = DownloadHistoryStore(fileURL: dir.appendingPathComponent("downloads.json"))
        let song = makeSong()
        store.noteAttempt(song: song)
        let task = makeTask()

        store.apply(task: task)
        store.apply(task: task)
        store.apply(task: task)

        XCTAssertEqual(store.entries.count, 1, "同一首歌只留一条记录")
        XCTAssertEqual(store.entries.first?.attempts, 1, "重复事件不重复计数")
        XCTAssertEqual(store.entries.first?.outcome, .succeeded)
    }

    func testHistorySurvivesRestart() {
        let dir = makeFixtureDirectory(tag: "restart")
        let file = dir.appendingPathComponent("downloads.json")
        let store = DownloadHistoryStore(fileURL: file)
        store.noteAttempt(song: makeSong())
        store.apply(task: makeTask())

        // 模拟重启：新建一个 store 读同一个文件。
        let reopened = DownloadHistoryStore(fileURL: file)
        reopened.load()
        XCTAssertEqual(reopened.entries.count, 1)
        XCTAssertEqual(reopened.entries.first?.outcome, .succeeded)
        XCTAssertEqual(reopened.entries.first?.attempts, 1)
    }

    func testUnknownTimestampDoesNotRefreshActivityTime() {
        let dir = makeFixtureDirectory(tag: "nots")
        let file = dir.appendingPathComponent("downloads.json")
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = DownloadHistoryStore(fileURL: file, now: clock.callAsFunction)

        let attemptAt = clock.now
        store.noteAttempt(song: makeSong(), at: attemptAt)
        // 桥接任务没有时间戳：同步不应刷新活动时间。
        store.apply(task: makeTask(updatedAt: nil))
        clock.now = attemptAt.addingTimeInterval(3_600)
        store.apply(task: makeTask(updatedAt: nil))

        XCTAssertEqual(store.entries.first?.lastActivityAt, attemptAt, "未知时间戳不赋予新时间")
        XCTAssertEqual(store.entries.first?.outcomeAt, attemptAt, "终态时间也不漂移")
    }

    // MARK: - 清除水位

    func testClearedHistoryIsNotResurrectedByBridgeTasks() {
        let dir = makeFixtureDirectory(tag: "watermark")
        let file = dir.appendingPathComponent("downloads.json")
        let store = DownloadHistoryStore(fileURL: file)
        store.noteAttempt(song: makeSong())
        store.apply(task: makeTask())
        XCTAssertEqual(store.entries.count, 1)

        store.clearHistory(knownTaskIDs: [42])
        XCTAssertEqual(store.entries.count, 0)

        // 桥接再把旧终态报回来 → 不得复活。
        store.apply(task: makeTask())
        XCTAssertEqual(store.entries.count, 0, "清除后旧终态不复活")

        // 重启后同样不复活（水位已落盘）。
        let reopened = DownloadHistoryStore(fileURL: file)
        reopened.load()
        reopened.apply(task: makeTask())
        XCTAssertEqual(reopened.entries.count, 0, "重启后旧终态仍不复活")
    }

    func testWatermarkAllowsNewAttemptAndNewTerminalState() {
        let dir = makeFixtureDirectory(tag: "watermark-new")
        let file = dir.appendingPathComponent("downloads.json")
        let store = DownloadHistoryStore(fileURL: file)
        store.noteAttempt(song: makeSong())
        store.apply(task: makeTask())
        store.clearHistory(knownTaskIDs: [42])
        XCTAssertEqual(store.entries.count, 0)

        // 真正的新尝试 → 水位解除，新终态照常记录。
        store.noteAttempt(song: makeSong())
        store.apply(task: makeTask())
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entries.first?.outcome, .succeeded)
        XCTAssertEqual(store.entries.first?.attempts, 1)
    }

    func testWatermarkLetsThroughTerminalStateNewerThanClearTime() {
        let dir = makeFixtureDirectory(tag: "watermark-time")
        let file = dir.appendingPathComponent("downloads.json")
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = DownloadHistoryStore(fileURL: file, now: clock.callAsFunction)

        store.apply(task: makeTask(updatedAt: clock.now.addingTimeInterval(-60)))
        XCTAssertEqual(store.entries.count, 1)
        store.clearHistory(knownTaskIDs: [42])
        XCTAssertEqual(store.entries.count, 0)

        // 清除之后才产生的终态 → 允许重新导入。
        store.apply(task: makeTask(updatedAt: clock.now.addingTimeInterval(60)))
        XCTAssertEqual(store.entries.count, 1, "清除后的新终态仍要记录")
    }

    func testRecentClearIsSeparateFromHistoryClear() {
        let dir = makeFixtureDirectory(tag: "recent")
        let file = dir.appendingPathComponent("downloads.json")
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = DownloadHistoryStore(fileURL: file, now: clock.callAsFunction)

        store.noteAttempt(song: makeSong(), at: clock.now)
        store.apply(task: makeTask(updatedAt: clock.now))
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(store.entry(id: 42)?.outcome, .succeeded)

        // 清除历史 → 历史清空（近期列表是独立存储，不在这里）。
        store.clearHistory(knownTaskIDs: [42])
        XCTAssertEqual(store.entries.count, 0)
        XCTAssertNil(store.entry(id: 42))
    }

    func testHistoryClearRemovesEntriesButKeepsDownloadedFileReadable() {
        let dir = makeFixtureDirectory(tag: "file-kept")
        let file = dir.appendingPathComponent("downloads.json")
        let audio = dir.appendingPathComponent("周杰伦 - 晴天.mp3")
        let payload = Data("fake-audio-bytes".utf8)
        try? payload.write(to: audio)

        let store = DownloadHistoryStore(fileURL: file)
        store.noteAttempt(song: makeSong())
        store.apply(task: makeTask(path: audio.path))

        store.clearHistory(knownTaskIDs: [42])
        XCTAssertEqual(store.entries.count, 0)

        // 清除历史 **不删文件**：下载好的歌还能读、能播。
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(try? Data(contentsOf: audio), payload)
    }

    // MARK: - 收听历史

    func testListeningHistoryCountsEachEffectiveStart() {
        let dir = makeFixtureDirectory(tag: "listen")
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = ListeningHistoryStore(
            fileURL: dir.appendingPathComponent("listens.json"),
            now: clock.callAsFunction
        )
        let song = makeSong()

        store.recordPlay(song: song, isLocal: false, sourceLabel: "网易", at: clock.now)
        XCTAssertEqual(store.entries.count, 1)

        // **短间隔的两次真实播放要分别记**（去重由播放器按播放项负责，
        // 这里不做按歌曲 id 的猜测性合并 —— 两个本机文件常同为 id=0）。
        clock.now = clock.now.addingTimeInterval(1)
        store.recordPlay(song: song, isLocal: false, sourceLabel: "网易", at: clock.now)
        XCTAssertEqual(store.entries.count, 2, "每次真实有效开始都记一条")

        // 不同文件、同为 id=0 → 也必须分开记。
        let other = makeSong(id: 0, name: "稻香")
        store.recordPlay(song: other, isLocal: true, sourceLabel: "本地文件", at: clock.now)
        store.recordPlay(song: other, isLocal: true, sourceLabel: "本地文件", at: clock.now)
        XCTAssertEqual(store.entries.count, 4, "不同本机文件（id 相同）分别记录")
    }

    func testListeningHistoryPersistsAndClears() {
        let dir = makeFixtureDirectory(tag: "listen-persist")
        let file = dir.appendingPathComponent("listens.json")
        let store = ListeningHistoryStore(fileURL: file)
        store.recordPlay(song: makeSong(), isLocal: true, sourceLabel: "本地文件")

        let reopened = ListeningHistoryStore(fileURL: file)
        reopened.load()
        XCTAssertEqual(reopened.entries.count, 1)
        XCTAssertEqual(reopened.entries.first?.isLocal, true)

        reopened.clearAll()
        XCTAssertEqual(reopened.entries.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "清空后文件仍在（可继续写）")
    }

    func testListeningHistoryExpiresByRecordTime() {
        let dir = makeFixtureDirectory(tag: "listen-expiry")
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let store = ListeningHistoryStore(
            fileURL: dir.appendingPathComponent("listens.json"),
            now: clock.callAsFunction
        )
        store.recordPlay(song: makeSong(), isLocal: false, sourceLabel: "网易", at: clock.now)
        clock.now = clock.now.addingTimeInterval(8 * 86_400)
        store.pruneExpired()
        XCTAssertEqual(store.entries.count, 0, "超过 7 天的收听记录被清理")
    }

    // MARK: - 损坏文件

    func testCorruptedHistoryIsBackedUpNotLost() {
        let dir = makeFixtureDirectory(tag: "corrupt")
        let file = dir.appendingPathComponent("downloads.json")
        try? Data("{ this is not json".utf8).write(to: file)

        let store = DownloadHistoryStore(fileURL: file)
        store.load()
        XCTAssertNotNil(store.loadIssue, "损坏要能看到原因")
        XCTAssertEqual(store.entries.count, 0)

        let backups = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(
            (backups ?? []).contains { $0.lastPathComponent.contains("corrupt") },
            "原文件被备份，不丢数据"
        )
    }
}
