import SwiftUI

struct HomeDownloadSettingsRow: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.homeDownloads.isPhone {
            NavigationLink {
                HomeDownloadSettings(sync: model.homeDownloads)
            } label: {
                Label("iPad 送歌", systemImage: "ipad.and.arrow.forward")
                    .font(ElderUI.rowTitleFont)
                    .frame(minHeight: 44)
            }
        }
    }
}

private struct HomeDownloadSettings: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var sync: HomeDownloadSync

    var body: some View {
        List {
            Section {
                if sync.isReceiving {
                    Button("立即检查待下载曲目") { Task { await model.syncHomeDownloads(waitForBridge: true) } }
                        .disabled(!model.hasWiFi || sync.isSyncing || sync.isConfiguring)
                    if !model.hasWiFi {
                        Label("等待 Wi-Fi", systemImage: "wifi.slash").foregroundStyle(.secondary)
                    } else if sync.isSyncing {
                        ProgressView(sync.currentSong.map { "正在处理 \($0)…" } ?? "正在同步…")
                    }
                    if let count = sync.pendingCount { Text("待下载 \(count) 首").foregroundStyle(.secondary) }
                    ForEach(sync.songErrors.keys.sorted(), id: \.self) { id in
                        if let error = sync.songErrors[id] { Text(error).foregroundStyle(.secondary) }
                    }
                } else {
                    Button("开启 Wi-Fi 接收") {
                        Task {
                            if await sync.configure(isOnWiFi: model.isOnDownloadWiFi) {
                                await model.syncHomeDownloads(waitForBridge: true)
                            }
                        }
                    }
                    .disabled(!model.hasWiFi || sync.isConfiguring)
                }
                if sync.isConfiguring { ProgressView() }
                if let message = sync.message { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text("在使用同一 iCloud 账号的 iPad 上，点曲目旁的手机按钮。iPhone 连上 Wi-Fi 后会尝试下载，也可在这里立即检查。")
            }

            if sync.isReceiving {
                Button("停止接收", role: .destructive) { Task { await sync.stopReceiving() } }
                    .disabled(!model.hasWiFi || sync.isConfiguring)
            }
        }
        .font(ElderUI.rowTitleFont)
        .navigationTitle("iPad 送歌")
    }
}
