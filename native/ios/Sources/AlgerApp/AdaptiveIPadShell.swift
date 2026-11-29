import AlgerKit
import SwiftUI
import UIKit

// MARK: - iPad 自适应导航壳（阶段 4A）

/// 四个导航栈常驻同一内容列；切页签、旋转和调整窗口都保留各自的页面与状态。
/// 侧栏和播放面板各自占位，窄窗口改用底部导航和系统播放 sheet。
struct AdaptiveIPadShell: View {
    @ObservedObject var model: AppModel
    @Binding var nowPlayingPage: NowPlayingSheet.Page
    var policy = AdaptiveLayoutPolicy()

    @State private var settledDecision: AdaptiveLayoutPolicy.Decision?

    var body: some View {
        GeometryReader { geo in
            let layout = policy.decide(width: geo.size.width, previous: settledDecision)
            HStack(spacing: 0) {
                if layout.navigation == .sidebar {
                    sidebar(layout)
                }
                content(layout)
                if layout.panel == .docked, model.isNowPlayingPresented {
                    playerPanel(layout)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if layout.navigation == .compactTabs {
                    compactTabBar
                }
            }
            .sheet(isPresented: sheetPresentation(layout.panel)) {
                NowPlayingSheet(player: model.player, page: $nowPlayingPage, isTablet: true)
            }
            .overlay(alignment: .top) {
                TopStatusOverlay()
                    .frame(maxWidth: 560)
            }
            .animation(.easeInOut(duration: 0.2), value: model.operationToast)
            .onAppear { settledDecision = layout }
            .onChange(of: layout) { settledDecision = $0 }
        }
    }

    /// 系统弹层在窗口扩宽时会退出；过期的关闭回调不能顺带关闭右栏。
    private func sheetPresentation(_ mode: AdaptiveLayoutPolicy.PanelMode) -> Binding<Bool> {
        Binding(
            get: { mode == .sheet && model.isNowPlayingPresented },
            set: { presented in
                guard mode == .sheet, settledDecision?.panel != .docked else { return }
                if model.isNowPlayingPresented != presented {
                    model.isNowPlayingPresented = presented
                }
            }
        )
    }

    private func content(_ layout: AdaptiveLayoutPolicy.Decision) -> some View {
        ZStack {
            page(.discover)
            page(.library)
            page(.favorites)
            page(.search)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 停靠面板打开后整个 inset 移除，列表可以用到窗口底部。
            // 模态弹层下保留无交互的占位，关闭弹层时浏览内容不会跳动。
            if layout.panel == .sheet || !model.isNowPlayingPresented {
                MiniPlayerBar(player: model.player, isTablet: true)
                    .frame(maxWidth: 480)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// 单个入口页：未选中者保活在层级里（状态不丢），不可见、不可交互。
    @ViewBuilder
    private func page(_ tab: AppModel.Tab) -> some View {
        let isSelected = model.selectedTab == tab
        Group {
            switch tab {
            case .discover: DiscoverView()
            case .library: LibraryView(isTablet: true)
            case .favorites: FavoritesView()
            case .search: SearchView()
            }
        }
        .opacity(isSelected ? 1 : 0)
        .allowsHitTesting(isSelected)
        .accessibilityHidden(!isSelected)
    }

    // MARK: 宽窗 chrome

    /// 左侧栏（列宽随决策；固定钉在 Leading，不挤压内容树结构）。
    private func sidebar(_ layout: AdaptiveLayoutPolicy.Decision) -> some View {
        AdaptiveNavSidebar(
            selection: $model.selectedTab,
            libraryIconName: model.downloadCenter.tabIconName,
            libraryBadgeCount: model.downloadCenter.badgeCount
        )
        .frame(width: layout.sidebarWidth)
        .background(Color(uiColor: .secondarySystemBackground))
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(width: 0.5)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier(AdaptiveChromeIdentifiers.sidebar)
    }

    private func playerPanel(_ layout: AdaptiveLayoutPolicy.Decision) -> some View {
        AdaptivePlayerPanel(player: model.player, page: $nowPlayingPage) {
            model.isNowPlayingPresented = false
        }
        .frame(width: layout.panelWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(uiColor: .systemBackground))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(width: 0.5)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AdaptiveChromeIdentifiers.playerPanel)
    }

    // MARK: 紧凑 chrome

    /// 底部四页签（分屏 / 侧拉；视觉贴近原生页签，角标规则与侧栏一致）。
    private var compactTabBar: some View {
        AdaptiveCompactTabBar(
            selection: $model.selectedTab,
            libraryIconName: model.downloadCenter.tabIconName,
            libraryBadgeCount: model.downloadCenter.badgeCount
        )
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(height: 0.5)
        }
        .accessibilityIdentifier(AdaptiveChromeIdentifiers.tabBar)
    }
}

// MARK: - 导航入口数据与标识

/// 四个入口（顺序与 iPhone 四页签一致：发现 → 媒体库 → 收藏 → 搜索）。
enum AdaptiveNavEntries {
    static let all: [(tab: AppModel.Tab, title: String, systemImage: String)] = [
        (.discover, "Discover", "house"),
        (.library, "Library", "square.grid.2x2"),
        (.favorites, "Favorites", "heart"),
        (.search, "Search", "magnifyingglass"),
    ]

    /// 媒体库入口的实际图标由 `DownloadCenter.tabIconName` 决定
    /// （有任务 / 近期项 → 真实下载箭头）；其余入口用常规图标。
    static func iconName(for tab: AppModel.Tab, libraryIconName: String) -> String {
        tab == .library ? libraryIconName : all.first { $0.tab == tab }?.systemImage ?? "circle"
    }

    static func title(for tab: AppModel.Tab) -> String {
        all.first { $0.tab == tab }?.title ?? tab.rawValue
    }
}

/// 真机 smoke 用 accessibility 标识（不依赖生产测试启动参数）。
enum AdaptiveChromeIdentifiers {
    static let sidebar = "adaptive-sidebar"
    static let tabBar = "adaptive-tab-bar"
    static let playerPanel = "adaptive-player-panel"

    static func item(_ tab: AppModel.Tab, chrome: String) -> String {
        "\(chrome)-item-\(tab.rawValue)"
    }
}

// MARK: - 侧栏

/// iPad 侧栏：发现 / 媒体库 / 收藏 / 搜索。
/// 下载角标**只在媒体库自身**（图标换下载箭头 + 数字角标），其余入口无标记。
struct AdaptiveNavSidebar: View {
    @Binding var selection: AppModel.Tab
    let libraryIconName: String
    let libraryBadgeCount: Int

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Alger Music")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                ForEach(AdaptiveNavEntries.all, id: \.tab) { entry in
                    row(entry)
                }
            }
            .padding(12)
            .padding(.top, 8)
        }
    }

    private func row(_ entry: (tab: AppModel.Tab, title: String, systemImage: String)) -> some View {
        let isSelected = selection == entry.tab
        let badge = entry.tab == .library ? libraryBadgeCount : 0
        return Button {
            selection = entry.tab
        } label: {
            HStack(spacing: 10) {
                AdaptiveNavIcon(
                    tab: entry.tab,
                    libraryIconName: libraryIconName,
                    libraryBadgeCount: 0
                )
                Text(entry.title)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                Spacer(minLength: 0)
                if badge > 0 {
                    Text("\(badge)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 9)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.title)
        .accessibilityValue(badge > 0 ? "\(badge) download tasks" : "")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier(
            AdaptiveChromeIdentifiers.item(entry.tab, chrome: AdaptiveChromeIdentifiers.sidebar)
        )
    }
}

// MARK: - 紧凑底部页签

/// 紧凑底部四页签（窄分屏 / 侧拉）：与 iPhone 页签同源的选择状态，
/// 下载角标同样**只在媒体库自身**。
struct AdaptiveCompactTabBar: View {
    @Binding var selection: AppModel.Tab
    let libraryIconName: String
    let libraryBadgeCount: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AdaptiveNavEntries.all, id: \.tab) { entry in
                let isSelected = selection == entry.tab
                Button {
                    selection = entry.tab
                } label: {
                    VStack(spacing: 3) {
                        AdaptiveNavIcon(
                            tab: entry.tab,
                            libraryIconName: libraryIconName,
                            libraryBadgeCount: libraryBadgeCount,
                            size: 18
                        )
                        Text(entry.title)
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(Rectangle())
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityIdentifier(
                    AdaptiveChromeIdentifiers.item(entry.tab, chrome: AdaptiveChromeIdentifiers.tabBar)
                )
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 入口图标（角标规则收敛在一处）

/// 入口图标：媒体库可显示数字角标（进行中 + 待联网任务数）；
/// **只有媒体库有标记**，其他入口不做任何标记。
struct AdaptiveNavIcon: View {
    let tab: AppModel.Tab
    let libraryIconName: String
    let libraryBadgeCount: Int
    var size: CGFloat = 17

    var body: some View {
        let isLibrary = tab == .library
        let badge = isLibrary ? libraryBadgeCount : 0
        Image(systemName: AdaptiveNavEntries.iconName(for: tab, libraryIconName: libraryIconName))
            .font(.system(size: size))
            .frame(width: size * 1.5, height: size * 1.4)
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3.5)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 7, y: -4)
                        .accessibilityLabel("\(AdaptiveNavEntries.title(for: tab)), \(badge) download tasks")
                }
            }
    }
}
