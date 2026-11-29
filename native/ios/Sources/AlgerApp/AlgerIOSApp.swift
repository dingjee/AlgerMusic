import AlgerKit
import SwiftUI
import UIKit

enum AppAppearance: String, CaseIterable {
    case system, light, dark

    static let storageKey = "appAppearance"

    var title: String {
        switch self {
        case .system: return "Follow System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// iOS 完整版入口：四个入口（发现 / 媒体库 / 收藏 / 搜索）+ 迷你播放条
/// + 「正在播放」。
///
/// 未登录 / 断网 / 桥接初始化失败都不阻塞进入：本地曲库与播放始终可用，
/// 网络功能按状态给出可行动提示；「正在播放」是独立呈现层，收起后
/// 页签 / 页面与滚动位置原样保留。
///
/// 设备级分流（判定在生命周期内不变，不会重建内容树）：
/// - **iPhone**：保留原生四页签壳（阶段 1 起的行为原样）；
/// - **iPad**：按窗口宽度选择侧栏或底部页签；空间足够时停靠播放面板，
///   其余宽度用系统 sheet。各形态共用模型、选中入口与播放状态。
///
/// 「正在播放」的内层页（`NowPlayingSheet.Page`）由本父级 `@State` 持有
/// （契约见 `NowPlayingSheet`）：iPhone sheet 与 iPad 检查面板共用同一份；
/// 重新打开时切回「正在播放」，面板 ↔ sheet 来回切换不重置。
@main
struct AlgerIOSApp: App {
    @StateObject private var model = AppModel()
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @Environment(\.scenePhase) private var scenePhase
    /// 「正在播放」内层页：宿主持有（父级 `@State`）。
    @State private var nowPlayingPage: NowPlayingSheet.Page = .playing

    var body: some Scene {
        WindowGroup {
            Group {
                if model.isReady {
                    main
                } else {
                    launchPlaceholder
                }
            }
            .preferredColorScheme(appearance.colorScheme)
            .environmentObject(model)
            .task { await model.bootstrap() }
            .onChange(of: scenePhase) { phase in
                switch phase {
                case .active:
                    // 回前台：按记录时间清理两份历史（各自保留策略独立生效）
                    // + **必重扫本机曲库**（Files 在后台对 Downloads 的增删落地）
                    // + 恢复媒体目录观察；均不依赖网络 / 登录 / 桥接。
                    model.applicationDidBecomeActive()
                case .background:
                    // 退后台：挂起媒体目录观察（后台不占监听资源）。
                    model.applicationDidEnterBackground()
                default:
                    break
                }
            }
            .onChange(of: model.isNowPlayingPresented) { presented in
                // 重新打开 → 内层页回「正在播放」（与旧 sheet 行为一致；
                // iPad 面板 ↔ sheet 来回切换不经过 false，不会误重置）。
                if presented { nowPlayingPage = .playing }
            }
        }
    }

    /// 设备分流：iPhone 原生四页签壳；iPad 自适应壳（同一份模型与选中入口）。
    @ViewBuilder
    private var main: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            AdaptiveIPadShell(model: model, nowPlayingPage: $nowPlayingPage)
        } else {
            phoneMain
        }
    }

    /// iPhone 壳按系统能力分流：
    /// - **iOS 26+**：系统页签栏 + 底部附属迷你播放器（Podcasts 式展开 /
    ///   合并，见 `PhoneModernShell`）——展开 / 合并由系统滚动行为驱动；
    /// - **iOS 16–25**：安全兼容的双层底栏（页签 + `safeAreaInset` 迷你条
    ///   + 全窗口滚动收纳监听），行为与历史版本一致。
    @ViewBuilder
    private var phoneMain: some View {
        if #available(iOS 26.0, *) {
            PhoneModernShell(nowPlayingPage: $nowPlayingPage)
        } else {
            legacyPhoneMain
        }
    }

    /// iPhone 旧壳（iOS 16–25）：双层底栏 + 滚动收纳监听。
    private var legacyPhoneMain: some View {
        TabView(selection: $model.selectedTab) {
            DiscoverView()
                .tabItem { Label("Discover", systemImage: "house") }
                .tag(AppModel.Tab.discover)

            LibraryView()
                .tabItem {
                    // 有任务 / 近期项时，页签图标换成 **真实的下载箭头**；
                    // 其他页签不做任何标记。
                    Label("Library", systemImage: model.downloadCenter.tabIconName)
                }
                // 角标只在媒体库页签上显示（数字 = 进行中 + 待联网的任务数）。
                .badge(model.downloadCenter.badgeCount)
                .tag(AppModel.Tab.library)

            FavoritesView()
                .tabItem { Label("Favorites", systemImage: "heart") }
                .tag(AppModel.Tab.favorites)

            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(AppModel.Tab.search)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MiniPlayerBar(player: model.player)
        }
        // 滚动收纳监听：滑动列表内容 → 迷你条收成单栏；滚回顶部（含再点
        // 当前页签的 scroll-to-top）→ 恢复（见 MiniPlayerScrollWatcher）。
        // **只属于旧壳**：iOS 26+ 的展开 / 合并由系统 onScrollDown 驱动，
        // 这个全窗口 KVO 监听不再挂载。
        .background {
            MiniPlayerScrollWatcher { compacted in
                model.isMiniPlayerCompacted = compacted
            }
        }
        .sheet(isPresented: $model.isNowPlayingPresented) {
            NowPlayingSheet(player: model.player, page: $nowPlayingPage)
        }
        .overlay(alignment: .top) {
            TopStatusOverlay()
        }
    }

    /// 启动占位（桥接初始化短暂窗口；本地启动很快，通常一闪而过）。
    private var launchPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note")
                .font(.system(size: 48))
                .foregroundStyle(Color.accentColor)
            ProgressView()
        }
    }
}

/// 顶层状态条（iPhone 两种壳共用）：可关闭的临时消息 / 服务问题
/// （`AlertBanner`）与 B 会话的统一操作 toast（`model.operationToast` +
/// `OperationToastView`）**互斥**挂在同一个顶层 overlay 上 —— toast 活动
/// 时让位给它，结束（回到 nil）后恢复提示条，避免互相遮挡。
struct TopStatusOverlay: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.operationToast == nil {
            AlertBanner()
        } else {
            OperationToastView()
        }
    }
}

/// 顶部提示条：可关闭的临时消息 + 可重试的服务问题（错误提示可逆）。
struct AlertBanner: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 6) {
            if let message = model.alertMessage {
                banner(text: message, systemImage: "exclamationmark.triangle", tint: .orange) {
                    model.dismissAlert()
                }
            } else if let issue = model.bridgeIssue {
                banner(text: "Music service unavailable: \(issue). Local playback is unaffected.", systemImage: "arrow.triangle.2.circlepath", tint: .secondary) {
                    model.dismissBridgeIssue()
                }
            }
        }
    }

    private func banner(
        text: String,
        systemImage: String,
        tint: Color,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
            Text(text)
                .font(.footnote)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Dismiss alert")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }
}
