import AlgerKit
import SwiftUI

// MARK: - 逐条匹配（sheet）：本机曲库 + 网易在线搜索
//
// 一个 Spotify 条目在这里完成 **手动确认**：
// - **本机曲库**：`SpotifyTrackMatcher` 对 `model.localLibrary` 的曲目打分，
//   置信 / 歧义都列出（置信的带「Best match」标记），点「Use」才落地；
// - **网易在线**：`BridgeService.searchSongs`（曲名+艺人作关键词），结果
//   逐条「Use This Match」；断网 / 服务未连接给真实状态行（不造假结果）；
// - **来源透明**：已确认的匹配显示来源（NetEase / On This Device），可移除。

struct SpotifyMatchSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: SpotifyImportStore
    let track: SpotifyImportedTrack

    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var searchState: SearchState = .idle
    @State private var results: [RemoteSong] = []
    @State private var isSearching = false

    enum SearchState: Equatable {
        case idle
        case empty
        case offline
        case unavailable
        case failed(String)
    }

    init(store: SpotifyImportStore, track: SpotifyImportedTrack) {
        self.store = store
        self.track = track
        let artist = track.artistName.isEmpty ? "" : " \(track.artistName)"
        _query = State(initialValue: (track.name + artist).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        NavigationStack {
            List {
                spotifySection
                localSection
                onlineSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Find Match")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Spotify 条目（来源标清楚）

    private var spotifySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(track.name)
                    .font(.headline)
                Text([track.displayArtist, track.albumName].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if track.durationMs > 0 {
                    Text(RemoteSongActionRow.durationText(track.durationMs))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
            if let match = store.match(for: track.matchKey) {
                currentMatchRow(match)
            }
        } header: {
            Text("Spotify Track")
        } footer: {
            Text("Confirm a match below to play, download or add this track. Nothing is matched automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func currentMatchRow(_ match: SpotifyConfirmedMatch) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(match.song.name)
                    .font(.subheadline)
                Text(match.isLocal ? "On This Device" : "NetEase Cloud Music")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove Match", role: .destructive) {
                store.clearMatch(key: track.matchKey)
            }
            .font(.footnote)
        }
    }

    // MARK: - 本机曲库

    private var localSection: some View {
        Section {
            if localCandidates.isEmpty {
                Text("No nearby tracks on this device")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(localCandidates) { candidate in
                localCandidateRow(candidate)
            }
        } header: {
            Text("On This Device")
        }
    }

    /// 本机候选（matcher 排序；置信候选带「Best match」）。
    private struct LocalCandidate: Identifiable {
        let track: LocalTrack
        let isBest: Bool
        var id: String { track.id }
    }

    private var localCandidates: [LocalCandidate] {
        let library = model.localLibrary.tracks
        guard !library.isEmpty else { return [] }
        let verdict = SpotifyTrackMatcher.verdict(
            for: track,
            candidates: library.map(SpotifyMatchCandidate.init(track:))
        )
        let ordered: [SpotifyMatchCandidate]
        let best: Bool
        switch verdict {
        case .confident(let candidates):
            ordered = candidates
            best = true
        case .ambiguous(let candidates):
            ordered = candidates
            best = false
        case .none:
            return []
        }
        let byURL: [URL: LocalTrack] = library.reduce(into: [:]) { map, track in
            if map[track.url] == nil { map[track.url] = track }
        }
        var seen = Set<URL>()
        var candidates: [LocalCandidate] = []
        for candidate in ordered {
            guard let url = candidate.localURL, !seen.contains(url), let track = byURL[url] else { continue }
            seen.insert(url)
            candidates.append(LocalCandidate(track: track, isBest: best && candidates.isEmpty))
        }
        return candidates
    }

    private func localCandidateRow(_ candidate: LocalCandidate) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.track.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text([candidate.track.artistText, candidate.track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if candidate.isBest {
                    Text("Best match")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                }
            }
            Spacer(minLength: 0)
            Button("Use") {
                let reference = model.localLibrary.playlists.reference(for: candidate.track)
                store.confirmMatch(key: track.matchKey, track: candidate.track, reference: reference)
                dismiss()
            }
            .buttonStyle(.bordered)
            .font(.footnote)
        }
    }

    // MARK: - 网易在线搜索

    private var onlineSection: some View {
        Section {
            HStack(spacing: 10) {
                TextField("Search NetEase Cloud Music", text: $query)
                    .textInputAutocapitalization(.never)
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
                .disabled(isSearching || trimmedQuery.isEmpty)
            }
            switch searchState {
            case .idle:
                EmptyView()
            case .empty:
                Text("No results for this search")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .offline:
                CatalogStatusRow(state: .offline)
            case .unavailable:
                CatalogStatusRow(
                    state: .unavailable,
                    onRetry: { Task { await model.connectBridge() } }
                )
            case .failed(let message):
                CatalogStatusRow(state: .failed(message), onRetry: { Task { await search() } })
            }
            ForEach(results, id: \.id) { song in
                onlineResultRow(song)
            }
        } header: {
            Text("Search NetEase Cloud Music")
        } footer: {
            Text("Search with the track title and artist if the artist is unknown.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func onlineResultRow(_ song: RemoteSong) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(song.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text([song.artistText, song.album.name].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Use This Match") {
                store.confirmMatch(key: track.matchKey, song: song)
                dismiss()
            }
            .buttonStyle(.bordered)
            .font(.footnote)
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func search() async {
        let keywords = trimmedQuery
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
            let (songs, _) = try await service.searchSongs(keywords: keywords, limit: 10)
            results = songs
            searchState = songs.isEmpty ? .empty : .idle
        } catch {
            searchState = .failed(DownloadStore.describe(error))
        }
    }
}
