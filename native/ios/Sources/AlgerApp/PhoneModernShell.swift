import AlgerKit
import SwiftUI

// MARK: - iPhone iOS 26+ 壳：系统页签栏 + 底部附属迷你播放器

/// iPhone 在 iOS 26+ 的壳（WWDC25 #323 新设计）：
/// - 四入口仍是系统 `TabView` 页签（发现 / 媒体库 / 收藏 / 搜索），选中
///   状态沿用 `AppModel.selectedTab`，导航栈与页面状态不变；
/// - **搜索用 `role: .search` 页签 + TabView 级全局 `searchable`**：
///   `tabViewSearchActivation(.searchTabSelection)` 让「选中搜索页签」
///   直接激活系统搜索态（页签栏出现搜索胶囊输入框），关键词绑定与
///   `SearchView` 共享（页内不再挂第二个 searchable）；
/// - **迷你播放器走 `tabViewBottomAccessory`**：展开时在系统页签栏上方
///   （完整态），下滑列表后随 `tabBarMinimizeBehavior(.onScrollDown)`
///   合并进最小化页签行（单栏态，与活动页签 / 搜索同排）；iOS 26.1+ 用
///   `isEnabled` 在无播放内容时隐藏附属区（26.0 回退为普通挂载）；
/// - 「正在播放」sheet 与顶层状态条（AlertBanner / 操作 toast）挂在同一壳上。
///
/// **不再挂 `MiniPlayerScrollWatcher`**：展开 / 合并由系统滚动行为驱动，
/// 旧的全窗口 KVO 监听只属于 iOS 16–25 的自绘双层底栏（见
/// `AlgerIOSApp.legacyPhoneMain`）。
@available(iOS 26.0, *)
struct PhoneModernShell: View {
    @EnvironmentObject private var model: AppModel
    @Binding var nowPlayingPage: NowPlayingSheet.Page
    /// 全局搜索关键词（唯一输入框，挂在 TabView 上；搜索 role 页签 +
    /// 系统接管搜索态）。离开搜索页签不清空，页内状态与旧壳一致地保留。
    @State private var searchKeyword = ""

    var body: some View {
        PhoneTabRoot(player: model.player, searchKeyword: $searchKeyword)
            .sheet(isPresented: $model.isNowPlayingPresented) {
                NowPlayingSheet(player: model.player, page: $nowPlayingPage)
            }
            .overlay(alignment: .top) {
                TopStatusOverlay()
            }
    }
}

/// 页签根：**直接观察播放器**（`isEnabled` 与附属内容都要随播放状态即时
/// 变化；`AppModel` 不转发 `PlayerController` 的 objectWillChange，观察
/// model 本身不会在「开始播放」时重算这一层）。
@available(iOS 26.0, *)
private struct PhoneTabRoot: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var player: PlayerController
    @Binding var searchKeyword: String

    var body: some View {
        if #available(iOS 26.1, *) {
            tabView
                // 26.1+：无播放内容时直接隐藏附属区（不留空玻璃胶囊）。
                .tabViewBottomAccessory(isEnabled: player.nowPlaying != nil) {
                    MiniPlayerAccessory(player: player)
                }
        } else {
            tabView
                .tabViewBottomAccessory {
                    MiniPlayerAccessory(player: player)
                }
        }
    }

    private var tabView: some View {
        TabView(selection: $model.selectedTab) {
            Tab(value: AppModel.Tab.discover) {
                DiscoverView()
            } label: {
                Label("Discover", systemImage: "house")
            }

            Tab(value: AppModel.Tab.library) {
                LibraryView()
            } label: {
                // 有任务 / 近期项时，页签图标换成真实的下载箭头（同旧壳）。
                Label("Library", systemImage: model.downloadCenter.tabIconName)
            }
            // 角标只在媒体库页签上（进行中 + 待联网任务数）。
            .badge(model.downloadCenter.badgeCount)

            Tab(value: AppModel.Tab.favorites) {
                FavoritesView()
            } label: {
                Label("Favorites", systemImage: "heart")
            }

            Tab(value: AppModel.Tab.search, role: .search) {
                SearchView(keyword: $searchKeyword)
            } label: {
                Label("Search", systemImage: "magnifyingglass")
            }
        }
        // WWDC25 #323：**全局 searchable + search role 页签** —— 搜索框由
        // 系统呈现/接管（选中搜索页签即进入搜索态），App 只持有关键词状态；
        // `SearchView` 页内不再挂第二个 searchable。
        .searchable(text: $searchKeyword, prompt: "Song or artist")
        // 「选中搜索页签 = 激活搜索」（automatic 在某些层级组合下不接管）。
        .tabViewSearchActivation(.searchTabSelection)
        .tabBarMinimizeBehavior(.onScrollDown)
    }
}
