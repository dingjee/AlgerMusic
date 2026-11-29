import Foundation

/// 下载服务协议（生产实现 = 桥接；测试用假实现）。
///
/// 抽成协议是为了让「尝试 ↔ 桥接响应」的顺序可以 **被测试**（见
/// `DownloadStore`）。
public protocol DownloadServicing {
    func downloadTasks() async throws -> [DownloadTask]
    func enqueueDownload(song: RemoteSong, directory: String?) async throws
    /// 带 **目标歌单** 的入队（`dl.enqueue` 的 `targets`）。
    func enqueueDownload(song: RemoteSong, directory: String?, targets: [String]) async throws
    /// 带 **封面请求** 的入队（**opt-in**：下载完成后把封面嵌进音频文件）。
    ///
    /// `artwork = nil` → 不嵌封面（既有行为不变）。
    func enqueueDownload(
        song: RemoteSong,
        directory: String?,
        targets: [String],
        artwork: ArtworkRequest?
    ) async throws
    func retryDownload(id: Int64) async throws
    func clearDownloads() async throws
    func downloadStatus() async throws -> DownloadQueueStatus
}

public extension DownloadServicing {
    /// **默认实现兼容旧假服务**：不认 `targets` 的实现退化成普通入队
    /// （目标歌单仍由 iOS 侧持久化意图兜底），因此既有测试与调用点
    /// 不用改也能继续编译。
    func enqueueDownload(song: RemoteSong, directory: String?, targets: [String]) async throws {
        try await enqueueDownload(song: song, directory: directory)
    }

    /// **默认实现兼容旧假服务**：不认封面的实现退化成普通入队
    /// （封面只是增强，音频照常下载）。
    func enqueueDownload(
        song: RemoteSong,
        directory: String?,
        targets: [String],
        artwork: ArtworkRequest?
    ) async throws {
        try await enqueueDownload(song: song, directory: directory, targets: targets)
    }
}

/// 桥接服务（FFI 传输）：把协议方法包成类型化调用。
///
/// 方法名 / 参数 / 响应结构与 macOS stdio 版 **完全一致**（同一个 Rust
/// dispatch），差别只在传输层。
public final class BridgeService {
    private let client: FFIClient

    public init(client: FFIClient) {
        self.client = client
    }

    /// 调用并要求响应是字典。
    public func callDictionary(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        let response = try await client.call(method, params: params)
        return JSONValue.dictionary(response)
    }

    // MARK: - 会话 / 账号

    public func sessionSnapshot() async throws -> SessionSnapshot {
        SessionSnapshot.parse(try await callDictionary("session.snapshot"))
    }

    /// 校验 Cookie（**不落盘**；校验成功后再调 `setCookie`）。
    public func verifyCookie(_ cookie: String) async throws -> AccountInfo {
        let response = try await client.call("session.verifyCookie", params: ["cookie": cookie])
        guard let account = AccountInfo.parse(response) else {
            throw FFIClientError.bridge(code: "Decode", message: "Invalid account information")
        }
        return account
    }

    /// 提交 Cookie（桥接先校验，落盘成功后才替换会话）。
    public func setCookie(_ cookie: String) async throws {
        _ = try await client.call("session.setCookie", params: ["cookie": cookie])
    }

    /// 注销。
    @discardableResult
    public func logout() async throws -> Bool {
        let response = try await client.call("session.logout")
        return (response as? NSNumber)?.boolValue ?? false
    }

    /// 更新设置（音质 / 音源 / 下载目录）。
    public func updateSettings(
        quality: String? = nil,
        sources: [String]? = nil,
        downloadDirectory: String? = nil
    ) async throws {
        var params: [String: Any] = [:]
        if let quality { params["quality"] = quality }
        if let sources { params["sources"] = sources }
        if let downloadDirectory { params["downloadDir"] = downloadDirectory }
        guard !params.isEmpty else { return }
        _ = try await client.call("session.updateSettings", params: params)
    }

    public func account() async throws -> AccountInfo? {
        AccountInfo.parse(try await client.call("net.account"))
    }

    // MARK: - 搜索 / 播放

    /// 统一搜索（网络部分）。
    public func searchSongs(
        keywords: String,
        limit: Int = 30,
        offset: Int = 0
    ) async throws -> (songs: [RemoteSong], total: Int) {
        let response = try await callDictionary(
            "net.search",
            params: ["keywords": keywords, "limit": limit, "offset": offset]
        )
        let songs = JSONValue.array(response["songs"]).compactMap { RemoteSong.parse($0) }
        return (songs, JSONValue.int(response["total"]) ?? songs.count)
    }

