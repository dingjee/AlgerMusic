import Foundation

// MARK: - 动态音源（数据式 manifest）与最佳候选解析
//
// 独立 BridgeService 扩展：既有 `BridgeService.swift` / `BridgeModels.swift`
// 不动。协议对应桥接侧 `src.customSources.*` 与 `bestAvailable` 参数：
// - 动态音源 = 版本化、数据驱动的 HTTPS JSON 音源（generic 单端点协议 /
//   meting 服务端协议），固定协议请求、绝不远程执行 JS，绝不外发网易云
//   Cookie；
// - `resolveBest` 走 `src.resolve` + `bestAvailable:true`：有限延时内并行
//   候选、按可核验质量择优；`response.source` 是稳定 id（`netease` / 内置
//   音源名 / 动态音源 id），播放失败后原样回传 `excludeSources` 重试。

/// 动态音源能力声明。`download` 仅表示端点会返回可保存的音频字节，
/// **不代表第三方下载授权**（界面不得暗示版权许可）。
///
/// **默认**：可解析（可流播）、**不可下载** —— 未知来源默认可流播，
/// 只有显式声明 `download: true` 才允许参与下载。
public struct CustomSourceCapabilities: Equatable {
    public var search: Bool
    public var resolve: Bool
    public var download: Bool

    public init(search: Bool = false, resolve: Bool = true, download: Bool = false) {
        self.search = search
        self.resolve = resolve
        self.download = download
    }

    static func parse(_ value: Any?) -> CustomSourceCapabilities {
        let dict = JSONValue.dictionary(value)
        return CustomSourceCapabilities(
            search: JSONValue.bool(dict["search"]) ?? false,
            resolve: JSONValue.bool(dict["resolve"]) ?? true,
            // 缺字段 = 未声明 = **不允许下载**（未知来源默认可流播）。
            download: JSONValue.bool(dict["download"]) ?? false
        )
    }
}

/// 一个动态音源条目（桥接回显版：敏感请求头只回名称、不回值）。
public struct CustomSourceEntry: Equatable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// `generic`（单端点 JSON 协议）或 `meting`（Meting 服务端协议）。
    public var proto: String
    public var baseUrl: String
    /// meting 的 `server` 参数（如 `netease`）。
    public var server: String
    /// generic 的响应取值路径（如 `data.url`）。
    public var responseUrlPath: String
    public var capabilities: CustomSourceCapabilities
    /// 自定义请求头名称（值由桥接持有，不回显）。
    public var headerNames: [String]

    public init(
        id: String,
        name: String,
        enabled: Bool = true,
        proto: String = "meting",
        baseUrl: String,
        server: String = "netease",
        responseUrlPath: String = "",
        capabilities: CustomSourceCapabilities = CustomSourceCapabilities(),
        headerNames: [String] = []
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.proto = proto
        self.baseUrl = baseUrl
        self.server = server
        self.responseUrlPath = responseUrlPath
        self.capabilities = capabilities
        self.headerNames = headerNames
    }

    /// 是否 **允许参与下载**（未知来源默认可流播、不可下载）。
    public var allowsDownload: Bool {
        enabled && capabilities.download
    }

    /// 是否 **可用于播放**（解析能力）。
    public var allowsPlayback: Bool {
        enabled && capabilities.resolve
    }

    public static func parse(_ value: Any?) -> CustomSourceEntry? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.string(dict["id"]), !id.isEmpty else { return nil }
        return CustomSourceEntry(
            id: id,
            name: JSONValue.string(dict["name"]) ?? id,
            enabled: JSONValue.bool(dict["enabled"]) ?? true,
            proto: JSONValue.string(dict["protocol"]) ?? "generic",
            baseUrl: JSONValue.string(dict["baseUrl"]) ?? "",
            server: JSONValue.string(dict["server"]) ?? "",
            responseUrlPath: JSONValue.string(dict["responseUrlPath"]) ?? "",
            capabilities: CustomSourceCapabilities.parse(dict["capabilities"]),
            // 桥接回显的 headers 是名称数组；兼容对象形态（本地构造用）。
            headerNames: (dict["headers"] as? [Any]) != nil
                ? JSONValue.stringArray(dict["headers"])
                : JSONValue.dictionary(dict["headers"]).keys.sorted()
        )
    }

    /// 新增/更新音源时的协议参数。
    func bridgePayload() -> [String: Any] {
        var payload: [String: Any] = [
            "id": id,
            "name": name,
            "enabled": enabled,
            "protocol": proto,
            "baseUrl": baseUrl,
            "capabilities": [
                "search": capabilities.search,
                "resolve": capabilities.resolve,
                "download": capabilities.download,
            ],
        ]
        if !server.isEmpty { payload["server"] = server }
        if !responseUrlPath.isEmpty { payload["responseUrlPath"] = responseUrlPath }
        return payload
    }
}

