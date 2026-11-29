import AlgerKit
import Foundation

// MARK: - 在线搜索模型（搜索页「下方」）

/// 一个关键词同时查 **歌曲（`net.search`）+ 歌单 / 艺人 / 专辑
/// （`net.searchCatalog`）**：四路请求并行推进、互不阻塞，各自有独立的
/// 加载 / 失败 / 重试状态；连续搜索按「全局查询代数 + 区内代数」丢弃
/// 过期响应（重试单个区不会误杀其他区的新鲜结果）。
///
/// - 查本地不经过这里（`LocalLibraryStore.searchLocal` 同步过滤，完全
///   离线可用），网络失败不会影响本机结果；
/// - 断网时全部区标注 `.offline`（恢复联网后由页面重跑）；桥接未连接
///   标注 `.unavailable`；
/// - 旧构建的 `AlgerFFI.xcframework` 未注册 `net.searchCatalog` →
///   对应区按「未接入」呈现（识别 `未知方法`，不显示假结果）；
/// - 「查看全部」按 offset 续拉到 total（封顶 `viewAllCap`，防止超大
///   结果一次拉爆）。
@MainActor
final class OnlineSearchModel: ObservableObject {
    /// 单区阶段（失败保留已加载的部分结果，重试后继续补全）。
    enum Phase: Equatable {
        case idle
        case loading
        case offline
        /// 桥接未连接或旧构建缺方法（如实说明）。
        case unavailable
        case done
        case failed(String)
    }

    struct KindState: Equatable {
        var phase: Phase = .idle
        /// 上游报告的总命中数（-1 = 未知）。
        var total = -1
        /// 已加载到 total（或达到查看全部上限）。
        var isComplete = false
    }

    /// 搜索结果里的在线区（歌曲 + 歌单 / 艺人 / 专辑）。
    enum Section: CaseIterable {
        case songs, playlist, artist, album

        /// 歌单 / 艺人 / 专辑对应的类目（歌曲没有）。
        var catalogKind: CatalogKind? {
            switch self {
            case .songs: return nil
            case .playlist: return .playlist
            case .artist: return .artist
            case .album: return .album
            }
        }
    }

    /// 「查看全部」的单区加载上限（搜索场景超过这个量的意义有限）。
    static let viewAllCap = 100
    /// 每页加载数（首屏与续拉同页大小）。
    static let pageSize = 20

    // 歌曲
    @Published private(set) var songs: [RemoteSong] = []
    @Published private(set) var songsState = KindState()

    // 歌单 / 艺人 / 专辑
    @Published private(set) var hits: [CatalogKind: [CatalogHit]] = [:]
    @Published private(set) var kindStates: [CatalogKind: KindState] = [:]

    /// 全局查询代数（新查询使所有在途响应过期）。
    private var queryGeneration = 0
    /// 区内代数（单个区重试只过期自己的旧响应）。key 见 `sectionKey`。
    private var sectionGenerations: [String: Int] = [:]
    /// 在途任务（新查询 / 重试前先取消旧任务）。
    private var tasks: [String: Task<Void, Never>] = [:]

    /// 区的代数桶 key（歌曲独立；三个类目用类目 rawValue）。
    private func sectionKey(_ section: Section) -> String {
        section.catalogKind?.rawValue ?? "songs"
    }

    /// 是否处于「恢复联网后需要自动重跑」的状态（有离线 / 失败的区）。
    var needsOnlineRetry: Bool {
        let states = [songsState] + CatalogKind.allCases.compactMap { kindStates[$0] }
        guard states.contains(where: { $0.phase != .idle }) else { return false }
        return states.contains {
            switch $0.phase {
            case .offline, .failed: return true
            default: return false
            }
        }
    }

    // MARK: 查询

    /// 发起一次完整在线搜索（四区并行）。
    func search(keyword: String, service: BridgeService?, isOnline: Bool) {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        queryGeneration += 1
        let generation = queryGeneration
        // 新查询：全部区的旧任务取消、代数前移（过期响应全部丢弃）。
        for section in Section.allCases {
            bumpGeneration(sectionKey(section))
        }
        guard !text.isEmpty else {
            clearResults()
            return
        }
        guard isOnline else {
            markAll(.offline)
            return
        }
        guard let service else {
            markAll(.unavailable)
            return
        }
        markAll(.loading)
        launch(.songs, text: text, service: service, generation: generation)
        for section in Section.allCases where section != .songs {
            launch(section, text: text, service: service, generation: generation)
        }
    }

    /// 重试单个区（不重新发起其他区；区内代数前移使旧响应过期）。
    func retry(_ section: Section, keyword: String, service: BridgeService?, isOnline: Bool) {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isOnline, let service else { return }
        let generation = queryGeneration
        bumpGeneration(sectionKey(section))
        launch(section, text: text, service: service, generation: generation, keepPartial: false)
    }

    /// 「查看全部」：从已加载处按 offset 续拉到 total（封顶 `viewAllCap`）。
    func loadAll(_ section: Section, keyword: String, service: BridgeService?, isOnline: Bool) {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isOnline, let service else { return }
        guard !state(section).isComplete else { return }
        let generation = queryGeneration
        bumpGeneration(sectionKey(section))
        launch(section, text: text, service: service, generation: generation, keepPartial: true, wantAll: true)
    }

