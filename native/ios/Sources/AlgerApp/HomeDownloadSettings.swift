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
                if let network = sync.homeNetwork {
                    LabeledContent("家庭 Wi-Fi", value: network)
                    Button("立即检查待下载曲目") { Task { await model.syncHomeDownloads() } }
                        .disabled(!model.canDownload || sync.isSyncing || sync.isConfiguring)
                    if sync.isSyncing { ProgressView("正在同步…") }
                    else if let count = sync.pendingCount { Text("待下载 \(count) 首").foregroundStyle(.secondary) }
                }
                Button(sync.homeNetwork == nil ? "将当前 Wi-Fi 设为家庭 Wi-Fi" : "更换为当前 Wi-Fi") {
                    Task {
                        if await sync.configure(isOnWiFi: model.isOnDownloadWiFi) {
                            await model.syncHomeDownloads()
                        }
                    }
                }
                .disabled(!model.hasWiFi || sync.isConfiguring)
                if sync.isConfiguring { ProgressView() }
                if let message = sync.message { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text("在使用同一 iCloud 账号的 iPad 上，点曲目旁的手机按钮。iPhone 回到家庭 Wi-Fi 后下载，可在这里查看进度。")
            }

            if sync.homeNetwork != nil {
                Button("停止接收", role: .destructive) { Task { await sync.stopReceiving() } }
                    .disabled(!model.hasWiFi || sync.isConfiguring)
            }
        }
        .font(ElderUI.rowTitleFont)
        .navigationTitle("iPad 送歌")
    }
}
