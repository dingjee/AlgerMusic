import Foundation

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
    public var params: [String: String]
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
        params: [String: String] = [:],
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
        self.params = params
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
            params: dict["params"] as? [String: String] ?? [:],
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
        if !params.isEmpty { payload["params"] = params }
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

extension BridgeService {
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
        _ = try await callDictionary("src.customSources.setEnabled", params: ["id": id, "enabled": enabled])
    }

    /// 删除动态音源。
    public func removeCustomSource(id: String) async throws {
        _ = try await callDictionary("src.customSources.remove", params: ["id": id])
    }

}
