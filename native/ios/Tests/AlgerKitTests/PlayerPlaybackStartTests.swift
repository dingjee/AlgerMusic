import AVFoundation
import Foundation
import XCTest

@testable import AlgerKit

/// 播放开始门控回归（第二阶段收尾）。
///
/// 收听历史只在 **真实有效播放** 时记一条，因此判定必须同时满足：
/// 当前播放项身份一致 + 播放项就绪 + **播放器正在播放** + 未上报过。
///
/// 覆盖：判定表（纯函数）+ 真实音频端到端（本地 WAV 真的出声，
/// 只计一次；暂停 / 恢复不重复计；加载失败的项不计）。
final class PlayerPlaybackStartTests: XCTestCase {
    // MARK: - 判定表

    func testDecisionRequiresCurrentReadyAndPlayingItem() {
        XCTAssertTrue(
            PlaybackStartDecision.shouldReport(
                isCurrentItem: true,
                itemStatus: .readyToPlay,
                timeControlStatus: .playing,
                alreadyReported: false
            ),
            "当前项 + 就绪 + 正在播放 → 计一次"
        )

        XCTAssertFalse(
            PlaybackStartDecision.shouldReport(
                isCurrentItem: true,
                itemStatus: .readyToPlay,
                timeControlStatus: .paused,
                alreadyReported: false
            ),
            "只是就绪但被暂停 → 不计"
        )

        XCTAssertFalse(
            PlaybackStartDecision.shouldReport(
                isCurrentItem: true,
                itemStatus: .readyToPlay,
                timeControlStatus: .waitingToPlayAtSpecifiedRate,
                alreadyReported: false
            ),
            "缓冲中还没真正播 → 不计"
        )

        XCTAssertFalse(
            PlaybackStartDecision.shouldReport(
                isCurrentItem: false,
                itemStatus: .readyToPlay,
                timeControlStatus: .playing,
                alreadyReported: false
            ),
            "已被替换的旧项 → 不计"
        )

        XCTAssertFalse(
            PlaybackStartDecision.shouldReport(
                isCurrentItem: true,
                itemStatus: .failed,
                timeControlStatus: .playing,
                alreadyReported: false
            ),
            "加载失败 → 不计"
        )

        XCTAssertFalse(
            PlaybackStartDecision.shouldReport(
                isCurrentItem: true,
                itemStatus: .readyToPlay,
                timeControlStatus: .playing,
                alreadyReported: true
            ),
            "已上报过 → 不重复计"
        )
    }

    // MARK: - 真实音频

    @MainActor
    func testRealPlaybackReportsExactlyOnce() async throws {
        let dir = try makeFixtureDirectory(tag: "real-play")
        let audio = try TestAudio.writeWAV(to: dir.appendingPathComponent("a.wav"), seconds: 2.0)

        let player = PlayerController()
        var reported: [PlayerController.PlaybackStart] = []
        let started = expectation(description: "播放开始回调")
        player.onPlaybackStarted = { start in
            reported.append(start)
            started.fulfill()
        }

        let song = RemoteSong(
            id: 42,
            name: "晴天",
            artists: [RemoteArtist(id: 1, name: "周杰伦")],
            album: RemoteAlbum(id: 2, name: "叶惠美", picUrl: ""),
            durationMs: 2000
        )
        player.playResolved(url: audio, song: song, sourceLabel: "本地文件")

        await fulfillment(of: [started], timeout: 15)
        XCTAssertEqual(reported.count, 1, "一次播放只记一次")
        XCTAssertEqual(reported.first?.song.id, 42)
        XCTAssertEqual(reported.first?.isLocal, true)

        // 暂停 → 恢复：还是同一次播放，不重复计。
        player.togglePlayPause()
        try? await Task.sleep(nanoseconds: 300_000_000)
        player.togglePlayPause()
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(reported.count, 1, "暂停恢复不重复计")
    }

    @MainActor
    func testFailedSourceIsNotCounted() async throws {
        let dir = try makeFixtureDirectory(tag: "failed")
        let missing = dir.appendingPathComponent("不存在.wav")

        let player = PlayerController()
        var count = 0
        player.onPlaybackStarted = { _ in count += 1 }

        let song = RemoteSong(
            id: 7,
            name: "不会响的曲子",
            artists: [],
            album: RemoteAlbum(id: 0, name: "", picUrl: ""),
            durationMs: 1000
        )
        player.playResolved(url: missing, song: song, sourceLabel: "本地文件")
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(count, 0, "加载失败 / 从未真正播放 → 不计")
    }

