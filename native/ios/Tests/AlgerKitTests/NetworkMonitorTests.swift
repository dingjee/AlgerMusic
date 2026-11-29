import AlgerKit
import Foundation
import XCTest

/// 联网状态监测测试：注入式测试状态是第一阶段验收要求的可测能力。
final class NetworkMonitorTests: XCTestCase {
    func testOverrideForcesStateSynchronously() {
        let monitor = NetworkMonitor()
        monitor.start()
        XCTAssertTrue(monitor.isOnline, "初始按在线呈现，等待真实回调校正")
        monitor.setTestOverride(false)
        XCTAssertFalse(monitor.isOnline, "主线程注入应立即生效（可断言）")
        monitor.setTestOverride(true)
        XCTAssertTrue(monitor.isOnline)
    }

    func testOverrideNilResumesRealMonitoring() {
        let monitor = NetworkMonitor()
        monitor.setTestOverride(false)
        XCTAssertFalse(monitor.isOnline)
        monitor.setTestOverride(nil)
        XCTAssertFalse(monitor.isOnline, "恢复真实监测后先保持注入值，等待路径回调校正")
    }

    func testStartIsIdempotent() {
        let monitor = NetworkMonitor()
        monitor.start()
        monitor.start()
        monitor.setTestOverride(true)
        XCTAssertTrue(monitor.isOnline, "重复 start 不影响状态注入")
    }
}
