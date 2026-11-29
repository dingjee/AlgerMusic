import AlgerKit
import Foundation
import XCTest

/// 本机曲库 **自动刷新** 回归（宿主夹具测试）。
///
/// 覆盖：外部写入 / 移除触发去抖回调、已存在嵌套子目录、新建子目录后
/// `resync` 纳管、无变化不触发、退后台挂起不派发（回前台重扫兜底）、
/// 并发扫描合并且旧结果不覆盖新结果、目录深度与扩展名边界、
/// 非音频文档不入库、默认目录不越过 Downloads。
///
/// 夹具目录：仓库 `.artifacts/library-watch-tests/`（gitignored，clean 清理）。
@MainActor
final class LibraryAutoRefreshTests: XCTestCase {
    /// 从测试源文件路径定位仓库根（native/ios/Tests/AlgerKitTests/*.swift）。
    private func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url = url.deletingLastPathComponent() }
        return url
    }

    /// 建一个独立夹具目录（自动清理）。
    private func makeFixtureDirectory(tag: String) -> URL {
        let dir = repoRoot()
            .appendingPathComponent(".artifacts/library-watch-tests", isDirectory: true)
            .appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func write(_ content: String = "audio", to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: url)
    }

    /// 去抖用短间隔（测试加速）；断言窗口仍给足余量，避免时序抖动。
    private let debounce: TimeInterval = 0.1

    // MARK: - 外部写入 / 移除（Files 同屏修改的模拟）

    func testExternalWriteTriggersDebouncedRescan() async throws {
        let dir = makeFixtureDirectory(tag: "write-add")
        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertTrue(store.tracks.isEmpty, "初始为空（旧快照）")

        let fired = expectation(description: "watcher fires on external write")
        fired.assertForOverFulfill = false
        let watcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { fired.fulfill() }
        watcher.start()

        // 「Files 外置复制」：启动后从外部写入音频文件。
        try write(to: dir.appendingPathComponent("周杰伦 - 晴天.mp3"))
        await fulfillment(of: [fired], timeout: 3)
        watcher.stop()

        // 回调语义 = 触发重扫：扫完新文件可见、可播（媒体库与搜索同一 store）。
        await store.rescan()
        XCTAssertEqual(store.tracks.count, 1)
        XCTAssertEqual(store.tracks.first?.name, "晴天")
        XCTAssertEqual(store.searchLocal("晴天").songs.count, 1)
    }

    func testExternalRemovalTriggersRescan() async throws {
        let dir = makeFixtureDirectory(tag: "write-remove")
        let file = dir.appendingPathComponent("陈奕迅 - 富士山下.flac")
        try write(to: file)
        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertEqual(store.tracks.count, 1)

        let fired = expectation(description: "watcher fires on external removal")
        fired.assertForOverFulfill = false
        let watcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { fired.fulfill() }
        watcher.start()

        // 「Files 外置删除」：旧快照必须让位（不能留着已删文件）。
        try FileManager.default.removeItem(at: file)
        await fulfillment(of: [fired], timeout: 3)
        watcher.stop()

        await store.rescan()
        XCTAssertTrue(store.tracks.isEmpty, "移除后旧快照不能残留")
    }

    // MARK: - 已存在子目录 / 新建子目录

    func testChangeInExistingNestedSubdirectoryFires() async throws {
        let dir = makeFixtureDirectory(tag: "nested-existing")
        try write(to: dir.appendingPathComponent("叶惠美/周杰伦 - 晴天.mp3"))
        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertEqual(store.tracks.count, 1)

        let fired = expectation(description: "watcher fires for change inside existing subdir")
        fired.assertForOverFulfill = false
        let watcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { fired.fulfill() }
        watcher.start()

        // 写进 **启动时就已存在** 的子目录（观察集合必须包含它）。
        try write(to: dir.appendingPathComponent("叶惠美/周杰伦 - 稻香.mp3"))
        await fulfillment(of: [fired], timeout: 3)
        watcher.stop()

        await store.rescan()
        XCTAssertEqual(store.tracks.count, 2)
        XCTAssertEqual(store.tracks.first?.album, "叶惠美", "第一层子目录仍是专辑")
    }

    func testNewSubdirectoryIsWatchedAfterResync() async throws {
        let dir = makeFixtureDirectory(tag: "nested-new")
        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertTrue(store.tracks.isEmpty)

        // 阶段 1：启动后新建子目录 → **媒体根** 事件触发（无轮询也能感知）。
        let rootFired = expectation(description: "root fires on new subdirectory")
        rootFired.assertForOverFulfill = false
        let rootWatcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { rootFired.fulfill() }
        rootWatcher.start()
        let subdir = dir.appendingPathComponent("新专辑", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        try write(to: subdir.appendingPathComponent("周杰伦 - 晴天.mp3"))
        await fulfillment(of: [rootFired], timeout: 3)
        rootWatcher.stop()

        // 阶段 2：重扫 + resync（AppModel.rescanLocalLibrary 的固定顺序）。
        // 此后「启动时还不存在」的子目录必须在观察集合里。
        await store.rescan()
        let subdirFired = expectation(description: "new subdir fires after resync")
        subdirFired.assertForOverFulfill = false
        let subWatcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { subdirFired.fulfill() }
        subWatcher.start()  // start/resync 会把已存在的新子目录纳入观察
        try write(to: subdir.appendingPathComponent("周杰伦 - 稻香.mp3"))
        await fulfillment(of: [subdirFired], timeout: 3)
        subWatcher.stop()

        await store.rescan()
        XCTAssertEqual(store.tracks.count, 2)
        XCTAssertEqual(store.tracks.first?.album, "新专辑")
    }

    // MARK: - 无变化 / 退后台挂起

    func testNoChangeDoesNotFire() async throws {
        let dir = makeFixtureDirectory(tag: "no-change")
        try write(to: dir.appendingPathComponent("周杰伦 - 晴天.mp3"))

        let fired = expectation(description: "watcher must NOT fire without changes")
        fired.isInverted = true
        let watcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { fired.fulfill() }
        watcher.start()

        // 无任何写入：观察器不得自行派发（无轮询）。
        await fulfillment(of: [fired], timeout: 1.0)
        watcher.stop()
    }

    func testSuspendStopsDeliveryAndRescanCatchesUp() async throws {
        let dir = makeFixtureDirectory(tag: "suspend")
        let store = LocalLibraryStore(directory: dir)
        await store.rescan()
        XCTAssertTrue(store.tracks.isEmpty)

        let fired = expectation(description: "watcher must NOT fire while suspended")
        fired.isInverted = true
        let watcher = MediaDirectoryWatcher(
            directory: dir,
            maxDepth: LocalLibraryStore.maxScanDepth,
            debounceInterval: debounce
        ) { fired.fulfill() }
        watcher.start()

        // 退后台：挂起后写入不派发（后台观察暂停）。
        watcher.suspend()
        try write(to: dir.appendingPathComponent("周杰伦 - 晴天.mp3"))
        await fulfillment(of: [fired], timeout: 0.8)

        // 回前台兜底语义（applicationDidBecomeActive）：恢复观察 + 全量重扫，
        // 后台错过的变化落地 —— 不依赖事件是否补发。
        watcher.resume()
        await store.rescan()
        XCTAssertEqual(store.tracks.count, 1, "回前台重扫必须兜住挂起期间的变化")
        watcher.stop()
    }

    // MARK: - 并发扫描合并

    func testConcurrentRescansMergeWithoutStaleOverwrite() async throws {
        let dir = makeFixtureDirectory(tag: "merge")
        let filePath = dir.appendingPathComponent("周杰伦 - 晴天.mp3").standardizedFileURL.path
        try write(to: URL(fileURLWithPath: filePath))

        let taskA = try XCTUnwrap(DownloadTask.parse([
            "id": NSNumber(value: Int64(1)),
            "name": "晴天A",
            "artist": "周杰伦",
            "path": filePath,
            "percent": 100,
            "status": "done",
        ]))
        let taskB = try XCTUnwrap(DownloadTask.parse([
            "id": NSNumber(value: Int64(2)),
            "name": "晴天B",
            "artist": "周杰伦",
            "path": filePath,
            "percent": 100,
            "status": "done",
        ]))

        let store = LocalLibraryStore(directory: dir)
        async let first: Void = store.rescan(metadata: [taskA])
        async let second: Void = store.rescan(metadata: [taskB])
        _ = await (first, second)

        // 最终状态必须与 **某一个** 元数据集完全一致（不混搭、无旧覆盖新）；
        // 合并保证最后一次落地的是最新请求的结果。
        let track = try XCTUnwrap(store.tracks.first)
        let consistent =
            (track.songID == 1 && track.name == "晴天A")
            || (track.songID == 2 && track.name == "晴天B")
        XCTAssertTrue(consistent, "并发扫描合并后必须是一致的单份结果：id=\(track.songID ?? -1) name=\(track.name)")
        XCTAssertEqual(store.tracks.count, 1)
    }

    // MARK: - 深度 / 扩展名边界

    func testScanDepthBoundaryAndNonAudioDocuments() async throws {
        let dir = makeFixtureDirectory(tag: "boundary")
        // 深度 4（相对根）：在扫描上限内 → 入库。
        try write(to: dir.appendingPathComponent("a/b/c/d/周杰伦 - 晴天.mp3"))
        // 深度 5：超出上限 → 不入库。
        try write(to: dir.appendingPathComponent("a/b/c/d/e/周杰伦 - 稻香.mp3"))
        // 非音频文档（歌词 / 封面 / 说明）：不入库（只认音频扩展名）。
        try write("lyrics", to: dir.appendingPathComponent("歌词.txt"))
        try write("cover", to: dir.appendingPathComponent("封面.pdf"))
        try write("notes", to: dir.appendingPathComponent("说明.docx"))
        // 隐藏文件：扫描跳过。
        try write("dot", to: dir.appendingPathComponent(".隐藏.mp3"))

        let store = LocalLibraryStore(directory: dir)
        await store.rescan()

        XCTAssertEqual(store.tracks.count, 1, "只收深度 ≤ 4 的音频文件")
        XCTAssertEqual(store.tracks.first?.name, "晴天")
    }

    func testDefaultDirectoryStaysInsideDownloadsSubfolder() throws {
        let dir = try XCTUnwrap(LocalLibraryStore.defaultDirectory())
        XCTAssertEqual(dir.lastPathComponent, "Downloads", "扫描根必须是 Documents/Downloads")
        let parent = dir.deletingLastPathComponent().standardizedFileURL.path
        let docs = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).standardizedFileURL.path
        XCTAssertEqual(parent, docs, "默认目录必须直接位于 Documents 下（不是沙盒根 / 外部目录）")
    }
}
