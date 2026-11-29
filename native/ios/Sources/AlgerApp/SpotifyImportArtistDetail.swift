import AlgerKit
import SwiftUI

// MARK: - 导入关注艺人详情：本地目录匹配 + 网易目录搜索 + 打开 Spotify
//
// - **有名字**：预填搜索词，本地艺人（`searchLocal`）与网易艺人目录
//   （`searchOnlineCatalog(kind: .artist)`）都能搜；网易结果打开 **现有**
//   艺人热门曲目页（`CatalogSongListView` + `artistTopSongs`）；
// - **只有 URI**（官方导出可能不带名字）：如实显示「Name unavailable」，
//   用户补搜索词，或打开 Spotify 公开网页；
// - 断网 / 服务未连接给真实状态行；本地匹配不受网络影响。

struct SpotifyImportArtistDetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: SpotifyImportStore
    let artist: SpotifyImportedArtist

    @State private var term: String
    @State private var searchState: CatalogLoadState = .idle
    @State private var results: [OnlineCatalogItem] = []
    @State private var isSearching = false

    init(store: SpotifyImportStore, artist: SpotifyImportedArtist) {
        self.store = store
        self.artist = artist
        _term = State(initialValue: artist.name)
    }

    var body: some View {
        List {
            headerSection
            localSection
            onlineSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(artist.isURLOnly ? "Artist" : artist.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 头部（URI / 来源 / 打开 Spotify）

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(artist.isURLOnly ? "Name unavailable" : artist.name)
                    .font(.headline)
                Text(artist.isURLOnly
                    ? "The Spotify export only carries a URI for this artist. Add a search term below, or open Spotify."
                    : "Followed artist imported from your Spotify account data.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if !artist.uri.isEmpty {
                    Text(artist.uri)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 2)
            if let url = SpotifyEntityURI.webURL(from: artist.uri) {
                Link(destination: url) {
                    Label("Open in Spotify", systemImage: "safari")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
        } header: {
            Text("Spotify Artist")
        }
    }

    // MARK: - 本机曲库

    private var localSection: some View {
        Section {
            let matches = localArtists
            if matches.isEmpty {
                Text(localMatchesEmptyText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(matches) { local in
                NavigationLink {
                    SpotifyLocalArtistTracksView(artist: local)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(local.displayName)
                            .font(.subheadline)
                        Text(AppStrings.trackCount(local.trackCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("On This Device")
        }
    }

    private var localArtists: [LocalArtist] {
        let keyword = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        return model.localLibrary.searchLocal(keyword).artists
    }

    private var localMatchesEmptyText: String {
        term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Add a search term to look for this artist on this device."
            : "No artist with this name on this device."
    }

    // MARK: - 网易艺人目录

    private var onlineSection: some View {
        Section {
            HStack(spacing: 10) {
                TextField("Artist name", text: $term)
                    .submitLabel(.search)
                Button {
                    Task { await search() }
                } label: {
                    if isSearching {
                        ProgressView()
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                }
                .disabled(isSearching || trimmedTerm.isEmpty)
            }
            switch searchState {
            case .idle, .loaded:
                EmptyView()
            case .loading:
                CatalogStatusRow(state: .loading)
            case .empty:
                Text("No artist results for this search")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .offline:
                CatalogStatusRow(state: .offline)
            case .needLogin:
                EmptyView()
            case .unavailable:
                CatalogStatusRow(
                    state: .unavailable,
                    onRetry: { Task { await model.connectBridge() } }
                )
            case .failed(let message):
                CatalogStatusRow(state: .failed(message), onRetry: { Task { await search() } })
            }
            ForEach(results) { item in
                NavigationLink {
                    // 现有艺人热门曲目页（阶段 3 组件，只读）。
                    CatalogSongListView(title: item.name) { service in
                        try await service.artistTopSongs(id: item.id)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.subheadline)
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        } header: {
            Text("Search NetEase Cloud Music")
        } footer: {
            Text("Results open the artist's top tracks, where you can play, download and add songs to local playlists.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var trimmedTerm: String {
        term.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func search() async {
        let keywords = trimmedTerm
        guard !keywords.isEmpty else { return }
        guard let service = model.service else {
            searchState = .unavailable
            return
        }
        guard model.isOnline else {
            searchState = .offline
            return
        }
        isSearching = true
        defer { isSearching = false }
        do {
            let (items, _) = try await service.searchOnlineCatalog(keywords: keywords, kind: .artist, limit: 20)
            results = items
            searchState = items.isEmpty ? .empty : .loaded
        } catch {
            searchState = .failed(DownloadStore.describe(error))
        }
    }
}

// MARK: - 本机艺人曲目列表（匹配到本机艺人后的离线可播视图）

struct SpotifyLocalArtistTracksView: View {
    @EnvironmentObject private var model: AppModel
    let artist: LocalArtist

    var body: some View {
        List(artist.tracks) { track in
            Button {
                model.play(local: track)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text([track.artistText, track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppStrings.playLabel(track.name))
        }
        .listStyle(.insetGrouped)
        .navigationTitle(artist.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}
