import Foundation
import XCTest

@testable import AlgerKit

/// 歌词加载回归（阶段 3）：LRC 时间轴、当前行边界、`net.lyric` 解析、
/// 加载器状态（无歌词 / 离线 / 本地 lrc / 失败 / 旧异步曲目取消）。
final class PlaybackLyricsTests: XCTestCase {
    // MARK: - LRC 解析

    func testParseTimestampVariants() {
        let lyrics = PlaybackLyrics.parse(lrc: """
        [00:05]整秒
        [01:02.34]百分秒
        [01:03.345]毫秒
        [00:04:50]冒号变体
        """)
        XCTAssertEqual(lyrics.lines.map { $0.text }, ["整秒", "百分秒", "毫秒", "冒号变体"])
        XCTAssertEqual(lyrics.lines[0].time, 5.0)
        XCTAssertEqual(lyrics.lines[1].time ?? 0, 62.34, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[2].time ?? 0, 63.345, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[3].time ?? 0, 4.5, accuracy: 0.001, "[mm:ss:xx] 按百分秒")
        XCTAssertTrue(lyrics.isSynced)
    }

    func testParseMultipleTimeTagsPerLine() {
        let lyrics = PlaybackLyrics.parse(lrc: "[00:01][00:05]副歌一句")
        XCTAssertEqual(lyrics.lines.count, 2, "一行两个时间标签 → 两个条目")
        XCTAssertEqual(lyrics.lines.map { $0.time }, [1.0, 5.0])
        XCTAssertEqual(lyrics.lines.map { $0.text }, ["副歌一句", "副歌一句"])
    }

    func testParseSkipsMetadataTags() {
        let lyrics = PlaybackLyrics.parse(lrc: """
        [ti:歌名]
        [ar:艺人]
        [offset:500]
        [00:02]正文
        """)
        XCTAssertEqual(lyrics.lines.count, 1, "元数据标签不入正文")
        XCTAssertEqual(lyrics.lines[0].text, "正文")
    }

    func testParsePlainTextWithoutTimestamps() {
        let lyrics = PlaybackLyrics.parse(lrc: "第一段\n第二段")
        XCTAssertEqual(lyrics.lines.count, 2, "纯文本歌词保留为未同步行")
        XCTAssertFalse(lyrics.isSynced)
        XCTAssertNil(lyrics.lines[0].time)
        XCTAssertNil(lyrics.currentLineIndex(at: 100), "无时间轴 → 无当前行")
    }

    func testParseEmptyLyricsIsEmpty() {
        XCTAssertTrue(PlaybackLyrics.parse(lrc: "").isEmpty)
        XCTAssertTrue(PlaybackLyrics.parse(lrc: "[ti:只有元数据]").isEmpty)
    }

    func testTranslationMergedByTime() {
        let lyrics = PlaybackLyrics.parse(
            lrc: "[00:01]你好\n[00:02]世界",
            tlyric: "[00:01]hello"
        )
        XCTAssertEqual(lyrics.lines[0].translation, "hello")
        XCTAssertNil(lyrics.lines[1].translation, "没有对应翻译的行为 nil")
    }

    // MARK: - 当前行边界

    func testCurrentLineBoundaries() {
        let lyrics = PlaybackLyrics.parse(lrc: """
        [00:10]第一行
        [00:20]第二行
        [00:30]第三行
        """)
        XCTAssertNil(lyrics.currentLineIndex(at: 0), "早于第一行 → 无当前行")
        XCTAssertNil(lyrics.currentLineIndex(at: 9.99))
        XCTAssertEqual(lyrics.currentLineIndex(at: 10.0), 0, "恰好等于行时间 → 该行")
        XCTAssertEqual(lyrics.currentLineIndex(at: 19.5), 0, "行间 → 前一行")
        XCTAssertEqual(lyrics.currentLineIndex(at: 25), 1)
        XCTAssertEqual(lyrics.currentLineIndex(at: 300), 2, "晚于最后一行 → 最后一行")
        XCTAssertEqual(lyrics.currentLineIndex(at: -1), nil)
    }

    // MARK: - net.lyric 响应解析

