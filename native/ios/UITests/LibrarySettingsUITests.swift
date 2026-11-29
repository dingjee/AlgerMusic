import XCTest

/// 媒体库 → 设置 → 历史 的 **新布局** 验收：
/// 1. 设置入口 = 媒体库标题栏右上角齿轮（可访问标签「Settings」），
///    列表里不再重复一行 Settings；
/// 2. 设置页含导入入口（音频文件 / Spotify）与历史入口；
///    只读的下载目录不再单列（Downloads Folder / Location）；
/// 3. 历史列表 **一级** 就有保留期（空态也在）与清理入口。
///
/// 只在隔离模拟器跑（与 `AcceptanceUITests` 同一前提：应用已至少启动过一次）。
final class LibrarySettingsUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 启动 → 媒体库 → 标题栏齿轮 → 设置页。
    private func openSettings() {
        app.launch()
        app.tabBars.buttons["Library"].tap()
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "媒体库标题栏应有 Settings 入口")
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "应进入设置页")
    }

    /// 向上滑动直到目标出现（列表行 **懒渲染**：屏幕外的行不在 AX 树里，
    /// 有记录时「清理」入口在首屏之外）。
    @discardableResult
    private func scrollUntilExists(_ element: XCUIElement, maxSwipes: Int = 6) -> Bool {
        var swipes = 0
        while swipes < maxSwipes {
            if element.exists { return true }
            app.swipeUp()
            swipes += 1
            _ = element.waitForExistence(timeout: 1)
        }
        return element.exists
    }

    /// 设置页：导入入口 + 历史入口；只读位置不再单列。
    func testSettingsHasImportAndHistoryEntries() throws {
        openSettings()

        XCTAssertTrue(app.staticTexts["Import Audio Files"].waitForExistence(timeout: 5), "设置页应有音频导入入口")
        XCTAssertTrue(app.staticTexts["Import from Spotify"].exists, "设置页应有 Spotify 导入入口")
        XCTAssertTrue(app.staticTexts["Download History"].exists, "设置页应有下载历史入口")
        XCTAssertTrue(scrollUntilExists(app.staticTexts["Listening History"]), "设置页应有收听历史入口")

        XCTAssertFalse(app.staticTexts["Downloads Folder"].exists, "只读目录不再单列")
        XCTAssertFalse(app.staticTexts["Location"].exists, "只读 Location 行不再出现")
    }

    func testThemeChoicePersistsAndCanReturnToSystem() throws {
        openSettings()
        let theme = app.buttons["appearance-theme"]
        XCTAssertTrue(theme.waitForExistence(timeout: 5))
        theme.tap()
        app.buttons["Dark"].tap()
        XCTAssertEqual(theme.value as? String, "Dark")

        app.terminate()
        openSettings()
        XCTAssertEqual(theme.value as? String, "Dark")
        theme.tap()
        app.buttons["Light"].tap()
        XCTAssertEqual(theme.value as? String, "Light")
        theme.tap()
        app.buttons["Follow System"].tap()
        XCTAssertEqual(theme.value as? String, "Follow System")
    }

    /// 下载历史：一级就有保留期（空态也在）与清理入口。
    func testDownloadHistoryShowsRetentionAndClearAtTopLevel() throws {
        openSettings()
        app.staticTexts["Download History"].tap()
        XCTAssertTrue(app.navigationBars["Download History"].waitForExistence(timeout: 5), "应进入下载历史")

        // 保留期（一级可见；默认 7 天）。
        let retention = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "day")).firstMatch
        XCTAssertTrue(retention.waitForExistence(timeout: 5), "下载历史一级应显示保留期")

        // 清理入口（同一级；有记录时在首屏之外，滚动后可见）。
        let clear = app.buttons["Clear Download History"]
        XCTAssertTrue(scrollUntilExists(clear), "下载历史一级应有清理入口")
    }

    /// 收听历史：一级就有保留期与清理入口。
    func testListeningHistoryShowsRetentionAndClearAtTopLevel() throws {
        openSettings()
        app.staticTexts["Listening History"].tap()
        XCTAssertTrue(app.navigationBars["Listening History"].waitForExistence(timeout: 5), "应进入收听历史")

        let retention = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "day")).firstMatch
        XCTAssertTrue(retention.waitForExistence(timeout: 5), "收听历史一级应显示保留期")

        let clear = app.buttons["Clear Listening History"]
        XCTAssertTrue(scrollUntilExists(clear), "收听历史一级应有清理入口")
    }
}
