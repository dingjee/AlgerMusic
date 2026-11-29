import AlgerKit
import SwiftUI

/// 发现页（阶段 3 竖切，首屏收敛）：
/// - **私人 FM**（`net.personalFm`）：首屏入口行，**左对齐**（封面 / 电台图标
///   + 标题说明）+ **右侧独立圆形播放按钮**；登录后点按加载并整批播放，
///   已加载的当前批次进二级页查看，长列表不堆首屏；
/// - **每日推荐**（`dailyRecommendedSongs` 接缝）：同款入口行，进二级页；
/// - **歌单雷达**（`net.topPlaylists`）：公开热门歌单，**匿名可用**，
///   首屏约 2 条预览（复用 `CatalogPlaylistRow`，带封面）+「查看全部」进二级页。
///
/// 首屏不再使用「全宽居中」的大按钮（长英文 / 动态字体下难看，且把动作
/// 按钮挤没）：三个分区都用左对齐的行，右侧留给独立控件 / 导航箭头。
///
/// 空 / 断网 / 未登录 / 服务未连接 / 失败各有可行动提示；
/// 过期响应（刷新竞争、换账号）不落地，切号后旧 FM 立即失效。歌单只读。
struct DiscoverView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var store = CatalogDiscoverStore()
    @State private var showingLogin = false

    /// 首屏预览条数（歌单雷达）。
    private let radarPreviewCount = 2

    var body: some View {
        NavigationStack {
            List {
                if gateState == .idle {
                    personalFmSection
                    dailySection
                } else {
                    personalizedStatusSection
                }
                radarSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Discover")
            // 出现 / 断网恢复 / 服务重连 / 登录态变化 / 切号（loggedIn 仍 true）：
            // 任一变就刷新；accountUserId 进键，旧账号 FM 随之失效。
            .task(id: refreshKey) { await refresh() }
            .refreshable { await store.loadRadar(service: model.service, accountUserId: model.account?.userId, online: model.isOnline) }
            .sheet(isPresented: $showingLogin) {
                LoginView().environmentObject(model)
            }
        }
    }

    private struct RefreshKey: Hashable {
        var online: Bool
        var loggedIn: Bool
        var hasService: Bool
        var accountUserId: Int64?
    }

    private var refreshKey: RefreshKey {
        RefreshKey(
            online: model.isOnline,
            loggedIn: model.isLoggedIn,
            hasService: model.service != nil,
            accountUserId: model.account?.userId
        )
    }

    private func refresh() async {
        await store.refresh(
            service: model.service,
            accountUserId: model.account?.userId,
            online: model.isOnline
        )
    }

    private func connectBridge() {
        Task { await model.connectBridge() }
    }

    // MARK: - 私人 FM（首屏入口行 + 当前批次入口）

    /// 私人 FM 分区：**不再有分区标题**（行内已有「Personal FM」），
    /// 避免标题与行文重复。
    private var personalFmSection: some View {
        Section {
            switch store.fmState {
            case .idle:
                fmEntryRow(
                    subtitle: "Your private radio — tap play to load a fresh batch",
                    artworkURL: nil,
                    isLoading: false,
                    action: startPersonalFM
                )
            case .loaded:
                fmEntryRow(
                    subtitle: loadedSubtitle,
                    artworkURL: firstArtworkURL,
                    isLoading: false,
                    action: startPersonalFM
                )
                NavigationLink {
                    CatalogLoadedSongsView(title: "Personal FM", songs: store.fmSongs)
                } label: {
                    Label("Current Batch (\(AppStrings.trackCount(store.fmSongs.count)))", systemImage: "list.bullet")
                }
            case .loading:
                fmEntryRow(
                    subtitle: "Loading your batch…",
                    artworkURL: nil,
                    isLoading: true,
                    action: {}
                )
            case .empty:
                Button { startPersonalFM() } label: {
                    Label("No tracks this time — fetch again", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
            case .offline, .needLogin:
                CatalogStatusRow(state: store.fmState, onLogin: { showingLogin = true })
            case .unavailable:
                CatalogStatusRow(state: .unavailable, onRetry: connectBridge)
            case .failed:
                CatalogStatusRow(state: store.fmState, onRetry: { startPersonalFM() })
            }
        }
    }

    /// 私人 FM 入口行（加载态与已加载态共用）。
    private func fmEntryRow(
        subtitle: String,
        artworkURL: URL?,
        isLoading: Bool,
        action: @escaping () -> Void
    ) -> some View {
        PersonalFMEntryRow(
            artworkURL: artworkURL,
            subtitle: subtitle,
            isLoading: isLoading,
            playAction: action
        )
    }

    /// 当前批次说明：曲目数 + 首曲名（真实歌曲才显示曲名）。
    private var loadedSubtitle: String {
        let count = AppStrings.trackCount(store.fmSongs.count)
        guard let first = store.fmSongs.first else { return count }
        return "\(count) · \(first.name)"
    }

    /// 当前批次首曲的封面（`album.picUrl`）；没有真实封面时为 nil（用图标占位）。
    private var firstArtworkURL: URL? {
        guard let raw = store.fmSongs.first?.album.picUrl, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    /// 未触发时的门状态：断网 / 未登录 / 服务未连接。
    private var gateState: CatalogLoadState {
        if !model.isOnline { return .offline }
        if !model.isLoggedIn { return .needLogin }
        if model.service == nil { return .unavailable }
        return .idle
    }

    /// 加载私人 FM 并整批从第一首播放；拿到内容后也可进二级页查看本批次。
    private func startPersonalFM() {
        Task {
            let songs = await store.startPersonalFM(
                service: model.service,
                accountUserId: model.account?.userId,
                online: model.isOnline
            )
            guard !songs.isEmpty else { return }
            model.player.play(items: songs.map { .remote($0) }, startAt: 0)
        }
    }

    // MARK: - 每日推荐（与私人 FM 同一视觉语言：左对齐入口行）

    private var dailySection: some View {
        Section {
            NavigationLink {
                CatalogSongListView(title: "Daily Recommendations") { service in
                    try await service.dailyRecommendedSongs()
                }
            } label: {
                dailyFeature
            }
        }
    }

    private var dailyFeature: some View {
        HomeFeatureRow(
            systemImage: "sparkles",
            title: "Daily Recommendations",
            subtitle: "A fresh mix of songs for today"
        )
    }

    /// 私人 FM 和每日推荐有相同的前置条件；保留两个功能的名称，只显示一次登录或重试操作。
    private var personalizedStatusSection: some View {
        Section("Made for You") {
            HomeFeatureRow(
                systemImage: "dot.radiowaves.left.and.right",
                title: "Personal FM",
                subtitle: "Your private radio"
            )
            dailyFeature
            if gateState == .needLogin {
                Button {
                    showingLogin = true
                } label: {
                    Label("Sign in to NetEase Cloud Music", systemImage: "person.circle")
                }
            } else {
                CatalogStatusRow(state: gateState, onRetry: connectBridge)
            }
        }
    }

    // MARK: - 歌单雷达（匿名可用；首屏 2 条预览 + 查看全部）

    private var radarSection: some View {
        Section {
            switch store.radarState {
            case .loaded:
                radarPreviewRows
            // 加载中但已有部分结果：先展示（渐进渲染），尾部再加加载行。
            case .loading where !store.radarPlaylists.isEmpty:
                radarPreviewRows
            case .loading, .idle:
                CatalogStatusRow(state: .loading)
            case .empty:
                CatalogStatusRow(
                    state: .empty,
                    emptyText: "No playlists right now — pull to refresh",
                    onRetry: { Task { await refresh() } }
                )
            case .offline, .needLogin:
                CatalogStatusRow(state: store.radarState, onLogin: { showingLogin = true })
            case .unavailable:
                CatalogStatusRow(state: .unavailable, onRetry: connectBridge)
            case .failed:
                CatalogStatusRow(state: store.radarState, onRetry: { Task { await refresh() } })
            }
        } header: {
            Text("Playlist Radar")
        } footer: {
            Text("Public popular playlists. No sign-in needed. Playlists are read-only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 雷达预览行 + 「查看全部」（`.loaded` 与渐进加载共用一份；渐进加载时
    /// 尾部附加加载行，与拆分前的单个 case 内容一致）。
    @ViewBuilder
    private var radarPreviewRows: some View {
        ForEach(Array(store.radarPlaylists.prefix(radarPreviewCount))) { playlist in
            NavigationLink {
                CatalogPlaylistDetailView(playlist: playlist)
            } label: {
                CatalogPlaylistRow(playlist: playlist)
            }
        }
        if store.radarPlaylists.count > radarPreviewCount {
            NavigationLink {
                CatalogRadarListView(store: store)
            } label: {
                Text("See All Playlists (\(store.radarPlaylists.count))")
            }
        }
        if store.radarState == .loading {
            CatalogStatusRow(state: .loading)
        }
    }
}
