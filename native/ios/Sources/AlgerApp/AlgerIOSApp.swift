import SwiftUI
import UIKit
import BackgroundTasks
import CloudKit

@MainActor
final class MiniAppDelegate: NSObject, UIApplicationDelegate {
    private static let refreshID = "com.alger.music.ios.minimal.home-downloads"
    let model = AppModel()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshID, using: .main) { task in
            Task { @MainActor in
                if self.model.homeDownloads.homeNetwork != nil { Self.scheduleHomeRefresh() }
                let work = Task { await self.syncInBackground() }
                task.expirationHandler = { work.cancel() }
                let result = await work.value
                task.setTaskCompleted(success: result != .failed)
            }
        }
        if model.homeDownloads.isPhone, model.homeDownloads.homeNetwork != nil {
            application.registerForRemoteNotifications()
            Self.scheduleHomeRefresh()
        }
        return true
    }

    func application(_: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo)?.subscriptionID == HomeDownloadCloud.subscriptionID
        else { return .noData }
        return await syncInBackground()
    }

    static func scheduleHomeRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancelHomeRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshID)
    }

    private func syncInBackground() async -> UIBackgroundFetchResult {
        guard model.homeDownloads.isPhone, model.homeDownloads.homeNetwork != nil else { return .noData }
        model.start(sharedFolderData: UserDefaults.standard.data(forKey: "sharedMusicFolderBookmarks") ?? Data())
        return await withTaskCancellationHandler {
            let downloaded = await model.syncHomeDownloads(waitForBridge: true)
            if Task.isCancelled { return .failed }
            return downloaded ? .newData : .noData
        } onCancel: {
            Task { @MainActor in self.model.homeDownloads.cancel() }
        }
    }
}

@main
struct AlgerIOSApp: App {
    @UIApplicationDelegateAdaptor(MiniAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup { MiniRootView(model: appDelegate.model) }
    }
}

private struct MiniRootView: View {
    @ObservedObject var model: AppModel
    @AppStorage("sharedMusicFolderBookmarks") private var sharedFolderData = Data()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        root
            .tint(.primary)
            .topToast()
            .environmentObject(model.toasts)
            .environmentObject(model)
            .sheet(item: $model.artistSelection) { TrackArtistPage(selection: $0).environmentObject(model) }
            .task { model.start(sharedFolderData: sharedFolderData) }
            .onChange(of: sharedFolderData) { model.updateSharedFolders($0) }
            .onChange(of: model.selectedTab) { tab in
                model.toasts.dismissOnFocusLoss()
                if tab == .play { model.refreshLocalQueue() }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    model.refreshLocalQueue()
                    Task { await model.syncHomeDownloads() }
                }
                else { model.toasts.dismissOnFocusLoss() }
            }
    }

    @ViewBuilder private var root: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            MiniIPadShell(selection: $model.selectedTab, player: model.player)
        } else {
            TabView(selection: $model.selectedTab) {
                SearchView()
                    .tabItem { Label("探索", systemImage: "magnifyingglass") }
                    .tag(AppModel.Tab.explore)

                PlayerView(player: model.player)
                    .tabItem { Label("播放", systemImage: "play.circle") }
                    .tag(AppModel.Tab.play)

                DownloadsView()
                    .tabItem { Label("媒体库", systemImage: "music.note.list") }
                    .tag(AppModel.Tab.downloads)
            }
        }
    }
}
