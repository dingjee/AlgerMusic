import Foundation
import XCTest
import AVFoundation

@testable import AlgerKit

/// 播放来源的 **诊断 / 音源标签分离** 回归：
/// - **正常**：只有音源标签，没有诊断，也不弹提示；
/// - **回退**：诊断在 **真的起播后** 提示 **一次**，音源标签照常显示；
/// - **起播失败**：诊断 **不** 提示（只留常驻的阻断错误）；
/// - **完全播不了**：阻断错误常驻（`errorMessage`），不用一次性提示；
/// - **切换 / 停止 / 清空**：诊断、音源标签与阻断错误都清掉。
@MainActor
final class PlaybackDiagnosticTests: XCTestCase {

    private func makeRemoteItem(id: Int64, title: String) -> PlaybackItem {
        PlaybackItem(
            title: title,
            artist: "艺人",
            album: "专辑",
            durationMs: 1000,
            origin: .remote(neteaseId: id),
            remoteSong: RemoteSong(
                id: id,
                name: title,
                artists: [RemoteArtist(id: 1, name: "艺人")],
                album: RemoteAlbum(id: 2, name: "专辑", picUrl: ""),
                durationMs: 1000
            )
        )
    }

    // MARK: - 正常播放

    /// 正常播放：只有 **音源标签**，没有诊断，也不弹一次性提示。
    func testNormalPlaybackShowsLabelWithoutDiagnostic() async throws {
        let workspace = try TempWorkspace("diag-normal")
        let audio = try TestAudio.writeWAV(to: workspace.url("a.wav"), seconds: 0.5)

        let resolver = FakePlaybackResolver()
        resolver.setHandler { _ in
            PlaybackSource(url: audio, isLocal: false, note: "GD 音乐台")
        }
        let player = PlayerController(resolver: resolver)
        var diagnostics: [String] = []
        player.onPlaybackStartedWithDiagnostic = { diagnostics.append($0) }

        await player.replaceQueue([makeRemoteItem(id: 1, title: "正常")])
        _ = await waitUntil { player.isPlaying }
        try? await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(player.sourceDescription, "GD 音乐台", "音源标签照常显示")
        XCTAssertNil(player.sourceDiagnostic, "没有诊断就没有诊断")
        XCTAssertTrue(diagnostics.isEmpty, "正常播放不得弹诊断提示")
        XCTAssertNil(player.errorMessage)
    }

    // MARK: - 回退播放（备用音源能播）

    /// 回退播放：诊断在 **真的起播后** 提示 **一次**，且 **不** 长期拼在标签后面。
    func testFallbackShowsDiagnosticOnceAndKeepsLabelSeparate() async throws {
        let workspace = try TempWorkspace("diag-fallback")
        let audio = try TestAudio.writeWAV(to: workspace.url("a.wav"), seconds: 1.0)

        let resolver = FakePlaybackResolver()
        resolver.setHandler { _ in
            PlaybackSource(
                url: audio,
                isLocal: false,
                note: "GD 音乐台",
                diagnostic: "官方接口请求失败：已回退第三方音源"
            )
        }
        let player = PlayerController(resolver: resolver)
        var diagnostics: [String] = []
        player.onPlaybackStartedWithDiagnostic = { diagnostics.append($0) }

        await player.replaceQueue([makeRemoteItem(id: 1, title: "回退")])
        // 等 **真的起播**（诊断在那一刻才被消费）。
        let fired = await waitUntil { !diagnostics.isEmpty }
        XCTAssertTrue(fired, "备用音源真的起播后必须提示一次诊断")
        // 多等一会儿：确认 **不会** 因为状态刷新反复提示。
        try? await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(
            diagnostics,
            ["官方接口请求失败：已回退第三方音源"],
            "诊断只提示一次"
        )
        XCTAssertEqual(player.sourceDescription, "GD 音乐台", "音源标签照常显示")
        XCTAssertFalse(
            player.sourceDescription.contains("官方接口请求失败"),
            "诊断不得长期拼在音源标签后面"
        )
        XCTAssertEqual(player.sourceDiagnostic, "官方接口请求失败：已回退第三方音源")
        XCTAssertNil(player.errorMessage, "能播就不算阻断错误")
    }

    /// **没起播**（地址不可用）→ 诊断 **不** 提示（避免「还没播就报」）。
    func testDiagnosticIsNotShownWhenPlaybackNeverStarts() async throws {
        let resolver = FakePlaybackResolver()
        resolver.setHandler { _ in
            PlaybackSource(
                url: URL(fileURLWithPath: "/definitely/missing/track.wav"),
                isLocal: false,
                note: "GD 音乐台",
                diagnostic: "官方接口请求失败：已回退第三方音源"
            )
        }
        let player = PlayerController(resolver: resolver)
        var diagnostics: [String] = []
        player.onPlaybackStartedWithDiagnostic = { diagnostics.append($0) }

        await player.replaceQueue([makeRemoteItem(id: 1, title: "起播失败")])
        _ = await waitUntil(timeout: 5) { player.errorMessage != nil }
        try? await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertTrue(
            diagnostics.isEmpty,
            "没有真的起播就不得提示诊断（只能报常驻的阻断错误）"
        )
        XCTAssertNotNil(player.errorMessage)
    }

