import AlgerKit
import Foundation

/// 网络类目命中项（歌单 / 艺人 / 专辑）。
///
/// 数据来自 OC 的 `OnlineCatalogBridge.swift`（`OnlineCatalogItem`：
/// id / name / detail / picUrl）。这里用 **本地结构** 承接，界面不直接依赖
/// 上游类型，后续上游字段变化时只改这一处映射。
struct CatalogHit: Identifiable, Equatable {
    /// 上游 id（详情页按它取数据：歌单详情 / 专辑曲目 / 艺人热门）。
    var id: Int64
    var name: String
    var detail: String
    var picUrl: String

    init(id: Int64, name: String, detail: String = "", picUrl: String = "") {
        self.id = id
        self.name = name
        self.detail = detail
        self.picUrl = picUrl
    }

    /// 上游条目 → 本地命中项。
    init(item: OnlineCatalogItem) {
        self.init(
            id: item.id,
            name: item.name,
            detail: item.detail,
            picUrl: item.picUrl
        )
    }
}

/// 网络类目类型（对应上游 `OnlineCatalogKind` 的 playlist / artist / album）。
///
/// `rawValue` 是**内部稳定标识**（不改），界面文案用 `displayName`
/// （English-first）。
enum CatalogKind: String, CaseIterable, Identifiable {
    case playlist = "歌单"
    case artist = "艺人"
    case album = "专辑"

    var id: String { rawValue }

    /// 界面文案（English-first；小写形态用于句中拼接）。
    var displayName: String {
        switch self {
        case .playlist: return "Playlist"
        case .artist: return "Artist"
        case .album: return "Album"
        }
    }

    /// 句中使用的类目名（小写）。
    var displayNameLowercased: String {
        displayName.lowercased()
    }

    /// 上游类型（`OnlineCatalogBridge.swift`）。
    var bridgeKind: OnlineCatalogKind {
        switch self {
        case .playlist: return .playlist
        case .artist: return .artist
        case .album: return .album
        }
    }
}

/// 网络类目搜索（歌单 / 艺人 / 专辑）。
///
/// 桥接契约（OC 的 `OnlineCatalogBridge.swift`）：
/// ```swift
/// BridgeService.searchOnlineCatalog(keywords:kind:limit:offset:) async throws -> (items: [OnlineCatalogItem], total: Int)
/// ```
///
/// **能力边界如实呈现**：
/// - 桥接未连接 → 「未接入」；
/// - 桥接里还没有这个方法（Rust 侧 `net.searchCatalog` 已落地；但正在运行
///   的 `AlgerFFI.xcframework` 若是旧构建则不含它）→ 同样按
///   「未接入」呈现，不把内部报错甩给用户，也不显示假结果；
/// - 其余失败 → 显示可读错误。
@MainActor
final class CatalogSearcher: ObservableObject {
    /// 单个类目的结果状态。
    enum State: Equatable {
        case idle
        case loading
        case done(total: Int)
        case failed(String)
        /// 接口尚未接入（**如实说明**，不显示假结果）。
        case unavailable
    }

    /// 一个类目的结果。
    struct Result: Equatable {
        var state: State = .idle
        var hits: [CatalogHit] = []
    }

    /// 桥接服务（未连接时为 nil）。
    var service: BridgeService?

    /// 上游方法尚未在桥接里注册（运行的 `AlgerFFI.xcframework` 为旧构建、
    /// 不含 `net.searchCatalog` 时）。
    private(set) var isUpstreamMissing = false

    /// 各类目的结果（按类目分开，互不覆盖）。
    @Published private(set) var results: [CatalogKind: Result] = [:]

    /// 连续搜索的代数（过期响应丢弃）。
    private var generation = 0

    /// 某类目的结果（没有就是空结果）。
    func result(for kind: CatalogKind) -> Result { results[kind] ?? Result() }

    /// 桥接是否可用（未连接过桥接、或上游方法未落地 → false）。
    var isBridgeAvailable: Bool { service != nil && !isUpstreamMissing }

    /// 搜索一个类目。
    func search(keywords: String, kind: CatalogKind) async {
        let text = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        generation += 1
        let current = generation
        guard !text.isEmpty else {
            results[kind] = Result()
            return
        }
        guard let service else {
            results[kind] = Result(state: .unavailable)
            return
        }
        results[kind] = Result(state: .loading)
        do {
            let result = try await service.searchOnlineCatalog(
                keywords: text,
                kind: kind.bridgeKind,
                limit: 30,
                offset: 0
            )
            guard current == generation else { return } // 过期响应丢弃
            results[kind] = Result(
                state: .done(total: result.total),
                hits: result.items.map { CatalogHit(item: $0) }
            )
        } catch {
            guard current == generation else { return }
            let message = DownloadStore.describe(error)
            if Self.isUnimplemented(message) {
                // 上游方法还没在桥接里注册：按「未接入」呈现，不假装有结果。
                isUpstreamMissing = true
                results[kind] = Result(state: .unavailable)
            } else {
                results[kind] = Result(state: .failed(message))
            }
        }
    }

    /// 清空某个类目的结果。
    func clear(_ kind: CatalogKind) {
        results[kind] = Result()
    }

    /// 桥接里没有这个方法（Rust 侧 `net.searchCatalog` 未落地）时的错误文案特征。
    nonisolated static func isUnimplemented(_ message: String) -> Bool {
        message.contains("未知方法")
    }
}
