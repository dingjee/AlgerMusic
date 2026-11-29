import AlgerKit
import SwiftUI

// MARK: - 导入歌单详情（原曲序 + 逐条匹配 + 按匹配队列播放）
//
// - **保序**：曲目按 Spotify 导出的原顺序展示（带序号）；
// - **匹配**：未匹配条目走「Find Match」；已确认的网易匹配直接获得
//   `RemoteSongActionRow` 的播放 / 下载 / 加入本地歌单能力；
// - **按序播放**：「Play Matched」把 **已确认匹配** 的条目按原曲序组装成
//   现有播放队列（`PlayerController.play(items:startAt:)`）；
// - **无自动下载**：导入与匹配都不触发下载，下载始终是逐首用户动作。

struct SpotifyImportPlaylistDetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: SpotifyImportStore
    let playlist: SpotifyImportedPlaylist

    /// 正在找匹配的条目（sheet）。
    @State private var matchingTrack: SpotifyImportedTrack?
    /// 「移除匹配」确认条目（sheet 二次确认可省：清除即可重选，直接执行）。
    @State private var confirmingClearKey: String?

    var body: some View {
        List {
            summarySection
            tracksSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $matchingTrack) { track in
            SpotifyMatchSheet(store: store, track: track)
        }
        .alert(
            "Remove this match?",
            isPresented: Binding(
                get: { confirmingClearKey != nil },
                set: { if !$0 { confirmingClearKey = nil } }
            )
        ) {
            Button("Remove Match", role: .destructive) {
                if let key = confirmingClearKey { store.clearMatch(key: key) }
                confirmingClearKey = nil
            }
            Button("Cancel", role: .cancel) { confirmingClearKey = nil }
        } message: {
            Text("The track goes back to “Unmatched”. You can find a match again at any time.")
        }
    }

    // MARK: - 概要

    private var summarySection: some View {
        Section {
            Button {
                playMatched()
            } label: {
                Label {
                    Text(matchedCount > 0 ? "Play Matched" : "Play Matched (no matches yet)")
                } icon: {
                    Image(systemName: "play.circle")
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .disabled(matchedCount == 0)
            LabeledContent("Tracks") {
                Text(AppStrings.trackCount(playlist.tracks.count))
                    .font(.footnote)
            }
            LabeledContent("Matched") {
                Text("\(matchedCount)")
                    .font(.footnote)
            }
            if playlist.skippedTrackCount > 0 {
                LabeledContent("Skipped in Spotify export") {
                    Text("\(playlist.skippedTrackCount)")
                        .font(.footnote)
                }
            }
            LabeledContent("Source") {
                Text("Spotify · \(playlist.sourceFileName)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        } footer: {
            Text("Tracks keep their original Spotify order. Unmatched tracks stay viewable offline; play and download become available once you confirm a match.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 曲目列表（原曲序）

    private var tracksSection: some View {
        Section("Tracks") {
            ForEach(Array(playlist.tracks.enumerated()), id: \.offset) { index, track in
                row(for: track, position: index + 1)
            }
        }
    }

    @ViewBuilder
    private func row(for track: SpotifyImportedTrack, position: Int) -> some View {
        let match = store.match(for: track.matchKey)
        if let match, match.isNetease {
            RemoteSongActionRow(song: match.song.remoteSong) {
                play(from: track)
            }
            .swipeActions {
                Button("Change Match") { matchingTrack = track }
                Button("Remove Match", role: .destructive) { confirmingClearKey = track.matchKey }
            }
        } else if let match, match.isLocal {
            SpotifyLocalMatchRow(match: match, onPlay: { play(from: track) })
                .swipeActions {
                    Button("Change Match") { matchingTrack = track }
                    Button("Remove Match", role: .destructive) { confirmingClearKey = track.matchKey }
                }
        } else {
            SpotifyUnmatchedTrackRow(track: track, position: position) {
                matchingTrack = track
            }
        }
    }

    // MARK: - 数据

    private var matchedCount: Int {
        store.matchedCount(of: playlist)
    }

    // MARK: - 播放

    /// 点一首已匹配曲目：从它在 **匹配队列**（原曲序）里的位置开始播。
    private func play(from track: SpotifyImportedTrack) {
        let queue = matchedQueue()
        guard let entry = queue.entries.first(where: { $0.key == track.matchKey }) else { return }
        model.player.play(items: queue.items, startAt: entry.index)
    }

    /// 「Play Matched」：已确认匹配条目按原曲序整列播放。
    private func playMatched() {
        let queue = matchedQueue()
        guard !queue.items.isEmpty else { return }
        model.player.play(items: queue.items, startAt: 0)
    }

    /// 匹配队列：原曲序 + 只含已确认条目（网易 → 远端；本机 → 本地文件）。
    private func matchedQueue() -> (items: [PlayerController.QueueItem], entries: [(key: String, index: Int)]) {
        var items: [PlayerController.QueueItem] = []
        var entries: [(key: String, index: Int)] = []
        for track in playlist.tracks {
            guard let match = store.match(for: track.matchKey) else { continue }
            if match.isNetease {
                items.append(.remote(match.song.remoteSong))
            } else if let reference = match.localReference,
                      let local = model.localLibrary.track(reference: reference) {
                items.append(.local(match.song.remoteSong, url: local.url))
            } else {
                continue
            }
            entries.append((key: track.matchKey, index: items.count - 1))
        }
        return (items, entries)
    }
}

// MARK: - 未匹配条目行

/// Spotify 原始条目（尚未匹配）：序号 + 元数据 + 「Find Match」。
struct SpotifyUnmatchedTrackRow: View {
    let track: SpotifyImportedTrack
    let position: Int
    let onFindMatch: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("\(position)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(minWidth: 22, alignment: .center)
            VStack(alignment: .leading, spacing: 3) {
                Text(track.name)
                    .font(.body)
                    .lineLimit(2)
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("Unmatched · Spotify")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 0)
            Button {
                onFindMatch()
            } label: {
                Text("Find Match")
                    .font(.footnote.weight(.medium))
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        [track.displayArtist, track.albumName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

// MARK: - 本机匹配条目行

/// 匹配到 **本机文件** 的条目：直接播放本机文件（没有下载箭头——文件已就位）。
struct SpotifyLocalMatchRow: View {
    @EnvironmentObject private var model: AppModel
    let match: SpotifyConfirmedMatch
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let track = resolvedTrack {
                Button(action: onPlay) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(match.song.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(caption(for: track))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppStrings.playLabel(match.song.name))
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text(match.song.name)
                        .font(.body)
                        .lineLimit(2)
                    Text("The matched file is no longer in the Downloads folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            Text("On This Device")
                .font(.caption2)
                .foregroundStyle(.green)
        }
        .padding(.vertical, 2)
    }

    private var resolvedTrack: LocalTrack? {
        guard let reference = match.localReference else { return nil }
        return model.localLibrary.track(reference: reference)
    }

    private func caption(for track: LocalTrack) -> String {
        [track.artistText, track.album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