    // MARK: - 完全播不了（阻断错误）

    /// 完全播不了：阻断错误常驻（`errorMessage`），**不** 用一次性提示。
    func testTotalFailureSetsBlockingErrorInsteadOfToast() async throws {
        let resolver = FakePlaybackResolver()
        resolver.setHandler { _ in
            throw PlaybackError.invalidSource("所有音源都不可用")
        }
        let player = PlayerController(resolver: resolver)
        var diagnostics: [String] = []
        player.onPlaybackStartedWithDiagnostic = { diagnostics.append($0) }

        await player.replaceQueue([makeRemoteItem(id: 1, title: "播不了")])
        _ = await waitUntil { player.errorMessage != nil }

        XCTAssertTrue(
            player.errorMessage?.contains("无法播放") ?? false,
            player.errorMessage ?? ""
        )
        XCTAssertTrue(diagnostics.isEmpty, "完全播不了时不得用一次性提示（要常驻）")
        XCTAssertFalse(player.isPlaying)
    }

    // MARK: - 切换

    /// 换曲：上一首的诊断与音源标签清掉；新的一首没有诊断就不提示。
    func testSwitchingTrackClearsPreviousDiagnosticAndLabel() async throws {
        let workspace = try TempWorkspace("diag-switch")
        let audio = try TestAudio.writeWAV(to: workspace.url("a.wav"), seconds: 1.0)

        let resolver = FakePlaybackResolver()
        resolver.setHandler { item in
            if item.title == "A" {
                return PlaybackSource(
                    url: audio,
                    isLocal: false,
                    note: "GD 音乐台",
                    diagnostic: "官方接口请求失败：已回退第三方音源"
                )
            }
            return PlaybackSource(url: audio, isLocal: false, note: "酷狗")
        }
        let player = PlayerController(resolver: resolver)
        var diagnostics: [String] = []
        player.onPlaybackStartedWithDiagnostic = { diagnostics.append($0) }

        await player.replaceQueue([
            makeRemoteItem(id: 1, title: "A"),
            makeRemoteItem(id: 2, title: "B"),
        ])
        _ = await waitUntil { !diagnostics.isEmpty }
        XCTAssertEqual(diagnostics.count, 1)

        player.next()
        _ = await waitUntil { player.current?.title == "B" }
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertNil(player.sourceDiagnostic, "换曲后上一首的诊断要清掉")
        XCTAssertEqual(player.sourceDescription, "酷狗", "新曲只显示自己的音源标签")
        XCTAssertEqual(diagnostics.count, 1, "没有诊断的新曲目不得再提示")
    }

    /// 换曲成功 → 上一首的 **阻断错误** 也要清掉（常驻消息跟着曲目走）。
    func testSwitchingTrackClearsBlockingError() async throws {
        let workspace = try TempWorkspace("diag-switch-error")
        let audio = try TestAudio.writeWAV(to: workspace.url("a.wav"), seconds: 0.5)

        let resolver = FakePlaybackResolver()
        resolver.setHandler { item in
            if item.title == "坏" {
                throw PlaybackError.invalidSource("所有音源都不可用")
            }
            return PlaybackSource(url: audio, isLocal: false, note: "GD 音乐台")
        }
        let player = PlayerController(resolver: resolver)

        await player.replaceQueue([
            makeRemoteItem(id: 1, title: "坏"),
            makeRemoteItem(id: 2, title: "好"),
        ])
        _ = await waitUntil { player.errorMessage != nil }
        XCTAssertNotNil(player.errorMessage)

        player.next()
        _ = await waitUntil { player.current?.title == "好" }
        _ = await waitUntil { player.isPlaying }
        XCTAssertNil(player.errorMessage, "换到能播的曲目后不得留着上一首的阻断错误")
    }

    // MARK: - 停止 / 清空

    /// 停止与清空队列：阻断错误与诊断都清掉。
    func testStopAndClearRemoveBlockingMessage() async throws {
        let resolver = FakePlaybackResolver()
        resolver.setHandler { _ in
            throw PlaybackError.invalidSource("所有音源都不可用")
        }
        let player = PlayerController(resolver: resolver)

        await player.replaceQueue([makeRemoteItem(id: 1, title: "播不了")])
        _ = await waitUntil { player.errorMessage != nil }

        player.stopPlayback()
        XCTAssertNil(player.errorMessage, "停止后不得留着阻断错误")
        XCTAssertNil(player.sourceDiagnostic)
        XCTAssertEqual(player.sourceDescription, "", "停止后不得留着上一首的音源标签")

        // 再来一次：清空队列同样要清掉。
        await player.replaceQueue([makeRemoteItem(id: 2, title: "还是播不了")])
        _ = await waitUntil { player.errorMessage != nil }
        player.clearQueue()
        XCTAssertNil(player.errorMessage, "清空队列后不得留着阻断错误")
    }
}
