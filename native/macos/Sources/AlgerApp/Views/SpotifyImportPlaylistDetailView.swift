import AlgerKit
import SwiftUI

// MARK: - 导入歌单详情（原曲序 + 逐条匹配 + 按匹配队列播放）
//
// - **保序**：曲目按 Spotify 导出的原顺序展示（带序号）；同一首歌重复出现也逐条保留；
// - **匹配**：未匹配条目走「找匹配」；已确认的匹配直接获得现有的播放 /
//   加入临时播放 / 加入本地歌单能力（复用 `AppModel` 的既有入口）；
// - **按序播放**：「播放已匹配」把 **已确认匹配** 的条目按原曲序组装成
//   现有播放队列（`PlayerController.replaceQueue`）；
// - **无自动下载**：导入与匹配都不触发下载，下载始终是逐首用户动作；
// - **文件消失可重配**：本机匹配的文件不在了 → 明确提示并可重新匹配。

struct SpotifyImportPlaylistDetailView: View {
    @EnvironmentObject private var model: AppModel
    let playlistID: String
    /// 正在找匹配的条目（sheet）。
    @State private var matchingTrack: SpotifyImportedTrack?

    private var playlist: SpotifyImportedPlaylist? {
        model.spotifyPlaylists.first { $0.id == playlistID }
    }

    var body: some View {
        Group {
            if let playlist {
                VStack(alignment: .leading, spacing: 0) {
                    PageHeader(
                        title: playlist.name,
                        subtitle: "共\(playlist.tracks.count)首 · 已匹配\(model.spotifyMatchedCount(playlist))首 · 来自 \(playlist.sourceFileName)"
                    ) {
                        PageActionButton(
                            title: "播放已匹配",
                            systemImage: "play.circle",
                            help: "按 Spotify 原始顺序播放已确认匹配的曲目"
                        ) {
                            playMatched()
                        }
                        .disabled(matchedQueue().items.isEmpty)
                    }
                    if playlist.skippedTrackCount > 0 {
                        Label(
                            "Spotify 导出里有 \(playlist.skippedTrackCount) 条播客或不可播放的条目，导入时已跳过。",
                            systemImage: "info.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                    }
                    tracksList(playlist)
                }
            } else {
                EmptyStateView(
                    systemImage: "exclamationmark.triangle",
                    title: "导入歌单不存在",
                    message: "它可能已被删除。回到 Spotify 导入页看看。"
                )
            }
        }
        .sheet(item: $matchingTrack) { track in
            SpotifyMatchSheet(track: track)
                .environmentObject(model)
        }
    }

    // MARK: - 曲目列表（原曲序）

    private func tracksList(_ playlist: SpotifyImportedPlaylist) -> some View {
        List {
            ForEach(Array(playlist.tracks.enumerated()), id: \.offset) { index, track in
                row(for: track, index: index)
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private func row(for track: SpotifyImportedTrack, index: Int) -> some View {
        let match = model.spotifyMatches[track.matchKey]
        if let match, match.isNetease {
            TrackRowView(
                title: match.song.name,
                subtitle: subtitle(artist: match.song.artistText, album: match.song.albumName),
                trailingText: match.song.durationMs > 0
                    ? formatDuration(Double(match.song.durationMs) / 1000)
                    : nil,
                isCurrent: model.player.current?.id == "netease:\(match.song.id)",
                onPlay: { play(trackIndex: index) }
            ) {
                AddToPlaylistMenu(result: .remote(match.song.remoteSong)) {
                    Image(systemName: "plus")
                }
                Button {
                    matchingTrack = track
                } label: {
                    Image(systemName: "link.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("更换匹配")
            }
            .contextMenu {
                matchMenu(for: track)
            }
        } else if let match, match.isLocal, let local = resolvedLocalTrack(match) {
            TrackRowView(
                title: local.displayTitle,
                subtitle: subtitle(artist: local.artist, album: local.album),
                trailingText: local.durationMs > 0
                    ? formatDuration(Double(local.durationMs) / 1000)
                    : nil,
                isCurrent: model.player.current?.id == "path:\(local.path)",
                onPlay: { play(trackIndex: index) }
            ) {
                AddToPlaylistMenu(result: .local(local)) {
                    Image(systemName: "plus")
                }
                Button {
                    matchingTrack = track
                } label: {
                    Image(systemName: "link.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("更换匹配")
            }
            .contextMenu {
                matchMenu(for: track)
            }
        } else {
            // 未匹配 / 本机文件已消失：明确说明，并给「找匹配」入口。
            unmatchedRow(for: track, position: index + 1, localFileMissing: match?.isLocal == true)
        }
    }

    @ViewBuilder
    private func matchMenu(for track: SpotifyImportedTrack) -> some View {
        Button("更换匹配…") {
            matchingTrack = track
        }
        Button("移除匹配", role: .destructive) {
            model.clearSpotifyMatch(key: track.matchKey)
        }
    }

    private func unmatchedRow(
        for track: SpotifyImportedTrack,
        position: Int,
        localFileMissing: Bool
    ) -> some View {
        HStack(spacing: 12) {
            Text("\(position)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(minWidth: 22, alignment: .center)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.body)
                    .lineLimit(2)
                Text(subtitle(artist: track.displayArtist, album: track.albumName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(localFileMissing ? "本机文件已不存在 · 需要重新匹配" : "未匹配 · Spotify")
                    .font(.caption2)
                    .foregroundStyle(localFileMissing ? .red : .orange)
            }
            Spacer(minLength: 8)
            Button("找匹配") {
                matchingTrack = track
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 3)
    }

    // MARK: - 数据

    /// 本机匹配解析成可用的曲目（**文件不在了 → nil**，界面提示重新匹配）。
    private func resolvedLocalTrack(_ match: SpotifyConfirmedMatch) -> TrackRecord? {
        guard let path = match.localPath else { return nil }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return model.environment.index.track(path: path)
            ?? TrackRecord(
                path: path,
                neteaseId: match.song.id,
                title: match.song.name,
                artist: match.song.artistText,
                album: match.song.albumName
            )
    }

    private func subtitle(artist: String, album: String) -> String {
        [artist, album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    // MARK: - 播放

    /// 已匹配队列（原曲序；只含能真正播放的条目）。
    private func matchedQueue() -> SpotifyMatchedQueue.Result {
        guard let playlist else { return SpotifyMatchedQueue.Result() }
        return model.spotifyMatchedQueue(playlist)
    }

    /// 点一首已匹配曲目：从它在 **匹配队列**（原曲序）里的位置开始播。
    ///
    /// - Parameter trackIndex: 该曲目在歌单里的 **原始行号**（0 基）。
    ///   重复曲目各自占一个位置 → 点第二条就从队列里第二个位置开始，
    ///   **不会跳回第一条**。
    private func play(trackIndex: Int) {
        let queue = matchedQueue()
        guard let queueIndex = queue.queueIndex(forTrackIndex: trackIndex) else { return }
        model.playSpotifyMatched(queue.items, startAt: queueIndex)
    }

    /// 「播放已匹配」：已确认匹配条目按原曲序整列播放。
    private func playMatched() {
        let queue = matchedQueue()
        guard !queue.items.isEmpty else { return }
        model.playSpotifyMatched(queue.items, startAt: 0)
    }
}