/// 动态音源总览（`src.customSources.list`）。
public struct CustomSourcesOverview: Equatable {
    public var version: Int
    public var updatedAt: Date?
    public var sources: [CustomSourceEntry]
    public var loadIssue: String?
    public var rollbackAvailable: Bool

    public static func parse(_ value: Any?) -> CustomSourcesOverview {
        let dict = JSONValue.dictionary(value)
        let updatedMs = JSONValue.int64(dict["updatedAt"]) ?? 0
        return CustomSourcesOverview(
            version: JSONValue.int(dict["version"]) ?? 1,
            updatedAt: updatedMs > 0 ? Date(timeIntervalSince1970: TimeInterval(updatedMs) / 1000) : nil,
            sources: JSONValue.array(dict["sources"]).compactMap { CustomSourceEntry.parse($0) },
            loadIssue: JSONValue.string(dict["loadIssue"]),
            rollbackAvailable: JSONValue.bool(dict["rollbackAvailable"]) ?? false
        )
    }
}

/// `src.customSources.verify` 的实测结果。
public struct CustomSourceVerification: Equatable {
    public var id: String
    public var ok: Bool
    public var br: Int
    public var size: Int
    public var format: String
    public var detail: String

    public init(id: String, ok: Bool, br: Int, size: Int, format: String, detail: String) {
        self.id = id
        self.ok = ok
        self.br = br
        self.size = size
        self.format = format
        self.detail = detail
    }

    public static func parse(_ value: Any?) -> CustomSourceVerification {
        let dict = JSONValue.dictionary(value)
        return CustomSourceVerification(
            id: JSONValue.string(dict["id"]) ?? "",
            ok: JSONValue.bool(dict["ok"]) ?? false,
            br: JSONValue.int(dict["br"]) ?? 0,
            size: JSONValue.int(dict["size"]) ?? 0,
            format: JSONValue.string(dict["format"]) ?? "",
            detail: JSONValue.string(dict["detail"]) ?? ""
        )
    }
}

/// 动态音源搜索命中（meting 协议，best-effort）。
public struct CustomSourceSearchHit: Equatable, Identifiable {
    public var id: String
    public var name: String
    public var artist: String
    public var album: String
    public var picUrl: String
    public var url: String

    public static func parse(_ value: Any?) -> CustomSourceSearchHit? {
        let dict = JSONValue.dictionary(value)
        guard let name = JSONValue.string(dict["name"]), !name.isEmpty else { return nil }
        return CustomSourceSearchHit(
            id: JSONValue.string(dict["id"]) ?? "",
            name: name,
            artist: JSONValue.string(dict["artist"]) ?? "",
            album: JSONValue.string(dict["album"]) ?? "",
            picUrl: JSONValue.string(dict["picUrl"]) ?? "",
            url: JSONValue.string(dict["url"]) ?? ""
        )
    }
}

/// 最佳候选（`bestAvailable` 解析的通过验证候选，附实测格式/音质）。
public struct ResolvedCandidate: Equatable {
    public var url: String
    public var br: Int
    public var size: Int
    public var format: String
    /// 稳定 source id（`netease` / 内置音源名 / 动态音源 id）。
    public var source: String
    public var sourceLabel: String
    public var thirdParty: Bool

    public static func parse(_ value: Any?) -> ResolvedCandidate? {
        let dict = JSONValue.dictionary(value)
        guard let url = JSONValue.string(dict["url"]), !url.isEmpty else { return nil }
        return ResolvedCandidate(
            url: url,
            br: JSONValue.int(dict["br"]) ?? 0,
            size: JSONValue.int(dict["size"]) ?? 0,
            format: JSONValue.string(dict["format"]) ?? "",
            source: JSONValue.string(dict["source"]) ?? "",
            sourceLabel: JSONValue.string(dict["sourceLabel"]) ?? "",
            thirdParty: JSONValue.bool(dict["thirdParty"]) ?? true
        )
    }
}

