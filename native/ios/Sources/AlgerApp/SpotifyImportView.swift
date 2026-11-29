import AlgerKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Spotify 文件导入（入口页）
//
// 用户 **主动** 从 Spotify 官方「下载你的数据」导出包（解压后）选择
// `Playlist*.json` / `YourLibrary.json` 导入。边界：
// - **无 OAuth、无 Spotify 接口调用**：只读用户选中的本地文件；
// - **导入需确认**：先解析出草稿预览（含跳过说明），用户点「导入」才落库；
// - **不批量下载**：导入只记录元数据，播放 / 下载都是逐首用户动作；
// - 导入库 **可离线查看**；每文件大小有上限（防误选超大文件）。
//
// 设置页由 UI owner 挂 `NavigationLink { SpotifyImportView() }` 进入。

struct SpotifyImportView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var store: SpotifyImportStore

    @State private var showingFilePicker = false
    @State private var isReadingFiles = false
    /// 解析完成、等待用户确认的草稿批次。
    @State private var draft: SpotifyImportSummary?
    /// 最近一次导入结果（一行汇总文案）。
    @State private var lastOutcome: String?
    @State private var alertMessage: String?

    /// 单个导出文件的大小上限（官方整年数据可能不小，25MB 足够容错）。
    static let maxFileBytes = 25 * 1024 * 1024

    init() {
        _store = StateObject(wrappedValue: SpotifyImportStore(
            fileURL: SpotifyImportStore.defaultFileURL(),
            mediaRoot: SpotifyImportStore.defaultMediaRoot()
        ))
    }

    var body: some View {
        List {
            introSection
            if isReadingFiles {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Reading files…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let draft {
                draftSection(draft)
            }
            if let lastOutcome {
                Section {
                    Text(lastOutcome)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            playlistsSection
            artistsSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Import from Spotify")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: [.json],
            allowsMultipleSelection: true
        ) { result in
            handlePick(result)
        }
        .alert("Could not read the files", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        // 重启恢复：读盘幂等（已有数据原样保留）。
        .task { store.load() }
    }

    // MARK: - 说明与选文件

    private var introSection: some View {
        Section {
            Button {
                showingFilePicker = true
            } label: {
                Label("Choose Files…", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
        } header: {
            Text("Spotify Export Files")
        } footer: {
            Text("Import the account data you exported from Spotify (Account → Privacy → Download your data). Unzip the archive first, then choose the Playlist*.json and YourLibrary.json files. Files stay on this device: Spotify audio and cover art are never imported, and nothing is downloaded automatically. Each file can be up to \(Self.maxFileMB) MB.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static var maxFileMB: Int { maxFileBytes / (1024 * 1024) }

    // MARK: - 导入确认（草稿预览）

    private func draftSection(_ draft: SpotifyImportSummary) -> some View {
        Section {
            LabeledContent("Found") {
                Text(Self.summaryText(draft))
                    .font(.footnote)
            }
            if draft.skippedTrackCount > 0 || draft.skippedPlaylistCount > 0 {
                LabeledContent("Skipped") {
                    Text(Self.skippedText(draft))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Array(draft.issues.enumerated()), id: \.offset) { _, issue in
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                confirmImport(draft)
            } label: {
                Text("Import to This Device")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(!draft.hasContent)
            Button("Discard", role: .destructive) {
                self.draft = nil
            }
            .frame(maxWidth: .infinity)
        } header: {
            Text("Ready to Import")
        } footer: {
            Text("Review the summary above, then confirm. Playlists keep their original track order; you match tracks to the catalogs yourself afterwards.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 导入歌单 / 关注艺人

    private var playlistsSection: some View {
        Section {
            if store.playlists.isEmpty {
                Text(emptyText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(store.playlists) { playlist in
                NavigationLink {
                    SpotifyImportPlaylistDetailView(store: store, playlist: playlist)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .font(.body)
                            .lineLimit(1)
                        Text(playlistsCaption(playlist))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        store.removePlaylist(id: playlist.id)
                    }
                }
            }
        } header: {
            Text("Playlists")
        }
    }

    private var artistsSection: some View {
        Section {
            ForEach(store.artists) { artist in
                NavigationLink {
                    SpotifyImportArtistDetailView(store: store, artist: artist)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(artist.isURLOnly ? "Name unavailable" : artist.name)
                            .font(.body)
                            .lineLimit(1)
                            .foregroundStyle(artist.isURLOnly ? .secondary : .primary)
                        Text(artistsCaption(artist))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        store.removeArtist(id: artist.id)
                    }
                }
            }
        } header: {
            Text("Followed Artists")
        } footer: {
            if !store.artists.isEmpty {
                Text("Artists shown as “Name unavailable” only carry a Spotify URI in the export: add a search term on their page, or open Spotify.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyText: String {
        draft == nil && store.artists.isEmpty
            ? "Nothing imported yet. Choose your Spotify export files above."
            : "No playlists in these files."
    }

    // MARK: - 行副标题

    private func playlistsCaption(_ playlist: SpotifyImportedPlaylist) -> String {
        let matched = store.matchedCount(of: playlist)
        var parts = [AppStrings.trackCount(playlist.tracks.count)]
        parts.append("\(matched) matched")
        if playlist.skippedTrackCount > 0 {
            parts.append("\(playlist.skippedTrackCount) skipped")
        }
        parts.append("from \(playlist.sourceFileName)")
        return parts.joined(separator: " · ")
    }

    private func artistsCaption(_ artist: SpotifyImportedArtist) -> String {
        var parts = ["Spotify"]
        if let type = SpotifyEntityURI.entityType(from: artist.uri) {
            parts.append(type)
        }
        if artist.isURLOnly { parts.append("Needs a search term") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 文件选取 / 解析 / 确认

    private func handlePick(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            alertMessage = "Could not open the files: \(error.localizedDescription)"
            return
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task { await readAndParse(urls) }
        }
    }

    /// 读文件（安全作用域 + 大小上限）→ 后台解析 → 主线程出草稿。
    private func readAndParse(_ urls: [URL]) async {
        isReadingFiles = true
        defer { isReadingFiles = false }
        do {
            let files = try await Task.detached(priority: .userInitiated) {
                try Self.readFiles(urls)
            }.value
            var summary = await Task.detached(priority: .userInitiated) {
                SpotifyDataParser.aggregate(files.reads)
            }.value
            summary.issues.append(contentsOf: files.issues)
            draft = summary
            lastOutcome = nil
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func confirmImport(_ draft: SpotifyImportSummary) {
        let outcome = store.apply(draft)
        lastOutcome = Self.outcomeText(outcome, summary: draft)
        self.draft = nil
    }

    // MARK: - 文案

    static func summaryText(_ summary: SpotifyImportSummary) -> String {
        var parts: [String] = []
        if !summary.playlists.isEmpty {
            parts.append(summary.playlists.count == 1 ? "1 playlist" : "\(summary.playlists.count) playlists")
        }
        if !summary.artists.isEmpty {
            parts.append(summary.artists.count == 1 ? "1 artist" : "\(summary.artists.count) artists")
        }
        return parts.isEmpty ? "No importable data" : parts.joined(separator: " · ")
    }

    static func skippedText(_ summary: SpotifyImportSummary) -> String {
        var parts: [String] = []
        if summary.skippedTrackCount > 0 {
            parts.append(summary.skippedTrackCount == 1
                ? "1 podcast or non-playable item"
                : "\(summary.skippedTrackCount) podcasts or non-playable items")
        }
        if summary.skippedPlaylistCount > 0 {
            parts.append(summary.skippedPlaylistCount == 1
                ? "1 playlist without tracks"
                : "\(summary.skippedPlaylistCount) playlists without tracks")
        }
        return parts.joined(separator: " · ")
    }

    static func outcomeText(_ outcome: SpotifyImportStore.ImportOutcome, summary: SpotifyImportSummary) -> String {
        var parts: [String] = []
        if outcome.newPlaylists > 0 {
            parts.append(outcome.newPlaylists == 1 ? "1 new playlist" : "\(outcome.newPlaylists) new playlists")
        }
        if outcome.updatedPlaylists > 0 {
            parts.append(outcome.updatedPlaylists == 1 ? "1 playlist updated" : "\(outcome.updatedPlaylists) playlists updated")
        }
        if outcome.unchangedPlaylists > 0 {
            parts.append(outcome.unchangedPlaylists == 1 ? "1 playlist already imported" : "\(outcome.unchangedPlaylists) playlists already imported")
        }
        if outcome.newArtists > 0 {
            parts.append(outcome.newArtists == 1 ? "1 new artist" : "\(outcome.newArtists) new artists")
        }
        if outcome.updatedArtists > 0 {
            parts.append(outcome.updatedArtists == 1 ? "1 artist updated" : "\(outcome.updatedArtists) artists updated")
        }
        if outcome.unchangedArtists > 0 {
            parts.append(outcome.unchangedArtists == 1 ? "1 artist already imported" : "\(outcome.unchangedArtists) artists already imported")
        }
        return parts.isEmpty ? "Nothing new to import." : "Imported: " + parts.joined(separator: ", ") + "."
    }

    // MARK: - 文件读取（安全作用域 + 大小上限）

    struct FileRead {
        var name: String
        var data: Data
    }

    struct FilesReadResult {
        var reads: [(name: String, data: Data)]
        var issues: [String]
    }

    /// 逐文件：进入安全作用域 → 校验大小 → 读出 Data → 退出作用域。
    /// 单个文件失败不中断整批（问题进 `issues`）。
    static func readFiles(_ urls: [URL]) throws -> FilesReadResult {
        var reads: [(name: String, data: Data)] = []
        var issues: [String] = []
        let fileManager = FileManager.default
        for url in urls {
            let name = url.lastPathComponent
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            guard fileManager.fileExists(atPath: url.path) else {
                issues.append("\(name) is no longer available.")
                continue
            }
            if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
               let size = attributes[.size] as? Int64,
               size > maxFileBytes {
                issues.append("\(name) is larger than \(maxFileMB) MB and was skipped.")
                continue
            }
            do {
                let data = try Data(contentsOf: url)
                reads.append((name: name, data: data))
            } catch {
                issues.append("\(name) could not be read: \(error.localizedDescription)")
            }
        }
        return FilesReadResult(reads: reads, issues: issues)
    }
}
