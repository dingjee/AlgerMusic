import Foundation
import Network

/// 联网状态订阅（NWPathMonitor）。
///
/// - `isOnline` 供界面提示与网络请求前置检查使用；
/// - 只把 `.unsatisfied` 视为离线：`.requiresConnection`（VPN 待拨）等
///   状态按"可尝试"处理，请求失败仍走可重试的错误提示；
/// - 测试可注入固定状态（`setTestOverride`），传 `nil` 恢复真实监测。
public final class NetworkMonitor: ObservableObject {
    @Published public private(set) var isOnline: Bool

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "alger.network.monitor")
    private let lock = NSLock()
    private var override: Bool?
    private var started = false

    public init() {
        // 先按在线呈现；首次真实路径回调会立即校正。
        isOnline = true
    }

    deinit {
        monitor.cancel()
    }

    /// 开始订阅（App 启动时调用一次；重复调用无副作用）。
    public func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status != .unsatisfied
            DispatchQueue.main.async {
                self?.apply(online: online)
            }
        }
        monitor.start(queue: monitorQueue)
    }

    /// 测试注入：固定联网状态；传 `nil` 恢复真实监测。
    /// 主线程调用时立即生效（同步），便于测试断言。
    public func setTestOverride(_ online: Bool?) {
        lock.lock()
        override = online
        let effective = online ?? isOnline
        lock.unlock()
        if let online {
            if Thread.isMainThread {
                isOnline = online
            } else {
                DispatchQueue.main.async { self.isOnline = online }
            }
        } else {
            // 恢复真实监测：先保持注入值，等下一次路径回调校正。
            if Thread.isMainThread {
                isOnline = effective
            } else {
                DispatchQueue.main.async { self.isOnline = effective }
            }
        }
    }

    private func apply(online: Bool) {
        lock.lock()
        let effective = override ?? online
        lock.unlock()
        isOnline = effective
    }
}
