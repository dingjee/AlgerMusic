import AlgerKit
import SwiftUI

/// 下载历史（长期记录，默认保留 7 天）。
///
/// 只展示 **真实记录**：每次明确的下载动作记一次尝试，终态由桥接任务同步。
///
/// **保留期与清理都在这一页一级**（进入即见，空态也看得到保留期）：
/// 清理走 `model.clearDownloadHistory()` —— 记 **持久清除水位**，被清掉的
/// 旧终态不会被桥接重新导入（直调 `clearAll()` 会丢掉这层去重语义）。
struct DownloadHistoryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var history: DownloadHistoryStore
    @State private var confirmingClear = false

    init(history: DownloadHistoryStore) {
        self.history = history
    }

    var body: some View {
        List {
            Section("Retention") {
                Picker("Download history retention", selection: downloadRetention) {
                    ForEach(HistoryRetention.choices, id: \.self) { option in
                        Text(AppStrings.retentionLabel(option)).tag(option)
                    }
                }
            }
            if history.entries.isEmpty {
                Section {
                    Text("No download records yet")
                        .font(ElderUI.captionFont)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Records · \(history.entries.count)") {
                    ForEach(history.entries) { entry in
                        DownloadHistoryRow(entry: entry)
                    }
                }
            }
            Section {
                Button("Clear Download History", role: .destructive) {
                    confirmingClear = true
                }
                .disabled(history.entries.isEmpty)
            } footer: {
                Text("Clearing history never deletes downloaded files, and cleared downloads are not imported again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let issue = history.loadIssue ?? history.saveIssue {
                Section {
                    Text(issue)
                        .font(ElderUI.captionFont)
                        .foregroundStyle(.red)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Download History")
        .confirmationDialog(
            "Clear all download history?",
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) { model.clearDownloadHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the history entries are cleared. Downloaded files are unaffected, and cleared downloads will not be imported again.")
        }
    }

    /// 下载历史保留策略（独立于收听历史）。
    private var downloadRetention: Binding<HistoryRetention> {
        Binding(
            get: { history.retention },
            set: { history.setRetention($0) }
        )
    }
}

/// 下载历史行：结果 + 尝试次数 + 时间。
struct DownloadHistoryRow: View {
    let entry: DownloadHistoryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.name)
                .font(ElderUI.rowTitleFont)
                .lineLimit(2)
            Text(entry.artist)
                .font(ElderUI.captionFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 8) {
                Text(outcomeText)
                    .font(ElderUI.captionFont)
                    .foregroundStyle(outcomeColor)
                Text(AppStrings.attemptCount(entry.attempts))
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(Self.timeText(entry.lastActivityAt))
                    .font(ElderUI.captionFont)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var outcomeText: String {
        switch entry.outcome {
        case .pending: return "In progress"
        case .succeeded: return "Completed"
        case .failed: return entry.error.map { "Failed: \($0)" } ?? "Failed"
        }
    }

    private var outcomeColor: Color {
        switch entry.outcome {
        case .pending: return .secondary
        case .succeeded: return .green
        case .failed: return .red
        }
    }

    static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// 收听历史（长期记录，默认保留 7 天）。
///
/// 只记 **真实有效播放** 的开始：排队、切歌、解析失败都不算。
///
/// **保留期与清理都在这一页一级**（进入即见，空态也看得到保留期）；
/// 收听历史的清理 **独立于** 下载历史（不影响下载水位）。
struct ListeningHistoryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var history: ListeningHistoryStore
    @State private var confirmingClear = false

    init(history: ListeningHistoryStore) {
        self.history = history
    }

    var body: some View {
        List {
            Section("Retention") {
                Picker("Listening history retention", selection: listeningRetention) {
                    ForEach(HistoryRetention.choices, id: \.self) { option in
                        Text(AppStrings.retentionLabel(option)).tag(option)
                    }
                }
            }
            if history.entries.isEmpty {
                Section {
                    Text("No listening records yet")
                        .font(ElderUI.captionFont)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Records · \(history.entries.count)") {
                    ForEach(history.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.name)
                                .font(ElderUI.rowTitleFont)
                                .lineLimit(2)
                            Text(entry.artist)
                                .font(ElderUI.captionFont)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                Text(entry.isLocal ? "On-device file" : entry.sourceLabel)
                                    .font(ElderUI.captionFont)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(DownloadHistoryRow.timeText(entry.playedAt))
                                    .font(ElderUI.captionFont)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            Section {
                Button("Clear Listening History", role: .destructive) {
                    confirmingClear = true
                }
                .disabled(history.entries.isEmpty)
            } footer: {
                Text("Only the listening records are cleared. Downloaded files are unaffected.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let issue = history.loadIssue ?? history.saveIssue {
                Section {
                    Text(issue)
                        .font(ElderUI.captionFont)
                        .foregroundStyle(.red)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Listening History")
        .confirmationDialog(
            "Clear all listening history?",
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) { model.listeningHistory.clearAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the listening records are cleared. Downloaded files are unaffected.")
        }
    }

    /// 收听历史保留策略（独立于下载历史）。
    private var listeningRetention: Binding<HistoryRetention> {
        Binding(
            get: { history.retention },
            set: { history.setRetention($0) }
        )
    }
}