    /// 某区的当前状态。
    func state(_ section: Section) -> KindState {
        if section == .songs { return songsState }
        guard let kind = section.catalogKind else { return KindState() }
        return kindStates[kind] ?? KindState()
    }

    /// 清空（关键词被删空时；本机区不受影响）。
    func reset() {
        clearResults()
    }

    // MARK: 编排

    private func launch(
        _ section: Section,
        text: String,
        service: BridgeService,
        generation: Int,
        keepPartial: Bool = false,
        wantAll: Bool = false
    ) {
        let key = sectionKey(section)
        let kindGeneration = sectionGenerations[key] ?? 0
        if section == .songs {
            songsState = KindState(phase: .loading, total: keepPartial ? songsState.total : -1, isComplete: false)
            if !keepPartial { songs = [] }
        } else if let kind = section.catalogKind {
            let prior = keepPartial ? (kindStates[kind] ?? KindState()) : KindState()
            kindStates[kind] = KindState(phase: .loading, total: prior.total, isComplete: false)
            if !keepPartial { hits[kind] = [] }
        }
        tasks[key] = Task { [weak self] in
            await self?.fetch(section, text: text, service: service,
                              queryGeneration: generation, sectionGeneration: kindGeneration,
                              wantAll: wantAll)
        }
    }

    private func bumpGeneration(_ key: String) {
        sectionGenerations[key, default: 0] += 1
        tasks[key]?.cancel()
        tasks[key] = nil
    }

    private func markAll(_ phase: Phase) {
        songs = []
        songsState = KindState(phase: phase)
        for kind in CatalogKind.allCases {
            kindStates[kind] = KindState(phase: phase)
            hits[kind] = []
        }
    }

    private func clearResults() {
        songs = []
        songsState = KindState()
        for kind in CatalogKind.allCases {
            kindStates[kind] = KindState()
            hits[kind] = []
        }
    }

    // MARK: 单区拉取（含「查看全部」续拉循环）

    private func fetch(
        _ section: Section,
        text: String,
        service: BridgeService,
        queryGeneration: Int,
        sectionGeneration: Int,
        wantAll: Bool
    ) async {
        let key = sectionKey(section)
        // 过期判定：任务被新查询/重试取消，或任一代数已前移。
        func isStale() -> Bool {
            Task.isCancelled
                || queryGeneration != self.queryGeneration
                || sectionGeneration != (self.sectionGenerations[key] ?? 0)
        }
        // 续拉从已加载处继续；首屏清空后从 0 开始（launch 已清）。
        var collected: [CatalogHit] = []
        var songs: [RemoteSong] = []
        var offset = 0
        if wantAll, section == .songs { songs = self.songs; offset = songs.count }
        if wantAll, let kind = section.catalogKind { collected = hits[kind] ?? []; offset = collected.count }
        var total = -1
        var isComplete = false
        var failure: String?
        var unimplemented = false

        repeat {
            do {
                let pageTotal: Int
                let pageLoaded: Int
                switch section {
                case .songs:
                    let page = try await service.searchSongs(
                        keywords: text, limit: Self.pageSize, offset: offset
                    )
                    let known = Set(songs.map(\.id))
                    songs.append(contentsOf: page.songs.filter { !known.contains($0.id) })
                    pageTotal = max(page.total, page.songs.count)
                    pageLoaded = page.songs.count
                default:
                    let kind = section.catalogKind!
                    let page = try await service.searchOnlineCatalog(
                        keywords: text, kind: kind.bridgeKind, limit: Self.pageSize, offset: offset
                    )
                    let known = Set(collected.map(\.id))
                    collected.append(contentsOf: page.items.map(CatalogHit.init).filter { !known.contains($0.id) })
                    pageTotal = max(page.total, page.items.count)
                    pageLoaded = page.items.count
                }
                if isStale() { return } // 过期响应丢弃
                total = max(pageTotal, 0)
                offset += pageLoaded
                isComplete = offset >= total
                    || (section == .songs ? songs.count : collected.count) >= total
                    || (section == .songs ? songs.count : collected.count) >= Self.viewAllCap
            } catch {
                if isStale() { return }
                let message = DownloadStore.describe(error)
                // 旧构建 xcframework 未注册 net.searchCatalog → 如实「未接入」。
                if section != .songs, CatalogSearcher.isUnimplemented(message) {
                    unimplemented = true
                } else {
                    failure = message
                }
                break
            }
        } while wantAll && !isComplete

        if section == .songs {
            self.songs = songs
            if let failure {
                self.songsState = KindState(phase: .failed(failure), total: total, isComplete: isComplete)
            } else {
                self.songsState = KindState(phase: .done, total: total, isComplete: isComplete)
            }
        } else {
            let kind = section.catalogKind!
            self.hits[kind] = collected
            if unimplemented {
                self.kindStates[kind] = KindState(phase: .unavailable)
            } else if let failure {
                self.kindStates[kind] = KindState(phase: .failed(failure), total: total, isComplete: isComplete)
            } else {
                self.kindStates[kind] = KindState(phase: .done, total: total, isComplete: isComplete)
            }
        }
    }
}
