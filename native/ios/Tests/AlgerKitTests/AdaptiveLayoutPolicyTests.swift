import AlgerKit
import CoreGraphics
import XCTest

final class AdaptiveLayoutPolicyTests: XCTestCase {
    private let policy = AdaptiveLayoutPolicy()

    func testNarrowAndInvalidWindowsUseTabsAndSheet() {
        for width: CGFloat in [390, 480, 0, -1, .infinity, .nan] {
            let layout = policy.decide(width: width, previous: nil)
            XCTAssertEqual(layout.navigation, .compactTabs)
            XCTAssertEqual(layout.panel, .sheet)
            XCTAssertEqual(layout.sidebarWidth, 0)
            XCTAssertEqual(layout.panelWidth, 0)
        }
    }

    func testMediumWindowsKeepSidebarAndPresentSheet() {
        // 11" / 13" portrait and a wide split-screen window.
        for width: CGFloat in [834, 1032, 908] {
            let layout = policy.decide(width: width, previous: nil)
            XCTAssertEqual(layout.navigation, .sidebar)
            XCTAssertEqual(layout.panel, .sheet)
            XCTAssertEqual(layout.panelWidth, 0)
        }
    }

    func testWideWindowDocksAndRotationReturnsToSheet() {
        let wide = policy.decide(width: 1194, previous: nil)
        XCTAssertEqual(wide.navigation, .sidebar)
        XCTAssertEqual(wide.panel, .docked)
        XCTAssertGreaterThanOrEqual(1194 - wide.sidebarWidth - wide.panelWidth, policy.minContentWidth)

        let portrait = policy.decide(width: 834, previous: wide)
        XCTAssertEqual(portrait.navigation, .sidebar)
        XCTAssertEqual(portrait.panel, .sheet)
        XCTAssertEqual(policy.decide(width: 1194, previous: portrait), wide)
    }

    func testSidebarAndDockingHaveSeparateHysteresisBands() {
        let sidebar = policy.decide(width: 640, previous: nil)
        XCTAssertEqual(policy.decide(width: 615, previous: sidebar).navigation, .compactTabs)
        XCTAssertEqual(policy.decide(width: 630, previous: nil).navigation, .compactTabs)
        XCTAssertEqual(policy.decide(width: 630, previous: sidebar), sidebar)

        let docked = policy.decide(width: 1080, previous: sidebar)
        XCTAssertEqual(docked.panel, .docked)
        XCTAssertEqual(policy.decide(width: 1055, previous: docked).panel, .sheet)
        XCTAssertEqual(policy.decide(width: 1068, previous: sidebar).panel, .sheet)
        XCTAssertEqual(policy.decide(width: 1068, previous: docked), docked)
    }

    func testDockingCannotSqueezeContentBelowItsMinimumWidth() {
        var policy = policy
        policy.dockedMinWidth = 800
        let layout = policy.decide(width: 920, previous: nil)
        XCTAssertEqual(layout.navigation, .sidebar)
        XCTAssertEqual(layout.panel, .sheet)
    }
}
