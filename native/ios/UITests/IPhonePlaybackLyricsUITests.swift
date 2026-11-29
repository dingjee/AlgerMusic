import XCTest

/// iPhone「正在播放」歌词回归（与 `IPadPlaybackUITests` 共用同一套
/// NowPlayingSheet / LyricsPage 实现，这里固化手机 sheet 形态的验收）：
///
/// 1. 本地 WAV + 同名 `.lrc` 真实播放 → sheet 里点「歌词」→ 本地歌词行出现；
/// 2. 点歌词行 → 真实 seek（进度显示 0:30）；
/// 3. 切到下一首（无 `.lrc`、无来源 id）→ 真实空态「No lyrics」。
///
/// 运行前提与 iPad 用例相同：隔离模拟器、应用容器已由被测应用建立。
final class IPhonePlaybackLyricsUITests: XCTestCase {
    private let app = XCUIApplication()
    private let albumName = "iPhone lyric fixture \(UUID().uuidString.prefix(8))"

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        XCUIDevice.shared.orientation = .portrait

        if try findAppContainer() == nil {
            app.launch()
            app.terminate()
        }
        let appContainer = try XCTUnwrap(findAppContainer())
        let fixturePath = "Documents/Downloads/\(albumName)"
        let dir = appContainer.appendingPathComponent(fixturePath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { [self] in
            // Simulator can relocate the data container when launching the tested app.
            if let fixture = try findAppContainer()?.appendingPathComponent(fixturePath),
               FileManager.default.fileExists(atPath: fixture.path) {
                try FileManager.default.removeItem(at: fixture)
            }
        }

        let audio = Self.silentWAV()
        for (index, title) in ["One", "Two"].enumerated() {
            let url = dir.appendingPathComponent("Lyric Test - \(title).wav")
            try audio.write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(1_700_000_000 - index))],
                ofItemAtPath: url.path
            )
        }
        // 只有第一首带歌词；第二首无 .lrc、无来源 id → 切歌后是真实空态。
        try Data("[00:00.00]Opening line\n[00:30.00]Jump here".utf8)
            .write(to: dir.appendingPathComponent("Lyric Test - One.lrc"))
    }

    override func tearDownWithError() throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
    }

    private func findAppContainer() throws -> URL? {
        let bundleID = "com.alger.music.ios.full"
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        return try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .first { candidate in
                let metadata = candidate.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
                return NSDictionary(contentsOf: metadata)?["MCMMetadataIdentifier"] as? String == bundleID
            }
    }

    func testLocalLyricsSeekAndEmptyStateAfterTrackChange() {
        app.launch()

        // 媒体库 → 专辑 → 播放第一首（真实本地 WAV）。
        app.tabBars.buttons["Library"].tap()
        let albums = app.buttons["Albums"]
        XCTAssertTrue(albums.waitForExistence(timeout: 10))
        albums.tap()
        app.staticTexts[albumName].tap()
        let firstTrack = app.buttons["Play One"]
        XCTAssertTrue(firstTrack.waitForExistence(timeout: 10))
        firstTrack.tap()

        // 迷你播放条 → 正在播放 sheet → 歌词页。
        let miniPlayer = app.buttons["Open Now Playing"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
        miniPlayer.tap()
        XCTAssertTrue(app.buttons["Collapse Now Playing"].waitForExistence(timeout: 5))

        let pause = app.buttons["player-play-pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()
        app.buttons["View lyrics"].tap()
        let jump = app.buttons["Jump here"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "本地同名 .lrc 应在歌词页显示")
        XCTAssertTrue(app.buttons["Opening line"].exists)
        jump.tap()
        app.buttons["Back to Now Playing"].tap()
        XCTAssertTrue(app.staticTexts["0:30"].waitForExistence(timeout: 5), "点歌词行应真实 seek 到 0:30")

        // 切到第二首（无 .lrc、无来源 id）：歌词页如实切到空态。
        app.buttons["View lyrics"].tap()
        app.buttons["Next"].tap()
        XCTAssertTrue(app.staticTexts["No lyrics"].waitForExistence(timeout: 5),
                      "切到无歌词曲目后应显示真实空态")
        XCTAssertFalse(app.buttons["Jump here"].exists)
    }

    private static func silentWAV() -> Data {
        let rate: UInt32 = 8_000
        let bytes = rate * 2 * 90
        var result = Data()
        func ascii(_ value: String) { result.append(contentsOf: value.utf8) }
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { result.append(contentsOf: $0) }
        }
        ascii("RIFF"); append(36 + bytes); ascii("WAVE")
        ascii("fmt "); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
        ascii("data"); append(bytes)
        result.append(Data(count: Int(bytes)))
        return result
    }
}
