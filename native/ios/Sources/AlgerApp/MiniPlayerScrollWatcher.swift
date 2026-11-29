import SwiftUI
import UIKit

// MARK: - 迷你播放条滚动收纳监听（原生 App 同款事件）

/// 监听窗口内全部 `UIScrollView` 的滚动，驱动迷你播放条「完整态 ↔ 单栏态」。
///
/// 参考 Music / 播客等原生 App 的事件语义：
/// - **滑动列表内容**（用户拖拽 / 惯性）→ 收成单栏；
/// - **滚回顶部** → 恢复完整态。再点当前页签触发系统的 scroll-to-top，
///   同样落在「滚回顶部」上 → 自动恢复（无需劫持 UITabBar 事件）。
///
/// 为什么不用 SwiftUI PreferenceKey 取偏移：iOS 16 的 `List` 底层是
/// `UICollectionView`，行复用让哨兵无法常驻；推入页 / 横滑轮播又意味着
/// 一屏不止一个滚动面。所以改为窗口级收集：
/// 1. 哨兵视图向上找到 **窗口内容根**（窗口的首个子视图）；sheet / 提示
///    呈现在它的兄弟容器里，天然不在收集范围（「正在播放」内滚动不影响
///    迷你条）；
/// 2. 深度优先收集该根下的全部 `UIScrollView` 并 KVO `contentOffset`；
/// 3. 判定只看 **竖向偏移**（横滑轮播的 `y` 不变，不会误触）：
///    - 偏移回到阈值内（拖回顶部 / scroll-to-top）→ 恢复；
///    - 偏移超阈值且正在拖拽 / 减速 / 按住（用户手势）→ 收纳；
///    - 程序性位移（切页签恢复位置等布局调整）不动现状；
/// 4. 低频定时重扫（0.5s，仅前台）：推入 / 弹出新页后，新滚动面自动
///    纳入 / 摘除；退后台停表（后台音频播放不做无谓扫描）。
///
/// 附注：iPad 宽窗的右侧检查面板与内容树同根，面板内滚动也会驱动收纳
/// （滚回顶部即恢复）；面板常驻时迷你条本就与内容并排，属可接受的边缘。
struct MiniPlayerScrollWatcher: UIViewRepresentable {
    /// 收纳状态回调（主线程；`true` = 收成单栏）。
    let onCompactedChange: (Bool) -> Void

    func makeUIView(context: Context) -> SentinelView {
        let view = SentinelView()
        view.coordinator.onCompactedChange = onCompactedChange
        return view
    }

    func updateUIView(_ uiView: SentinelView, context: Context) {
        uiView.coordinator.onCompactedChange = onCompactedChange
    }

    /// 不可见哨兵：进入窗口即开始监听，移出（壳卸载）即停止。
    final class SentinelView: UIView {
        let coordinator = ScrollCoordinator()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                coordinator.attach(from: self)
            } else {
                coordinator.detach()
            }
        }
    }
}

/// 滚动面收集与收纳判定（主线程专用）。
@MainActor
final class ScrollCoordinator {
    var onCompactedChange: ((Bool) -> Void)?

    /// 超过该竖向偏移视为「已滚离顶部」（一屏内容内的小幅抖动不触发）。
    private let collapseThreshold: CGFloat = 36
    /// 重扫周期。
    private let rescanInterval: TimeInterval = 0.5

    private weak var sentinel: UIView?
    private var observations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var timer: Timer?
    private var isCompacted = false
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    /// 开始监听（幂等；哨兵 re-parent 重进窗口不重置收纳状态）。
    func attach(from sentinel: UIView) {
        self.sentinel = sentinel
        startNotificationsIfNeeded()
        startTimer()
        scan()
    }

    /// 停止监听并释放全部观察。
    func detach() {
        stopTimer()
        observations.removeAll()
        sentinel = nil
    }

    // MARK: 重扫

    /// 重新收集窗口内容根下的滚动面：增量注册 KVO，摘除已消失的。
    func scan() {
        guard let sentinel, sentinel.window != nil else { return }
        // 向上走到窗口的首个子视图（内容根）。sheet / alert 呈现在它的
        // 兄弟容器里，不会进收集范围。
        var root = sentinel
        while let superview = root.superview, !(superview is UIWindow) {
            root = superview
        }
        var found = Set<ObjectIdentifier>()
        registerScrollViews(from: root, into: &found)
        for key in observations.keys where !found.contains(key) {
            observations[key] = nil
        }
    }

    private func registerScrollViews(from view: UIView, into found: inout Set<ObjectIdentifier>) {
        if let scrollView = view as? UIScrollView {
            let key = ObjectIdentifier(scrollView)
            if observations[key] == nil {
                // 注册时不读现状、不驱动状态 —— 只对之后的真实滚动事件反应
                // （新推入页从半路注册不应误收纳 / 误恢复）。
                observations[key] = scrollView.observe(
                    \.contentOffset, options: [.new]
                ) { [weak self] observed, _ in
                    MainActor.assumeIsolated {
                        self?.handle(offset: observed.contentOffset, scrollView: observed)
                    }
                }
            }
            found.insert(key)
        }
        for child in view.subviews {
            registerScrollViews(from: child, into: &found)
        }
    }

    // MARK: 判定

    private func handle(offset: CGPoint, scrollView: UIScrollView) {
        if offset.y <= collapseThreshold {
            // 用户拖回顶部，或页签 scroll-to-top 的动画落点 → 恢复。
            setCompacted(false)
        } else if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
            // 用户手势正在滚动内容 → 收纳；程序性位移（布局调整、
            // 切页签恢复位置）不动现状。
            setCompacted(true)
        }
    }

    private func setCompacted(_ value: Bool) {
        guard isCompacted != value else { return }
        isCompacted = value
        onCompactedChange?(value)
    }

    // MARK: 定时与前后台

    private func startTimer() {
        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: rescanInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func startNotificationsIfNeeded() {
        guard backgroundObserver == nil else { return }
        // 退后台停表（后台音频播放不做无谓扫描），回前台恢复并立即重扫。
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopTimer() }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.startTimer()
                self?.scan()
            }
        }
    }

    deinit {
        // didMoveToWindow(nil) 正常先行；这里兜底释放（Timer 失效与
        // 通知移除本身线程安全）。
        timer?.invalidate()
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }
}