    func testParseNetLyricResponse() {
        let lyrics = PlaybackLyrics.parse(netLyricResponse: [
            "lrc": "[00:01]你好",
            "tlyric": "[00:01]hello",
            "yrc": "",
        ])
        XCTAssertEqual(lyrics?.lines.count, 1)
        XCTAssertEqual(lyrics?.lines[0].text, "你好")
        XCTAssertEqual(lyrics?.lines[0].translation, "hello")
    }

    func testParseNetLyricResponseEmptyMeansNoLyrics() {
        // 服务确认无歌词（lrc 为空串 / 缺字段）→ nil（真实空态）。
        XCTAssertNil(PlaybackLyrics.parse(netLyricResponse: ["lrc": "", "tlyric": "", "yrc": ""]))
        XCTAssertNil(PlaybackLyrics.parse(netLyricResponse: ["tlyric": "[00:01]只有翻译"]))
        XCTAssertNil(PlaybackLyrics.parse(netLyricResponse: nil))
    }

    // MARK: - 本地同名 lrc

    @MainActor
    func testLocalLyricLookup() throws {
        let dir = try makeFixtureDirectory(tag: "local-lrc")
        let audio = dir.appendingPathComponent("晴天 - 艺人.wav")
        try TestAudio.wavData(seconds: 0.1).write(to: audio)

        XCTAssertNil(PlaybackLyricLoader.localLyricURL(for: audio), "还没有 lrc → nil")

        let lrcURL = dir.appendingPathComponent("晴天 - 艺人.lrc")
        try "[00:01]第一行\n[00:02]第二行".write(to: lrcURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(PlaybackLyricLoader.localLyricURL(for: audio), lrcURL)

        let target = PlaybackLyricTarget(songID: 42, title: "晴天", localAudioURL: audio)
        let local = PlaybackLyricLoader.loadLocalLyrics(for: target)
        XCTAssertEqual(local?.lines.count, 2)
    }

    // MARK: - 加载器状态

    @MainActor
    func testLoaderLoadsNetworkLyrics() async {
        let lyrics = PlaybackLyrics.parse(lrc: "[00:01]网络歌词")
        let loader = PlaybackLyricLoader(
            provider: { id in
                XCTAssertEqual(id, 42)
                return lyrics
            },
            isOnline: { true }
        )
        loader.load(target: PlaybackLyricTarget(songID: 42, title: "网曲"))
        await loader.waitForIdle()
        XCTAssertEqual(loader.state, .loaded(lyrics))
        XCTAssertEqual(loader.loadedKey, PlaybackLyricTarget(songID: 42, title: "网曲").identityKey)
    }

    @MainActor
    func testLoaderNotFoundWhenServiceReturnsEmpty() async {
        let loader = PlaybackLyricLoader(provider: { _ in nil }, isOnline: { true })
        loader.load(target: PlaybackLyricTarget(songID: 1, title: "纯音乐"))
        await loader.waitForIdle()
        XCTAssertEqual(loader.state, .notFound, "服务确认无歌词 → 真实空态")
    }

    @MainActor
    func testLoaderFailureState() async {
        struct Boom: Error {}
        let loader = PlaybackLyricLoader(provider: { _ in throw Boom() }, isOnline: { true })
        loader.load(target: PlaybackLyricTarget(songID: 1, title: "坏歌"))
        await loader.waitForIdle()
        if case .failed = loader.state {
            // 期望失败态。
        } else {
            XCTFail("桥接失败应呈现失败态，实际：\(loader.state)")
        }
    }

    @MainActor
    func testLoaderOfflineWithoutLocalShowsRealEmptyState() async {
        let providerCalled = expectation(description: "不应发起网络请求")
        providerCalled.isInverted = true
        let loader = PlaybackLyricLoader(
            provider: { _ in providerCalled.fulfill(); return nil },
            isOnline: { false }
        )
        loader.load(target: PlaybackLyricTarget(songID: 1, title: "离线歌"))
        await loader.waitForIdle()
        XCTAssertEqual(loader.state, .offline, "离线且无本地歌词 → 真实空态（离线）")
        await fulfillment(of: [providerCalled], timeout: 0.5)
    }

    @MainActor
    func testLoaderOfflineUsesLocalLrcFile() async throws {
        let dir = try makeFixtureDirectory(tag: "offline-local")
        let audio = dir.appendingPathComponent("本地歌.wav")
        try TestAudio.wavData(seconds: 0.1).write(to: audio)
        let lrcURL = dir.appendingPathComponent("本地歌.lrc")
        try "[00:01]本地歌词行".write(to: lrcURL, atomically: true, encoding: .utf8)

        let providerCalled = expectation(description: "不应发起网络请求")
        providerCalled.isInverted = true
        let loader = PlaybackLyricLoader(
            provider: { _ in providerCalled.fulfill(); return nil },
            isOnline: { false }
        )
        loader.load(target: PlaybackLyricTarget(songID: 7, title: "本地歌", localAudioURL: audio))
        await loader.waitForIdle()
        XCTAssertEqual(loader.state, .local(PlaybackLyrics.parse(lrc: "[00:01]本地歌词行")), "离线优先本地同名 lrc")
        await fulfillment(of: [providerCalled], timeout: 0.5)
    }

    @MainActor
    func testLoaderUnknownSongShowsEmptyState() async {
        let loader = PlaybackLyricLoader(provider: { _ in nil }, isOnline: { true })
        // 本机无名文件（id = 0、无本地 URL）：无法定位歌词 → 空态。
        loader.load(target: PlaybackLyricTarget(songID: 0, title: "无名文件"))
        await loader.waitForIdle()
        XCTAssertEqual(loader.state, .notFound)
    }

    @MainActor
    func testStaleTrackResultIsDropped() async throws {
        let gates: [Int64: LyricGate] = [
            1: LyricGate(),
            2: LyricGate(),
        ]
        let enteredA = expectation(description: "旧曲目请求已挂起")
        let enteredB = expectation(description: "新曲目请求已挂起")
        let loader = PlaybackLyricLoader(
            provider: { id in
                switch id {
                case 1: enteredA.fulfill()
                case 2: enteredB.fulfill()
                default: break
                }
                return try await gates[id]!.wait()
            },
            isOnline: { true }
        )

        let lyricsA = PlaybackLyrics.parse(lrc: "[00:01]旧歌词")
        let lyricsB = PlaybackLyrics.parse(lrc: "[00:01]新歌词")
        let targetA = PlaybackLyricTarget(songID: 1, title: "甲")
        let targetB = PlaybackLyricTarget(songID: 2, title: "乙")

        loader.load(target: targetA)
        await fulfillment(of: [enteredA], timeout: 5)
        loader.load(target: targetB) // 切曲：旧请求取消、代际作废
        await fulfillment(of: [enteredB], timeout: 5)

        // 两个迟到结果都放行：只有新曲目能落地。
        gates[2]!.release(lyricsB)
        gates[1]!.release(lyricsA)
        await loader.waitForIdle()

        XCTAssertEqual(loader.state, .loaded(lyricsB), "切曲后旧曲目的迟到结果不得落地")
        XCTAssertEqual(loader.loadedKey, targetB.identityKey)
    }

    @MainActor
    func testResetClearsState() async {
        let lyrics = PlaybackLyrics.parse(lrc: "[00:01]歌词")
        let loader = PlaybackLyricLoader(provider: { _ in lyrics }, isOnline: { true })
        loader.load(target: PlaybackLyricTarget(songID: 5, title: "歌"))
        await loader.waitForIdle()
        XCTAssertEqual(loader.state, .loaded(lyrics))

        loader.reset()
        XCTAssertEqual(loader.state, .idle)
        XCTAssertNil(loader.loadedKey)
    }

    // MARK: - 夹具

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
}

/// 挂起歌词请求的闸门（测试旧异步曲目取消）。
private final class LyricGate {
    private var pending: CheckedContinuation<PlaybackLyrics?, Error>?
    private let lock = NSLock()

    func wait() async throws -> PlaybackLyrics? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pending = continuation
            lock.unlock()
        }
    }

    func release(_ lyrics: PlaybackLyrics?) {
        lock.lock()
        let waiting = pending
        pending = nil
        lock.unlock()
        waiting?.resume(returning: lyrics)
    }
}