    /// 解析可播放地址（优先网易源，失败回退第三方源）。
    ///
    /// - `bestAvailable`：交给桥接自行挑选 **当前可得的最佳音源**
    ///   （C 侧契约；旧桥接忽略该参数，行为不变）；
    /// - `excludeSources`：需要「换下一个音源」时排除已试过的音源
    ///   （C 侧契约；空数组 = 不排除）。
    public func resolve(
        song: RemoteSong,
        bestAvailable: Bool = true,
        excludeSources: [String] = []
    ) async throws -> ResolvedAudio {
        var params: [String: Any] = [
            "song": song.bridgePayload,
            "bestAvailable": bestAvailable,
        ]
        if !excludeSources.isEmpty {
            params["excludeSources"] = excludeSources
        }
        let response = try await client.call("src.resolve", params: params)
        guard let audio = ResolvedAudio.parse(response) else {
            throw FFIClientError.bridge(code: "Business", message: "No playable source found")
        }
        return audio
    }

    // MARK: - 下载

    /// 入队下载（`dir` 省略时用会话里的下载目录）。
    ///
    /// - `targets`：目标歌单 id 列表（Rust 侧随任务持久化，跨重启保留）；
    /// - `bestAvailable`：同 `resolve`（C 侧契约）。
    public func enqueueDownload(
        song: RemoteSong,
        directory: String?,
        targets: [String]
    ) async throws {
        try await enqueueDownload(song: song, directory: directory, targets: targets, artwork: nil)
    }

    /// 入队下载（**带封面请求**）。
    ///
    /// **显式 opt-in**：只有这里带 `embedArtwork` 时，桥接才会在音频
    /// 落位前把封面嵌进文件；不传 `artwork` → 行为与旧版完全一致
    /// （macOS / Tauri 的下载链路不受影响）。
    public func enqueueDownload(
        song: RemoteSong,
        directory: String?,
        targets: [String],
        artwork: ArtworkRequest?
    ) async throws {
        var params: [String: Any] = [
            "song": song.bridgePayload,
            "bestAvailable": true,
        ]
        if let directory { params["dir"] = directory }
        if !targets.isEmpty { params["targets"] = targets }
        if let artwork, artwork.isUsable {
            params["embedArtwork"] = true
            if let url = artwork.url { params["artworkUrl"] = url.absoluteString }
            if let albumID = artwork.albumID { params["albumId"] = albumID }
        }
        _ = try await client.call("dl.enqueue", params: params)
    }

    public func downloadTasks() async throws -> [DownloadTask] {
        let response = try await callDictionary("dl.list")
        return JSONValue.array(response["tasks"]).compactMap { DownloadTask.parse($0) }
    }

    public func retryDownload(id: Int64) async throws {
        _ = try await client.call("dl.retry", params: ["id": id, "bestAvailable": true])
    }

    public func clearDownloads() async throws {
        _ = try await client.call("dl.clear")
    }

    /// 队列健康状态（`dl.status`）：载入问题 / 最近落盘错误。
    public func downloadStatus() async throws -> DownloadQueueStatus {
        let response = try await callDictionary("dl.status")
        return DownloadQueueStatus(
            available: JSONValue.bool(response["available"]) ?? false,
            loadIssue: JSONValue.string(response["loadIssue"]),
            lastError: JSONValue.string(response["lastError"])
        )
    }

    // MARK: - 标签

    /// 本机文件的 **内嵌封面**（桥接 `tags.artwork`；base64 → Data）。
    ///
    /// AVFoundation 读不到时的兜底（例如 MP3 的 ID3 APIC 帧）。
    /// 文件没有内嵌封面 → 明确报错（调用方按「没有图」处理）。
    public func localArtwork(path: String) async throws -> Data {
        let response = try await callDictionary("tags.artwork", params: ["path": path])
        guard let base64 = JSONValue.string(response["base64"]), !base64.isEmpty else {
            throw FFIClientError.bridge(code: "Business", message: "The file has no embedded cover")
        }
        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else {
            throw FFIClientError.bridge(code: "Decode", message: "The embedded cover is not valid data")
        }
        return data
    }
}

extension BridgeService: DownloadServicing {
    /// 普通入队（不带目标歌单）。
    public func enqueueDownload(song: RemoteSong, directory: String?) async throws {
        try await enqueueDownload(song: song, directory: directory, targets: [])
    }
}

/// 下载队列健康状态。
public struct DownloadQueueStatus: Equatable {
    /// 队列是否可用。
    public var available: Bool
    /// 载入问题（downloads.json 损坏等）。
    public var loadIssue: String?
    /// 最近一次落盘错误。
    public var lastError: String?

    public init(available: Bool, loadIssue: String?, lastError: String?) {
        self.available = available
        self.loadIssue = loadIssue
        self.lastError = lastError
    }

    /// 面向用户的可读问题（没有就是 nil）。
    public var issue: String? {
        if let loadIssue, !loadIssue.isEmpty { return loadIssue }
        if let lastError, !lastError.isEmpty { return lastError }
        return nil
    }
}
