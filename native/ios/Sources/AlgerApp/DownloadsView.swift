import AlgerKit
import SwiftUI

struct DownloadsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            Group {
                if let store = model.downloads {
                    DownloadLibrary(store: store)
                } else {
                    List {
                        SharedFoldersRow()
                        Section("下载历史") {
                            if model.fatalError == nil { ProgressView() }
                            else { Text("下载历史暂不可用").foregroundStyle(.secondary) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("媒体库")
            .navigationBarTitleDisplayMode(.large)
        }
    }
}

private struct SharedFoldersRow: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationLink {
            SharedMusicFoldersView(inChinese: true, play: model.playShared)
        } label: {
            Label("共享文件夹", systemImage: "folder")
                .font(ElderUI.rowTitleFont)
                .frame(minHeight: 44)
        }
    }
}

private struct DownloadLibrary: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: DownloadStore
    @AppStorage("miniDownloadListClearedAt") private var clearedAt = 0.0
    @State private var confirmingClear = false
    @State private var showingFullHistory = false

    var body: some View {
        List {
            SharedFoldersRow()
            Section("下载历史") {
                let visible = showingFullHistory ? store.tasks : store.tasks.filter { !isHidden($0) }
                let hasHidden = store.tasks.contains(where: isHidden)
                if visible.isEmpty && !hasHidden {
                    Text("还没有下载")
                        .font(ElderUI.rowTitleFont)
                        .foregroundStyle(.secondary)
                }
                ForEach(visible) { task in
                    DownloadRow(
                        task: task,
                        canRetry: model.canDownload,
                        onPlay: { model.playDownload(task) },
                        onRetry: { Task { await model.retryDownload(id: task.id) } }
                    )
                }
                if hasHidden {
                    Button(showingFullHistory ? "收起已清理记录" : "显示完整历史") {
                        showingFullHistory.toggle()
                    }
                    .font(ElderUI.captionFont)
                }
            }
        }
        .listStyle(.plain)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { confirmingClear = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash")
                        Text("清理")
                    }
                }
                .disabled(!store.tasks.contains { $0.isDone && !isHidden($0) })
            }
        }
        .confirmationDialog("清理已完成列表？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                clearedAt = Date().timeIntervalSince1970
                showingFullHistory = false
            }
        } message: {
            Text("音乐文件和下载历史都会保留。")
        }
        .refreshable { await store.refresh() }
    }

    private func isHidden(_ task: DownloadTask) -> Bool {
        task.isDone && task.updatedAt < clearedAt
    }
}

/// 下载任务行。
struct DownloadRow: View {
    @EnvironmentObject private var toasts: ToastCenter
    let task: DownloadTask
    let canRetry: Bool
    let onPlay: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(task.name)
                    .font(ElderUI.rowTitleFont)
                    .lineLimit(2)
                TrackArtistLink(songID: task.id, artists: [RemoteArtist(id: 0, name: task.artist)])
                if task.isActive && !needsRetry {
                    ProgressView(value: Double(task.percent) / 100)
                        .frame(height: 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let error = task.error, !error.isEmpty {
                Button { toasts.show(error, level: .warning) } label: {
                    Image(systemName: "exclamationmark.circle")
                        .font(.title3)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看下载提示")
            }
            if task.isDone {
                Button(action: onPlay) {
                    Image(systemName: "play.circle.fill").font(.system(size: 32))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放 \(task.name)")
            } else if needsRetry {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise.circle").font(.system(size: 32))
                }
                .buttonStyle(.plain)
                .disabled(!canRetry)
                .accessibilityLabel("重试 \(task.name)")
            } else {
                ProgressView().frame(width: 32, height: 32)
            }
        }
        .padding(.vertical, 8)
    }

    private var needsRetry: Bool {
        task.isFailed || (task.status == "queued" && task.error != nil)
    }
}
