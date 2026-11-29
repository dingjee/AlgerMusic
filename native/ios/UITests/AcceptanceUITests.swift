import XCTest

/// 隔离模拟器验收（2026-11-16 交接清单）：
/// 1. 四页签英文、媒体库空态只有 Files 路径（无 `Documents/Downloads` / 容器路径）；
/// 2. 前台期间向容器投放音频 → 去抖自动出现；`.txt` 与媒体根外的音频不入库；
/// 3. 设置入口在**媒体库标题栏右上角齿轮**（不再是列表里的行）；设置页有
///    导入入口与历史入口，且**不再单列只读的 Downloads Folder / Location**；
/// 4. 回后台删除文件 → 回前台重扫消失；退出后再投放 → 重启扫描出现。
///
/// 运行前提（宿主侧）：
/// - 模拟器已安装并至少启动过一次应用（容器已建立）；
/// - `xcodebuild test` 传入 `TEST_RUNNER_APP_CONTAINER=<应用 data 容器绝对路径>`。
///   模拟器应用即宿主进程，runner 可直接向该路径写文件模拟「文件」投放。
final class AcceptanceUITests: XCTestCase {
    private var container: URL {
        if let raw = ProcessInfo.processInfo.environment["APP_CONTAINER"], !raw.isEmpty {
            return URL(fileURLWithPath: raw)
        }
        // 回退：模拟器 runner 与被测应用同设备不同容器 —— 从自身容器向上枚举
        // 兄弟容器，按 metadata 的 bundle id 定位应用 data 容器（无需宿主传参）。
        let appDir = URL(fileURLWithPath: NSHomeDirectory())  // …/Data/Application/<runner>
            .deletingLastPathComponent()
        let fm = FileManager.default
        let candidates = (try? fm.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)) ?? []
        var hits: [URL] = []
        for dir in candidates where dir.hasDirectoryPath {
            let meta = dir.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let dict = NSDictionary(contentsOf: meta),
                  dict["MCMMetadataIdentifier"] as? String == "com.alger.music.ios.full" else { continue }
            hits.append(dir)
        }
        guard hits.count == 1, let hit = hits.first else {
            fatalError("未能唯一定位应用容器（候选 \(hits.count) 个）；可用 TEST_RUNNER_APP_CONTAINER=… 显式传入")
        }
        return hit
    }

    private var downloads: URL { container.appendingPathComponent("Documents/Downloads", isDirectory: true) }

    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    }

    /// 等待去抖（0.5s）+ 扫描 + 派生刷新。
    private func waitTrack(_ label: String, exists: Bool, timeout: TimeInterval = 15) {
        let pred = NSPredicate(format: "label CONTAINS %@", label)
        let query = app.staticTexts.matching(pred).firstMatch
        let result = query.waitForExistence(timeout: timeout)
        if exists {
            XCTAssertTrue(result, "应出现包含「\(label)」的条目")
        } else {
            // 给足反向窗口后确认不存在。
            if result { XCTFail("不应出现包含「\(label)」的内容") }
        }
    }

    private func writeFixture(_ name: String, in dir: URL) throws {
        try Data("scan-acceptance fixture (\(name))".utf8)
            .write(to: dir.appendingPathComponent(name), options: .atomic)
    }

    // MARK: - 1. 英文入口与空态口径

    func test1EnglishTabsAndEmptyStatePath() throws {
        app.launch()

        // 四页签英文。
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "应有 Tab 栏")
        for title in ["Discover", "Library", "Favorites", "Search"] {
            XCTAssertTrue(tabs.buttons[title].exists, "Tab「\(title)」应存在")
        }

        // 媒体库空态：同一条 Files 路径，无容器/沙盒路径字样。
        tabs.buttons["Library"].tap()
        waitTrack("Files → On My iPhone → Alger Music → Downloads", exists: true)
        waitTrack("Documents/Downloads", exists: false)
        waitTrack("container", exists: false)
        // 口径说明（只索引支持的音频）仍在 **媒体库空态** 里。
        waitTrack("Only supported audio files are indexed", exists: true)
    }

    // MARK: - 2. 前台投放：自动出现 + 排除边界 + 设置入口

    func test2ForegroundDropAndSettingsEntry() throws {
        app.launch()
        app.tabBars.buttons["Library"].tap()
        waitTrack("No songs on this device yet", exists: true)

        // 前台期间投放：已存在子目录内的新音频（去抖后自动出现）。
        let inbox = downloads.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try writeFixture("周杰伦 - 晴天.mp3", in: inbox)
        // 排除边界：非音频扩展名、媒体根之外的音频。
        try writeFixture("readme.txt", in: downloads)
        try writeFixture("outside.mp3", in: container.appendingPathComponent("Documents", isDirectory: true))

        waitTrack("晴天", exists: true)
        waitTrack("readme", exists: false)
        waitTrack("outside", exists: false)

        // 设置入口：**媒体库标题栏右上角齿轮**（不再是列表里的 Settings 行）。
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), "媒体库标题栏应有 Settings 入口")
        settings.tap()

        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "应进入设置页")
        // 设置页有导入入口（音频文件 + Spotify）。
        XCTAssertTrue(app.staticTexts["Import Audio Files"].waitForExistence(timeout: 5), "设置页应有音频导入入口")
        XCTAssertTrue(app.staticTexts["Import from Spotify"].exists, "设置页应有 Spotify 导入入口")
        // 历史只放入口（保留期与清理由各自历史列表承担）。
        XCTAssertTrue(app.staticTexts["Download History"].exists, "设置页应有下载历史入口")
        XCTAssertTrue(app.staticTexts["Listening History"].exists, "设置页应有收听历史入口")
        // 只读的下载目录不再单列；容器 / 沙盒说明也不出现。
        XCTAssertEqual(app.staticTexts["Downloads Folder"].exists, false, "不得再出现 Downloads Folder 区")
        XCTAssertEqual(app.staticTexts["Location"].exists, false, "不得再出现只读 Location 行")
        XCTAssertEqual(app.staticTexts["App path"].exists, false, "不得再出现 App path 行")
        waitTrack("Documents/Downloads", exists: false)
    }

    // MARK: - 3. 回前台重扫与重启扫描

    func test3ForegroundRescanAndRelaunchScan() throws {
        app.launch()
        app.tabBars.buttons["Library"].tap()
        waitTrack("晴天", exists: true)

        // 回后台 → 从宿主删除 → 回前台：必须重扫（消失）。
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1.5)
        let inbox = downloads.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.removeItem(at: inbox)
        try? FileManager.default.removeItem(at: downloads.appendingPathComponent("readme.txt"))
        try? FileManager.default.removeItem(at: container.appendingPathComponent("Documents/outside.mp3"))
        app.activate()
        waitTrack("晴天", exists: false)

        // 退出期间投放 → 重启扫描（出现）。
        app.terminate()
        try writeFixture("周杰伦 - 稻香.mp3", in: downloads)
        app.launch()
        app.tabBars.buttons["Library"].tap()
        waitTrack("稻香", exists: true)
    }
}