    @MainActor
    func testPlaybackFailureIsReportedHonestly() async throws {
        let dir = try makeFixtureDirectory(tag: "av-failure")
        let missing = dir.appendingPathComponent("打不开.wav")

        let player = PlayerController()
        var failures: [(song: RemoteSong, message: String)] = []
        let failed = expectation(description: "播放失败回调")
        player.onPlaybackFailed = { song, message in
            failures.append((song, message))
            failed.fulfill()
        }

        let song = RemoteSong(
            id: 9,
            name: "打不开的曲子",
            artists: [],
            album: RemoteAlbum(id: 0, name: "", picUrl: ""),
            durationMs: 1000
        )
        player.playResolved(url: missing, song: song, sourceLabel: "测试音源")

        await fulfillment(of: [failed], timeout: 15)
        XCTAssertEqual(failures.count, 1, "AV 层失败只报一次")
        XCTAssertEqual(failures.first?.song.id, 9)
        XCTAssertNotNil(player.lastError, "失败要如实写进 lastError（界面据此反馈）")
        XCTAssertFalse(player.isPlaying, "失败后不再声称在播")
    }

    @MainActor
    func testRemoteSourceFallbackExcludesTriedSource() async throws {
        let dir = try makeFixtureDirectory(tag: "source-fallback")
        let good = try TestAudio.writeWAV(to: dir.appendingPathComponent("good.wav"), seconds: 2.0)
        let broken = dir.appendingPathComponent("打不开.mp3")

        let player = PlayerController()
        /// 每次解析收到的 **排除列表**（回退必须带上已试音源）。
        var exclusionsSeen: [[String]] = []
        var starts = 0
        let started = expectation(description: "回退后真的开始播放")
        player.onPlaybackStarted = { _ in
            starts += 1
            started.fulfill()
        }
        player.remoteSourceResolverWithExclusions = { _, excluded in
            exclusionsSeen.append(excluded)
            if excluded.isEmpty {
                // 第一次：给一个打不开的地址（模拟网络 / 格式 / 解码失败）。
                return PlayerController.ResolvedRemoteSource(
                    url: broken,
                    sourceLabel: "音源 A",
                    source: "source-a"
                )
            }
            return PlayerController.ResolvedRemoteSource(
                url: good,
                sourceLabel: "音源 B",
                source: "source-b"
            )
        }

        let song = RemoteSong(
            id: 11,
            name: "会失败的曲子",
            artists: [],
            album: RemoteAlbum(id: 0, name: "", picUrl: ""),
            durationMs: 2000
        )
        player.playRemote(song)

        await fulfillment(of: [started], timeout: 15)
        XCTAssertEqual(exclusionsSeen.count, 2, "首次失败后要换一个音源重试")
        XCTAssertEqual(exclusionsSeen.first ?? [], [], "首次解析不排除任何音源")
        XCTAssertEqual(exclusionsSeen.last ?? [], ["source-a"], "回退要排除已试过的音源")
        XCTAssertEqual(starts, 1, "只记一次真实播放（不重复历史条目）")
        XCTAssertEqual(player.nowPlaying?.sourceLabel, "音源 B", "最终播的是回退后的音源")
    }

    // MARK: - 夹具

    private func makeFixtureDirectory(tag: String) throws -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url = url.deletingLastPathComponent() }
        let dir = url
            .appendingPathComponent(".artifacts/phase2-player-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }
}

/// 最小 WAV 夹具（8kHz 单声道 PCM）。
enum TestAudio {
    static func writeWAV(to url: URL, seconds: Double = 1.0) throws -> URL {
        try wavData(seconds: seconds).write(to: url)
        return url
    }

    static func wavData(seconds: Double = 1.0, sampleRate: Int = 8000, frequency: Double = 440) -> Data {
        let sampleCount = max(1, Int(Double(sampleRate) * seconds))
        var data = Data()
        let dataSize = sampleCount * 2

        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1)                        // PCM
        append16(1)                        // 单声道
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))   // 字节率
        append16(2)                        // 块对齐
        append16(16)                       // 位深
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(dataSize))
        for index in 0..<sampleCount {
            let phase = 2 * Double.pi * frequency * Double(index) / Double(sampleRate)
            let sample = Int16(sin(phase) * 8000)
            append16(UInt16(bitPattern: sample))
        }
        return data
    }
}