/// `src.resolve` + `bestAvailable` 的结果（含候选清单与择优说明）。
public struct ResolvedBestAudio: Equatable {
    public var url: String
    public var br: Int
    public var size: Int
    public var format: String
    public var source: String
    public var sourceLabel: String
    public var thirdParty: Bool
    public var note: String?
    public var candidates: [ResolvedCandidate]

    public static func parse(_ value: Any?) -> ResolvedBestAudio? {
        let dict = JSONValue.dictionary(value)
        guard let url = JSONValue.string(dict["url"]), !url.isEmpty else { return nil }
        return ResolvedBestAudio(
            url: url,
            br: JSONValue.int(dict["br"]) ?? 0,
            size: JSONValue.int(dict["size"]) ?? 0,
            format: JSONValue.string(dict["format"]) ?? "",
            source: JSONValue.string(dict["source"]) ?? "",
            sourceLabel: JSONValue.string(dict["sourceLabel"]) ?? "",
            thirdParty: JSONValue.bool(dict["thirdParty"]) ?? false,
            note: JSONValue.string(dict["note"]),
            candidates: JSONValue.array(dict["candidates"]).compactMap { ResolvedCandidate.parse($0) }
        )
    }
}

extension BridgeService {
    /// 最佳候选解析（播放用途）：`src.resolve` + `bestAvailable:true`。
    ///
    /// `excludeSources` 接收上一轮 `ResolvedBestAudio.source`（稳定 id，含
    /// `netease`），用于实际播放失败后排除坏源重试。
    public func resolveBest(song: RemoteSong, excludeSources: [String] = []) async throws -> ResolvedBestAudio {
        var params: [String: Any] = [
            "song": song.bridgePayload,
            "bestAvailable": true,
        ]
        if !excludeSources.isEmpty { params["excludeSources"] = excludeSources }
        let response = try await callDictionary("src.resolve", params: params)
        guard let resolved = ResolvedBestAudio.parse(response) else {
            throw NSError(
                domain: "AlgerKit.SourceBridge",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid best-resolve response"]
            )
        }
        return resolved
    }

    /// 动态音源总览。
    public func customSources() async throws -> CustomSourcesOverview {
        let response = try await callDictionary("src.customSources.list")
        return CustomSourcesOverview.parse(response)
    }

    /// 添加动态音源（校验失败时桥接返回明确错误）。
    @discardableResult
    public func addCustomSource(_ entry: CustomSourceEntry) async throws -> CustomSourceEntry {
        let response = try await callDictionary("src.customSources.add", params: entry.bridgePayload())
        guard let added = CustomSourceEntry.parse(response["source"]) else {
            throw NSError(domain: "AlgerKit.SourceBridge", code: 2, userInfo: nil)
        }
        return added
    }

    /// 启停动态音源（不触碰敏感请求头）。
    public func setCustomSourceEnabled(id: String, enabled: Bool) async throws {
        try await callDictionary("src.customSources.setEnabled", params: ["id": id, "enabled": enabled])
    }

    /// 删除动态音源。
    public func removeCustomSource(id: String) async throws {
        try await callDictionary("src.customSources.remove", params: ["id": id])
    }

    /// 从 HTTPS JSON manifest 刷新动态音源；失败保留现配置。
    @discardableResult
    public func refreshCustomSources(url: String) async throws -> Int {
        let response = try await callDictionary("src.customSources.refresh", params: ["url": url])
        return JSONValue.int(response["count"]) ?? 0
    }

    /// 回退到最近可用配置。
    @discardableResult
    public func rollbackCustomSources() async throws -> CustomSourcesOverview {
        let response = try await callDictionary("src.customSources.rollback")
        return CustomSourcesOverview.parse([
            "version": response["version"] ?? 1,
            "sources": response["sources"] ?? [],
            "rollbackAvailable": true,
        ])
    }

    /// 实测验证一个动态音源（解析 + 探测一条真实链路）。
    public func verifyCustomSource(id: String) async throws -> CustomSourceVerification {
        let response = try await callDictionary("src.customSources.verify", params: ["id": id])
        return CustomSourceVerification.parse(response)
    }

    /// 通过动态音源搜索（仅声明了 search 能力的 meting 音源）。
    public func searchCustomSource(id: String, keywords: String, limit: Int = 20) async throws -> [CustomSourceSearchHit] {
        let response = try await callDictionary(
            "src.customSources.search",
            params: ["id": id, "keywords": keywords, "limit": limit]
        )
        return JSONValue.array(response["hits"]).compactMap { CustomSourceSearchHit.parse($0) }
    }
}
