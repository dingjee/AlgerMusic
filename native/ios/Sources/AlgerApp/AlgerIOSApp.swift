import SwiftUI

@main
struct AlgerIOSApp: App {
    @StateObject private var model = AppModel()
    @AppStorage("sharedMusicFolderBookmarks") private var sharedFolderData = Data()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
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
                if phase == .active { model.refreshLocalQueue() }
                else { model.toasts.dismissOnFocusLoss() }
            }
        }
    }
}
