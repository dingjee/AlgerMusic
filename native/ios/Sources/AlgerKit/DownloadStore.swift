import Combine
import Foundation

/// 下载中心：桥接 `dl.*` + `ev:"dl"` 事件。
///
/// - 事件驱动刷新（进度 / 状态变化）；
/// - 任务列表供「下载」页展示；完成后可直接播放本地文件。
@MainActor
public final class DownloadStore: ObservableObject {
    @Published public private(set) var tasks: [DownloadTask] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var lastError: String?

    private let service: BridgeService
    private var observer: ((String, [String: Any]) -> Void)?

    public init(service: BridgeService) {
        self.service = service
    }

    /// 订阅桥接下载事件（应用启动时调用一次）。
    public func startObserving(client: FFIClient) {
        guard observer == nil else { return }
        let handler: (String, [String: Any]) -> Void = { [weak self] name, _ in
            guard name == "dl" else { return }
            Task { await self?.refresh() }
        }
        observer = handler
        client.onEvent(handler)
    }

    public func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            tasks = try await service.downloadTasks()
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// 入队下载（成功后刷新列表）。
    public func enqueue(song: RemoteSong, directory: String?, excluding sources: [String] = []) async -> Bool {
        do {
            try await service.enqueueDownload(song: song, directory: directory, excluding: sources)
            lastError = nil
            await refresh()
            return true
        } catch {
            lastError = Self.describe(error)
            return false
        }
    }

    public func retry(id: Int64, excluding sources: [String] = []) async {
        do {
            try await service.retryDownload(id: id, excluding: sources)
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
        await refresh()
    }

    /// 已完成任务的本地文件 URL（存在才返回）。
    public func localURL(for task: DownloadTask) -> URL? {
        guard task.isDone, !task.path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: task.path)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let documentsIndex = url.pathComponents.lastIndex(of: "Documents"),
              let documents = try? ContainerPaths.downloadsDirectory().deletingLastPathComponent()
        else { return nil }
        let relative = url.pathComponents.dropFirst(documentsIndex + 1)
        guard !relative.isEmpty, !relative.contains("..") else { return nil }
        let current = relative.reduce(documents) { $0.appendingPathComponent($1) }
        return FileManager.default.fileExists(atPath: current.path) ? current : nil
    }

    public func deleteDownloadedFile(for task: DownloadTask, in directory: URL) throws {
        guard let url = localURL(for: task) else { return }
        try Self.deleteOwnedFile(at: url, in: directory)
    }

    static func deleteOwnedFile(at url: URL, in directory: URL) throws {
        let root = directory.resolvingSymlinksInPath().pathComponents
        let file = url.resolvingSymlinksInPath().pathComponents
        do {
            let rootValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true,
                  file.count > root.count, file.starts(with: root),
                  values.isRegularFile == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileWriteNoPermission)
            }
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            // The file was already removed in Files.
        }
    }

    /// 错误转可读文案（界面直接显示）。
    public static func describe(_ error: Error) -> String {
        if let e = error as? FFIClientError { return e.errorDescription ?? String(describing: error) }
        return error.localizedDescription
    }
}
