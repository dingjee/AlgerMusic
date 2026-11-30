import AlgerKit
import SwiftUI

// MARK: - 逐条匹配（sheet）：本机曲库 + 网易在线搜索
//
// 一个 Spotify 条目在这里完成 **手动确认**：
// - **本机曲库**：`SpotifyTrackMatcher` 对本机曲库曲目打分，
//   置信 / 歧义都列出（置信的带「最佳匹配」标记），点「使用」才落地；
// - **网易在线**：`BridgeService.searchSongs`（曲名+艺人作关键词），结果
//   逐条「使用此匹配」；断网 / 服务失败给真实原因（不造假结果）；
// - **来源透明**：已确认的匹配显示来源（网易云 / 本机文件），可移除。

struct SpotifyMatchSheet: View {
    @EnvironmentObject private var model: AppModel
    let track: SpotifyImportedTrack

    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var onlineResults: [RemoteSong] = []
    @State private var onlineState: OnlineState = .idle
    @State private var isSearching = false
    /// 本机候选（**算一次就缓存**：曲库可能很大，不能每次输入都重算）。
    @State private var localCandidates: [LocalCandidate] = []

    /// 在线搜索的状态（**区分空结果与失败**）。
    private enum OnlineState: Equatable {
        case idle
        case empty
        case failed(String)
    }

    init(track: SpotifyImportedTrack) {
        self.track = track
        let artist = track.artistName.isEmpty ? "" : " \(track.artistName)"
        _query = State(initialValue: (track.name + artist).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 头部：Spotify 条目本身（来源标清楚）。
            VStack(alignment: .leading, spacing: 4) {
                Text("找匹配")
                    .font(.headline)
                Text(track.name)
                    .font(.body)
                    .lineLimit(2)
                Text([track.displayArtist, track.albumName]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if track.durationMs > 0 {
                    Text(formatDuration(Double(track.durationMs) / 1000))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let match = model.spotifyMatches[track.matchKey] {
                    HStack(spacing: 8) {
                        Text(match.isLocal ? "已匹配本机文件：\(match.song.name)" : "已匹配网易云：\(match.song.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button("移除匹配", role: .destructive) {
                            model.clearSpotifyMatch(key: track.matchKey)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    localSection
                    onlineSection
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }

            Divider()

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: 520)
        .task(id: track.matchKey) {
            localCandidates = Self.computeLocalCandidates(track: track, library: model.localSongs)
        }
    }

    // MARK: - 本机曲库

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "本机曲库", subtitle: "按曲名与艺人匹配，需你确认后才会生效")
            if localCandidates.isEmpty {
                Text(model.localSongs.isEmpty
                    ? "本机还没有曲库记录，先扫描音乐目录。"
                    : "本机曲库里没有相近的曲目。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(localCandidates) { candidate in
                    localCandidateRow(candidate)
                }
            }
        }
    }

    /// 本机候选（matcher 排序；置信候选带「最佳匹配」）。
    private struct LocalCandidate: Identifiable {
        let track: TrackRecord
        let isBest: Bool
        var id: String { track.path }
    }

    /// 计算本机候选（**纯函数**：曲库 + Spotify 条目 → 候选列表）。
    private static func computeLocalCandidates(
        track: SpotifyImportedTrack,
        library: [TrackRecord]
    ) -> [LocalCandidate] {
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
        var byPath: [String: TrackRecord] = [:]
        for record in library where byPath[record.path] == nil {
            byPath[record.path] = record
        }
        var seen = Set<String>()
        var candidates: [LocalCandidate] = []
        for candidate in ordered {
            guard let path = candidate.localPath, !seen.contains(path), let record = byPath[path] else { continue }
            seen.insert(path)
            candidates.append(LocalCandidate(track: record, isBest: best && candidates.isEmpty))
        }
        return candidates
    }

    private func localCandidateRow(_ candidate: LocalCandidate) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.track.displayTitle)
                    .font(.callout)
                    .lineLimit(1)
                Text([candidate.track.artist, candidate.track.album]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if candidate.isBest {
                    Text("最佳匹配")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                }
            }
            Spacer(minLength: 8)
            Button("使用") {
                // **落盘失败就不关闭**：匹配已回滚，留在面板里可以直接重试。
                if model.confirmSpotifyMatch(key: track.matchKey, track: candidate.track) {
                    dismiss()
                }
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - 网易在线搜索

    private var onlineSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "网易云搜索", subtitle: "用曲名与艺人搜索，结果需要你确认")
            HStack(spacing: 8) {
                TextField("搜索网易云", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await search() } }
                Button {
                    Task { await search() }
                } label: {
                    if isSearching {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                }
                .disabled(isSearching || trimmedQuery.isEmpty)
            }
            switch onlineState {
            case .idle:
                EmptyView()
            case .empty:
                Text("没有搜到结果，换个关键词再试。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                HStack(spacing: 8) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Button("重试") { Task { await search() } }
                        .buttonStyle(.link)
                }
            }
            ForEach(onlineResults) { song in
                onlineResultRow(song)
            }
        }
    }

    private func onlineResultRow(_ song: RemoteSong) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(song.name)
                    .font(.callout)
                    .lineLimit(1)
                Text([song.artistText, song.album.name]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("使用此匹配") {
                // **落盘失败就不关闭**：匹配已回滚，留在面板里可以直接重试。
                if model.confirmSpotifyMatch(key: track.matchKey, song: song) {
                    dismiss()
                }
            }
            .buttonStyle(.bordered)
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 在线搜索（**失败显示真实原因**，不伪装成「没有结果」）。
    private func search() async {
        let keywords = trimmedQuery
        guard !keywords.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        do {
            let (songs, _) = try await model.environment.bridge.searchSongs(
                keywords: keywords,
                limit: 10,
                offset: 0
            )
            guard !Task.isCancelled else { return }
            onlineResults = songs
            onlineState = songs.isEmpty ? .empty : .idle
        } catch {
            guard !Task.isCancelled else { return }
            onlineResults = []
            onlineState = .failed("搜索失败：\(AppModel.describe(error))")
        }
    }
}
