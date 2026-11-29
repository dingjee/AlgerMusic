import Foundation

// MARK: - 在线目录（阶段 3：每日推荐 / 收藏专辑 / 歌单·艺人·专辑搜索 / 专辑曲目）

/// 在线目录检索类型（对应桥接 `net.searchCatalog` 的 `kind` 参数）。
public enum OnlineCatalogKind: String {
    case playlist
    case artist
    case album
}

/// 在线目录条目：歌单 / 艺人 / 专辑搜索的统一结果形状。
///
/// 桥接 `net.searchCatalog` 约定：`{"items":[{id,name,detail,picUrl}],"total":n}`。
/// `detail` 的语义随类型而定：歌单 = 描述、专辑 = 艺人名、艺人 = 别名。
public struct OnlineCatalogItem: Identifiable, Equatable {
    public var id: Int64
    public var name: String
    public var detail: String
    public var picUrl: String

    public init(id: Int64, name: String, detail: String, picUrl: String) {
        self.id = id
        self.name = name
        self.detail = detail
        self.picUrl = picUrl
    }

    public static func parse(_ value: Any?) -> OnlineCatalogItem? {
        let dict = JSONValue.dictionary(value)
        guard let id = JSONValue.int64(dict["id"]), id > 0 else { return nil }
        return OnlineCatalogItem(
            id: id,
            name: JSONValue.string(dict["name"]) ?? "Untitled",
            detail: JSONValue.string(dict["detail"]) ?? "",
            picUrl: JSONValue.string(dict["picUrl"]) ?? ""
        )
    }
}

extension BridgeService {
    /// 每日推荐歌曲（`net.dailySongs`，需登录）。
    public func dailyRecommendedSongs() async throws -> [RemoteSong] {
        let response = try await callDictionary("net.dailySongs")
        return JSONValue.array(response["songs"]).compactMap { RemoteSong.parse($0) }
    }

    /// 已收藏专辑（`net.albumSublist` 分页取全，需登录）。
    public func subscribedAlbums() async throws -> [RemoteAlbum] {
        let response = try await callDictionary("net.albumSublist")
        return JSONValue.array(response["albums"]).compactMap { RemoteAlbum.parse($0) }
    }

    /// 在线目录搜索：歌单 / 艺人 / 专辑（`net.searchCatalog`，匿名可用）。
    public func searchOnlineCatalog(
        keywords: String,
        kind: OnlineCatalogKind,
        limit: Int = 30,
        offset: Int = 0
    ) async throws -> (items: [OnlineCatalogItem], total: Int) {
        let response = try await callDictionary(
            "net.searchCatalog",
            params: ["keywords": keywords, "kind": kind.rawValue, "limit": limit, "offset": offset]
        )
        let items = JSONValue.array(response["items"]).compactMap { OnlineCatalogItem.parse($0) }
        return (items, JSONValue.int(response["total"]) ?? items.count)
    }

    /// 专辑曲目（复用既有 `net.albumDetail`，匿名可用）。
    public func albumCatalogSongs(id: Int64) async throws -> [RemoteSong] {
        let response = try await callDictionary("net.albumDetail", params: ["id": id])
        return JSONValue.array(response["songs"]).compactMap { RemoteSong.parse($0) }
    }
}
