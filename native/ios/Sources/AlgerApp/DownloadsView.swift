import AlgerKit
import SwiftUI

struct DownloadsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.miniLayout) private var layout

    var body: some View {
        NavigationStack {
            Group {
                if let store = model.downloads {
                    DownloadLibrary(store: store)
                } else {
                    List {
                        SharedFoldersRow()
                        HomeDownloadSettingsRow()
                        HomeDownloadedTracks()
                        Section("下载历史") {
                            if model.fatalError == nil { ProgressView() }
                            else { Text("下载历史暂不可用").foregroundStyle(.secondary) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .modifier(MiniReadingColumn())
            .navigationTitle("媒体库")
            .navigationBarTitleDisplayMode(layout == .phone ? .large : .inline)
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
    @AppStorage("miniRemovedDownloadRecords") private var removedData = Data()
    @State private var confirmingClear = false
    @State private var showingFullHistory = false
    @State private var pendingDeletion: DownloadTask?

    private var retainedTasks: [DownloadTask] {
        let removed = removedRecords
        return store.tasks.filter { task in
            task.isActive || (removed[String(task.id)].map { $0 < task.updatedAt } ?? true)
        }
    }

    private var removedRecords: [String: Double] {
        (try? JSONDecoder().decode([String: Double].self, from: removedData)) ?? [:]
    }

    var body: some View {
        List {
            SharedFoldersRow()
            HomeDownloadSettingsRow()
            HomeDownloadedTracks()
            Section("下载历史") {
                let tasks = retainedTasks
                let visible = showingFullHistory ? tasks : tasks.filter { !isHidden($0) }
                let hasHidden = tasks.contains(where: isHidden)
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
                    .miniRemoveAction("删除", enabled: !task.isActive) { pendingDeletion = task }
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
                .disabled(!retainedTasks.contains { $0.isDone && !isHidden($0) })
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
        .alert("删除下载条目？", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { task in
            Button("删除", role: .destructive) {
                if model.deleteDownload(task) {
                    var removed = removedRecords
                    removed[String(task.id)] = task.updatedAt
                    if let data = try? JSONEncoder().encode(removed) { removedData = data }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { task in
            Text(task.isDone ? "「\(task.name)」及其已下载文件会从媒体库删除。" : "「\(task.name)」的下载记录会从媒体库删除。")
        }
        .refreshable { await store.refresh() }
    }

    private func isHidden(_ task: DownloadTask) -> Bool {
        task.isDone && task.updatedAt < clearedAt
    }
}

private struct HomeDownloadedTracks: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if !model.homeDownloadedTracks.isEmpty {
            Section("来自 iPad") {
                ForEach(model.homeDownloadedTracks) { track in
                    Button { model.playHomeDownload(track) } label: {
                        Label(track.song.name, systemImage: "play.circle")
                            .font(ElderUI.rowTitleFont)
                            .frame(minHeight: 44)
                    }
                }
            }
        }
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
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放 \(task.name)")
            } else if needsRetry {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise.circle").font(.system(size: 32))
                        .frame(minWidth: 44, minHeight: 44)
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
