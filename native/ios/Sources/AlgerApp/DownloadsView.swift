import AlgerKit
import SwiftUI

/// 下载中心：**统一**的近期下载状态。
///
/// 三块内容同源（`DownloadCenter`）：
/// - **正在下载**：桥接队列里的活跃任务（进度）；
/// - **等待联网**：断网时存下的任务（联网后自动开始，身份不变）；
/// - **近期（24 小时）**：已完成 / 失败（含重试）。
///
/// 「清除近期」**只切展示**：不删文件、不删历史、不动活跃任务。
struct DownloadsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingClearQueue = false

    private var center: DownloadCenter { model.downloadCenter }

    var body: some View {
        NavigationStack {
            List {
                activeSection
                pendingSection
                playlistAddsSection
                recentSection
                if let issue = model.downloads?.queueIssue {
                    Section {
                        Text(issue)
                            .font(ElderUI.captionFont)
                            .foregroundStyle(.red)
                    }
                }
                if let error = model.downloads?.lastError {
                    Section {
                        Text(error)
                            .font(ElderUI.captionFont)
                            .foregroundStyle(.red)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                        .font(ElderUI.captionFont)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Clear Recent List", systemImage: "clock.arrow.circlepath") {
                            center.clearRecent()
                        }
                        .disabled(center.recentItems.isEmpty)
                        Button("Clear Finished Queue Items", systemImage: "trash") {
                            confirmingClearQueue = true
                        }
                        .disabled((model.downloads?.tasks.filter { $0.isDone }.isEmpty ?? true))
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
            }
            .confirmationDialog(
                "Clear finished queue items?",
                isPresented: $confirmingClearQueue,
                titleVisibility: .visible
            ) {
                Button("Clear Items", role: .destructive) {
                    Task { await model.downloads?.clearAll() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only finished items in the download queue are cleared. Downloaded files are unaffected.")
            }
        }
    }

    // MARK: - 正在下载

    @ViewBuilder
    private var activeSection: some View {
        Section("Downloading") {
            if center.activeTasks.isEmpty {
                Text("No downloads in progress")
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(center.activeTasks) { task in
                    ActiveDownloadRow(task: task)
                }
            }
        }
    }

    // MARK: - 等待联网

    @ViewBuilder
    private var pendingSection: some View {
        if !center.pendingItems.isEmpty {
            Section {
                ForEach(center.pendingItems) { pending in
                    PendingDownloadRow(
                        pending: pending,
                        isBusy: model.pendingDownloads.isBusy(id: pending.id),
                        onRetry: { Task { await model.retryPending(id: pending.id) } },
                        onCancel: { model.cancelPending(id: pending.id) }
                    )
                }
            } header: {
                Text("Waiting for Network")
            } footer: {
                Text("Requests made while offline are saved and start automatically as the same task once the network is back, so nothing is downloaded twice. A task that has already started cannot be cancelled (the download is under way).")
            }
        }
    }

    // MARK: - 加入歌单（待办）

    /// 「加入本地歌单」的待办：文件就位后自动入单；失败可在这里重试。
    @ViewBuilder
    private var playlistAddsSection: some View {
        let intents = model.playlistAddIntents
        if !intents.isEmpty {
            Section {
                ForEach(intents) { intent in
                    PlaylistAddIntentRow(
                        intent: intent,
                        playlistName: playlistName(for: intent.playlistID),
                        onRetry: { Task { await model.retryPlaylistAdd(intent) } }
                    )
                }
            } header: {
                Text("Waiting to Add to Playlists")
            } footer: {
                Text("These tracks join their playlists as soon as the file is downloaded. If the download failed, retry it here.")
            }
        }
    }

    /// 歌单名（已删除的歌单如实标注，不重建）。
    private func playlistName(for id: UUID) -> String {
        model.localLibrary.playlists.playlist(id: id)?.name ?? "Deleted playlist"
    }

    // MARK: - 近期

    @ViewBuilder
    private var recentSection: some View {
        Section {
            if center.recentItems.isEmpty {
                Text("No downloads completed recently")
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(center.recentItems) { entry in
                    RecentDownloadRow(
                        entry: entry,
                        onPlay: { model.playDownloadEntry(entry) },
                        onRetry: { Task { await model.retryDownload(id: entry.id) } }
                    )
                }
            }
        } header: {
            Text("Recent")
        } footer: {
            Text("Finished items are shown for 24 hours. Failed items stay until you clear them here, and you can retry them as often as you like. A task that failed after entering the download queue has to be retried manually (the system does not resume it automatically). Clearing only affects this list: files, download history and running tasks are unaffected.")
        }
    }
}

/// 活跃任务行：进度条 + 百分比。
struct ActiveDownloadRow: View {
    let task: DownloadTask

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(task.name)
                .font(ElderUI.rowTitleFont)
                .lineLimit(2)
            Text(task.artist)
                .font(ElderUI.captionFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ProgressView(value: Double(task.percent) / 100)
                .frame(height: 6)
            Text("\(task.percent)%")
                .font(ElderUI.captionFont)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

/// 待联网任务行：说明 + 立即重试 / 取消（推进中不可取消）。
struct PendingDownloadRow: View {
    let pending: PendingDownload
    let isBusy: Bool
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pending.name)
                .font(ElderUI.rowTitleFont)
                .lineLimit(2)
            Text(pending.artists.isEmpty ? "Starts automatically when the network is back" : pending.artists.joined(separator: " / "))
                .font(ElderUI.captionFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let error = pending.lastError, !error.isEmpty {
                Text(error)
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            HStack(spacing: 18) {
                Button(isBusy ? "Starting…" : "Retry Now", action: onRetry)
                    .font(ElderUI.captionFont)
                    .disabled(isBusy)
                Button("Cancel", role: .destructive, action: onCancel)
                    .font(ElderUI.captionFont)
                    .disabled(isBusy)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 「加入歌单」待办行：说明目标歌单 + 重试。
struct PlaylistAddIntentRow: View {
    let intent: PlaylistAddIntent
    /// 目标歌单名（已删除的歌单如实标注）。
    let playlistName: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(intent.songName)
                    .font(ElderUI.rowTitleFont)
                    .lineLimit(2)
                Text("Waiting for the download to finish")
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("Playlist: \(playlistName)")
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let error = intent.lastError, !error.isEmpty {
                    Text(error)
                        .font(ElderUI.captionFont)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onRetry) {
                Image(systemName: "arrow.clockwise.circle")
                    .font(.system(size: 30))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppStrings.retryLabel(intent.songName))
            .accessibilityHint("Downloads the track again and adds it to \(playlistName)")
        }
        .padding(.vertical, 4)
    }
}

/// 近期任务行：完成可播，失败可重试（失败项保留到显式隐藏）。
struct RecentDownloadRow: View {
    let entry: RecentDownloadEntry
    let onPlay: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name)
                    .font(ElderUI.rowTitleFont)
                    .lineLimit(2)
                Text(entry.artist)
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(statusText)
                    .font(ElderUI.captionFont)
                    .foregroundStyle(statusColor)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            switch entry.outcome {
            case .succeeded:
                Button(action: onPlay) {
                    Image(systemName: "play.circle.fill").font(.system(size: 32))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppStrings.playLabel(entry.name))
            case .failed:
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise.circle").font(.system(size: 32))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppStrings.retryLabel(entry.name))
            }
        }
        .padding(.vertical, 4)
    }

    private var statusText: String {
        switch entry.outcome {
        case .succeeded: return "Completed"
        case .failed: return entry.error.map { "Failed: \($0)" } ?? "Failed"
        }
    }

    private var statusColor: Color {
        switch entry.outcome {
        case .succeeded: return .green
        case .failed: return .red
        }
    }
}
