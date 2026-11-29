import Darwin
import Dispatch
import Foundation

/// 媒体目录观察器：监听本机曲库目录树的文件系统变化（**轻量、去抖**）。
///
/// 用途：Files App（iPad 分屏同屏 / iTunes 文件共享）往下载目录拷入、
/// 移出、改名文件后，本机曲库无需手动刷新就能自动更新。
///
/// 实现与边界：
/// - **事件而非轮询**：每个被观察目录一个 `DISPATCH_SOURCE_TYPE_FS`
///   （`.write/.delete/.rename`）源，**没有任何定时轮询**；
/// - **有界**：观察集合 = 媒体根 + 根下已存在的子目录，深度受
///   `maxDepth`（= `LocalLibraryStore.maxScanDepth`）限制、目录数有硬上限
///   （`maxWatchedDirectories`），不会无界消耗文件描述符；
/// - **去抖**：0.5 秒内的连续事件合并成 **一次** `onChange` 回调
///   （每次事件重置计时，连续拷入多个文件只触发一次重扫）；
/// - **生命周期**：App 退后台 `suspend()` 挂起全部源（后台不占监听
///   资源），回前台 `resume()` 恢复；后台错过的变化由回前台的
///   **全量重扫**兜底（不依赖事件是否补发）；
/// - **新增子目录**：目录创建会触发媒体根的事件 → 回调方重扫后调用
///   `resync()` 把新子目录纳入观察；已删除的目录随之撤源。
///
/// 线程模型：内部状态全部在一条串行队列上维护；`onChange` 在该队列上
/// 调用（调用方自行跳回主线程，见 `AppModel`）。
public final class MediaDirectoryWatcher {
    /// 默认去抖间隔：连续事件（批量拷入）合并成一次回调。
    public static let defaultDebounceInterval: TimeInterval = 0.5
    /// 观察目录数硬上限（防异常深 / 异常多的目录树耗尽文件描述符）。
    public static let maxWatchedDirectories = 128

    private let root: URL
    private let maxDepth: Int
    private let debounceInterval: TimeInterval
    private let onChange: () -> Void

    /// 串行队列：全部内部状态的唯一访问点。
    private let queue = DispatchQueue(label: "com.alger.music.library-watcher", qos: .utility)
    /// 已安装的源（键 = 目录路径；源 cancel 的 handler 负责 close fd）。
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    /// 去抖回调（每次新事件重置）。
    private var fireWork: DispatchWorkItem?
    /// 后台挂起标志（suspend/resume 必须配对，用标志挡住重复调用）。
    private var isSuspended = false
    /// 终止标志：stop 之后不再安装 / 派发任何东西。
    private var isStopped = false

    public init(
        directory: URL,
        maxDepth: Int,
        debounceInterval: TimeInterval = MediaDirectoryWatcher.defaultDebounceInterval,
        onChange: @escaping () -> Void
    ) {
        self.root = directory
        self.maxDepth = max(0, maxDepth)
        self.debounceInterval = max(0, debounceInterval)
        self.onChange = onChange
    }

    deinit {
        // 不能在 deinit 里经逃逸闭包再次持有 self（Swift 运行时直接崩溃）。
        // 直接同步撤源：queue 上的块只弱引用 self，此刻必然没有块在执行，
        // 原地迭代是安全的；fd 由各源的 cancel handler 关闭。
        for source in sources.values {
            if isSuspended { source.resume() }
            source.cancel()
        }
        sources.removeAll()
    }

    // MARK: 生命周期

    /// 开始观察：按当前目录树安装源（**同步**返回 —— 返回后的目录变化
    /// 保证有源在监听；与 `resync` 同一套有界安装逻辑）。
    public func start() {
        resync()
    }

    /// 重扫目录树并 **差量同步** 观察集合：新出现的子目录纳入观察，
    /// 已删除 / 超界的目录撤源。重扫曲库后调用（幂等、开销有界）。
    public func resync() {
        queue.sync { [self] in
            guard !isStopped else { return }
            syncLocked()
        }
    }

    /// 退后台：挂起全部源并丢弃未触发的去抖回调（后台不派发任何回调；
    /// 挂起期间发生的变化由回前台的全量重扫兜底）。
    public func suspend() {
        queue.sync { [self] in
            guard !isStopped, !isSuspended else { return }
            isSuspended = true
            fireWork?.cancel()
            fireWork = nil
            for source in sources.values { source.suspend() }
        }
    }

    /// 回前台：恢复全部源（与 suspend 配对；重复调用安全）。
    public func resume() {
        queue.sync { [self] in
            guard !isStopped, isSuspended else { return }
            isSuspended = false
            for source in sources.values { source.resume() }
        }
    }

    /// 停止观察并释放全部源（关闭文件描述符；幂等）。
    /// 释放前必须把挂起计数归还为零（GCD 规则：挂起中的对象不能释放）。
    public func stop() {
        queue.sync { [self] in
            guard !isStopped else { return }
            isStopped = true
            fireWork?.cancel()
            fireWork = nil
            for source in sources.values {
                if isSuspended { source.resume() }
                source.cancel()
            }
            sources.removeAll()
        }
    }

    // MARK: 内部（全部在 queue 上执行）

    /// 差量同步观察集合（queue 上调用）。
    private func syncLocked() {
        let targets = collectWatchTargetsLocked()
        // 撤源：不在目标集合里的（被删除 / 超出深度与数量上限）。
        // 必须先快照键集合（遍历时原地改字典会崩溃）；全局挂起时先归还
        // 挂起计数再 cancel（挂起中的对象不能释放）。
        for path in Array(sources.keys) where !targets.contains(path) {
            let source = sources.removeValue(forKey: path)
            if let source {
                if isSuspended { source.resume() }
                source.cancel()
            }
        }
        // 装源：目标集合里还没有源的（新子目录 / 上次打开失败的重试）。
        for path in targets where sources[path] == nil {
            installSourceLocked(for: path)
        }
    }

    /// 收集要观察的目录（queue 上调用）：媒体根 + 已存在子目录，
    /// 深度 ≤ `maxDepth`、数量 ≤ `maxWatchedDirectories`（与曲库扫描
    /// 同一套边界：扫描进不去的目录观察没有意义）。
    private func collectWatchTargetsLocked() -> [String] {
        var targets: [String] = [root.path]

        func walk(_ dir: URL, depth: Int) {
            guard depth < maxDepth else { return }
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in contents.sorted(by: { $0.path < $1.path }) {
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                else { continue }
                let path = url.standardizedFileURL.path
                if !targets.contains(path) { targets.append(path) }
                if targets.count >= Self.maxWatchedDirectories { return }
                walk(url, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return targets
    }

    /// 为单个目录安装事件源（queue 上调用）。
    ///
    /// 打不开（目录刚被删 / 暂不可读）就跳过，留待下次 `resync` 重试。
    private func installSourceLocked(for path: String) {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: queue
        )
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in self?.scheduleFireLocked() }
        sources[path] = source
        // **新建的源自带一次挂起计数**：必须先 resume 激活（事件才开始
        // 派发）；全局挂起期间新装的源再配一次 suspend（与 resume 成对，
        // 释放时挂起计数必须归零，否则 GCD 直接崩溃）。
        source.resume()
        if isSuspended { source.suspend() }
    }

    /// 事件 → 去抖（queue 上调用）：重置计时，0.5 秒静默后只回调一次。
    private func scheduleFireLocked() {
        guard !isStopped, !isSuspended else { return }
        fireWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            self.onChange()
        }
        fireWork = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
