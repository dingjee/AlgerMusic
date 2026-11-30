import AlgerKit
import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Spotify 导出文件导入（设置里的 sheet）
//
// 用户 **主动** 从 Spotify 官方「下载你的数据」导出包（解压后）选择
// `Playlist*.json` / `YourLibrary.json` 导入。边界：
// - **无 OAuth、无 Spotify 接口调用**：只读用户选中的本地文件；
// - **导入需确认**：先解析出草稿预览（含跳过说明），用户点「导入」才落库；
// - **不批量下载**：导入只记录元数据，播放 / 下载都是逐首用户动作；
// - 导入库 **可离线查看**（重启后读盘恢复，无需联网）。
//
// **位置**：只在 **设置页** 里（设置 →「Spotify 导入」→「打开 Spotify 导入…」）。
// 这个 sheet **自带局部导航**（歌单列表 ⇄ 歌单详情），**不改主界面的导航目标**；
// 关闭后主窗口仍然停在设置页。

/// Spotify 导入弹窗（**设置自有**：列表与详情都是弹窗内的局部状态）。
struct SpotifyImportSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// 局部导航：当前打开的导入歌单（nil = 停在列表）。
    @State private var playlistID: String?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
        }
        .frame(minWidth: 760, minHeight: 560)
        .onChange(of: model.spotifyPlaylists.map(\.id)) { ids in
            // 详情里的歌单被删除 → 回到列表（不留失效页面）。
            if let current = playlistID, !ids.contains(current) {
                playlistID = nil
            }
        }
    }

    // MARK: - 顶部（返回 / 关闭）

    private var toolbar: some View {
        HStack(spacing: 10) {
            if playlistID != nil {
                Button {
                    playlistID = nil
                } label: {
                    Label("返回歌单列表", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .help("回到已导入的歌单列表")
                .accessibilityLabel("返回歌单列表")
            }
            Spacer(minLength: 8)
            Button("关闭") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .help("关闭 Spotify 导入（主窗口仍停在设置页）")
            .accessibilityLabel("关闭 Spotify 导入")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let playlistID {
            SpotifyImportPlaylistDetailView(playlistID: playlistID)
                .id(playlistID)
        } else {
            SpotifyImportListView { id in
                playlistID = id
            }
        }
    }
}

// MARK: - 已导入歌单列表（弹窗内）

/// 导入歌单列表（**弹窗内容**）：导入入口 + 已导入的歌单 / 关注艺人。
struct SpotifyImportListView: View {
    @EnvironmentObject private var model: AppModel
    /// 打开一个导入歌单（**弹窗内的局部导航**）。
    let onOpenPlaylist: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(
                title: "Spotify 导入",
                subtitle: model.spotifyPlaylists.isEmpty
                    ? "导入官方导出文件里的歌单，逐首匹配到本机曲库或网易云"
                    : "已导入 \(model.spotifyPlaylists.count) 个歌单 · \(model.spotifyArtists.count) 个关注艺人"
            ) {
                PageActionButton(
                    title: "导入文件…",
                    systemImage: "square.and.arrow.down",
                    help: "选择 Spotify 导出的 JSON 文件（可多选）"
                ) {
                    chooseFiles()
                }
                .disabled(model.isReadingSpotifyFiles)
            }

            if model.isReadingSpotifyFiles {
                ProgressView("正在读取并解析文件…")
                    .padding(20)
            } else if let draft = model.spotifyDraft {
                draftSection(draft)
            } else if model.spotifyPlaylists.isEmpty {
                EmptyStateView(
                    systemImage: "square.and.arrow.down",
                    title: "还没有导入 Spotify 歌单",
                    message: "在 Spotify 的「账号 → 隐私 → 下载你的数据」里申请导出，"
                        + "解压后选择 Playlist*.json 导入。只读取元数据，不下载音频。",
                    actionTitle: "选择导出文件…"
                ) {
                    chooseFiles()
                }
            } else {
                playlistsList
            }

            if let issue = model.spotifyIssue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
            }
        }
    }

    // MARK: - 待导入草稿（确认后才落库）

    private func draftSection(_ draft: SpotifyImportSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                title: "待导入",
                subtitle: "确认后才会写入本机导入库（重复导入同一份不会产生重复歌单）"
            )
            LabeledContent("读到") {
                Text("\(draft.fileCount) 个文件")
                    .font(.callout)
            }
            LabeledContent("找到") {
                Text(Self.summaryText(draft))
                    .font(.callout)
            }
            if draft.skippedTrackCount > 0 || draft.skippedPlaylistCount > 0 {
                LabeledContent("跳过") {
                    Text(Self.skippedText(draft))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(draft.issues.enumerated()), id: \.offset) { _, issue in
                Label(issue, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button("导入到本机") {
                    model.confirmSpotifyImport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!draft.hasContent)
                Button("放弃") {
                    model.discardSpotifyDraft()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06))
    }

    // MARK: - 已导入歌单

    private var playlistsList: some View {
        List {
            Section {
                ForEach(model.spotifyPlaylists) { playlist in
                    playlistRow(playlist)
                }
            } header: {
                SectionHeader(
                    title: "已导入的歌单",
                    subtitle: "点歌单可以在这个弹窗里逐首匹配并播放"
                )
                .textCase(nil)
            }

            Section {
                if model.spotifyArtists.isEmpty {
                    Text("这份导出里没有关注艺人。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.spotifyArtists) { artist in
                        HStack(spacing: 12) {
                            Image(systemName: "music.mic")
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            Text(artist.isURLOnly ? "（导出里只有链接，没有名字）" : artist.name)
                                .font(.callout)
                                .foregroundStyle(artist.isURLOnly ? .secondary : .primary)
                            Spacer(minLength: 8)
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                SectionHeader(
                    title: "关注艺人",
                    subtitle: "来自导出文件，只做记录"
                )
                .textCase(nil)
            } footer: {
                Text("本次只导入歌单。艺人条目按导出原样保留，不提供浏览界面。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset)
    }

    private func playlistRow(_ playlist: SpotifyImportedPlaylist) -> some View {
        HStack(spacing: 12) {
            // 歌单本体是 **plain Button**：键盘（空格 / 回车）与 VoiceOver
            // 可以直接激活打开；点击范围仍是整行（弹性空隙也在按钮里）。
            Button {
                onOpenPlaylist(playlist.id)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .font(.body)
                            .lineLimit(1)
                        Text(Self.playlistCaption(playlist, matched: model.spotifyMatchedCount(playlist)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开歌单「\(playlist.name)」")
            .accessibilityLabel("打开歌单 \(playlist.name)")

            // 删除是 **独立按钮**（不触发打开）。
            Button {
                model.removeSpotifyPlaylist(id: playlist.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("删除这个导入歌单（不删除任何已下载的文件）")
            .accessibilityLabel("删除导入歌单 \(playlist.name)")
        }
        .padding(.vertical, 3)
    }

    // MARK: - 文件选取（原生选择器）

    /// 选择导出文件（**原生选择器**，可多选）。
    ///
    /// - 取消 → 什么都不做（安全）；
    /// - 选中 → 逐个读取并解析成草稿（**不落库**）。
    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.json]
        panel.prompt = "导入"
        panel.message = "选择 Spotify 导出包里的 Playlist*.json / YourLibrary.json"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }
        Task { await model.importSpotifyFiles(urls) }
    }

    // MARK: - 文案

    static func summaryText(_ summary: SpotifyImportSummary) -> String {
        var parts: [String] = []
        if !summary.playlists.isEmpty {
            parts.append(summary.playlists.count == 1
                ? "1 个歌单"
                : "\(summary.playlists.count) 个歌单")
        }
        if !summary.artists.isEmpty {
            parts.append(summary.artists.count == 1
                ? "1 个艺人"
                : "\(summary.artists.count) 个艺人")
        }
        return parts.isEmpty ? "没有可导入的内容" : parts.joined(separator: " · ")
    }

    static func skippedText(_ summary: SpotifyImportSummary) -> String {
        var parts: [String] = []
        if summary.skippedTrackCount > 0 {
            parts.append(summary.skippedTrackCount == 1
                ? "1 条播客或不可播放的条目"
                : "\(summary.skippedTrackCount) 条播客或不可播放的条目")
        }
        if summary.skippedPlaylistCount > 0 {
            parts.append(summary.skippedPlaylistCount == 1
                ? "1 个没有曲目的歌单"
                : "\(summary.skippedPlaylistCount) 个没有曲目的歌单")
        }
        return parts.isEmpty ? "没有跳过任何内容" : parts.joined(separator: " · ")
    }

    static func playlistCaption(_ playlist: SpotifyImportedPlaylist, matched: Int) -> String {
        var parts = ["共\(playlist.tracks.count)首"]
        parts.append("已匹配 \(matched)")
        if playlist.skippedTrackCount > 0 {
            parts.append("跳过 \(playlist.skippedTrackCount) 条")
        }
        parts.append("来自 \(playlist.sourceFileName)")
        return parts.joined(separator: " · ")
    }
}
