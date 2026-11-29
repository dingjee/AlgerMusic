import AlgerKit
import SwiftUI

/// 在线曲目的 **统一操作行**：歌名 + 艺人 · 专辑 + 时长 +
/// **可点击的下载箭头** + **「加入本地歌单」菜单**。
///
/// - **给 A 的稳定接口**：`RemoteSongActionRow(song:onPlay:)` ——
///   A 直接在 SearchView 里用它替换旧行（搜索结果也获得逐首操作）；
/// - **下载箭头**：直接可点（44pt 触控区），走真实下载队列；
/// - **加入本地歌单**：菜单选单（或新建歌单）；文件已就位 → 直接入单，
///   否则下载完成后自动入单（见 `PlaylistAddCoordinator`）；
/// - **列表点歌**：点歌名 / 艺人仍按原队列索引播放（`onPlay` 由调用方
///   传 `model.player.play(items:startAt:)`）。
///
/// 所有行为都取自 `AppModel`（EnvironmentObject）：本行自带上下文，
/// 调用方只需要给 `song` 与 `onPlay`。
struct RemoteSongActionRow: View {
    @EnvironmentObject private var model: AppModel
    /// 远端曲目。
    let song: RemoteSong
    /// 点按歌名 / 艺人 → 播放（调用方保持原队列索引语义）。
    let onPlay: () -> Void
    /// 是否展示时长（窄列表可关）。
    var showsDuration: Bool = true

    var body: some View {
        HStack(spacing: 12) {
            // 专辑封面（渐进加载；没有图就是占位符号，不加文案）。
            ArtworkThumbnail(remoteURL: song.artworkURL, size: 40)
                .accessibilityHidden(true)
            Button(action: onPlay) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(song.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppStrings.playLabel(song.name))
            .accessibilityHint("Plays this track")

            if showsDuration, song.durationMs > 0 {
                Text(Self.durationText(song.durationMs))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            RemoteSongActionButtons(song: song)
        }
        .padding(.vertical, 2)
    }

    /// 副标题：艺人 · 专辑。
    private var caption: String {
        [song.artistText, song.album.name]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    static func durationText(_ ms: Int64) -> String {
        let seconds = ms / 1000
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// 曲目尾部的两个动作：**下载箭头** + **加入本地歌单**。
///
/// 单独成组件，便于在窄栏（正在播放的队列页）里复用。
struct RemoteSongActionButtons: View {
    @EnvironmentObject private var model: AppModel
    /// 远端曲目。
    let song: RemoteSong
    /// 是否展示「正在下载」的真实忙碌态（读下载队列，不用假计时）。
    var showsBusyState: Bool = true

    var body: some View {
        HStack(spacing: 2) {
            if showsBusyState, isDownloading {
                ProgressView()
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Downloading \(song.name)")
            } else {
                Button {
                    Task { await model.download(song: song) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppStrings.downloadLabel(song.name))
                .accessibilityHint("Saves this track on this device")
            }

            AddToLocalPlaylistMenu(song: song)
        }
    }

    /// 是否真的在下载（读统一下载状态的对外投影；**真实队列状态**）。
    private var isDownloading: Bool {
        model.activeDownloadSongIDs.contains(song.id)
    }
}

/// 「加入本地歌单」菜单：选已有歌单，或直接新建一个。
///
/// - 歌单是 **本地歌单**（`Documents/Downloads` 旁边的 `playlists.json`）；
/// - 已删除的歌单不会在这里出现（列表来自真实存储）；
/// - 选单后：文件已就位 → 立即入单；否则下载完成后自动入单。
struct AddToLocalPlaylistMenu: View {
    @EnvironmentObject private var model: AppModel
    /// 远端曲目。
    let song: RemoteSong
    /// 新建歌单的输入框。
    @State private var isCreatingPlaylist = false
    @State private var newPlaylistName = ""

    var body: some View {
        Menu {
            if playlists.isEmpty {
                Text("No local playlists yet")
            } else {
                ForEach(playlists) { playlist in
                    Button(playlist.name) {
                        Task { await model.addRemoteSongToPlaylist(song, playlistID: playlist.id) }
                    }
                }
            }
            Divider()
            Button("New Playlist…", systemImage: "plus") {
                newPlaylistName = ""
                isCreatingPlaylist = true
            }
        } label: {
            Image(systemName: "text.badge.plus")
                .font(.system(size: 21))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Add \(song.name) to a local playlist")
        .accessibilityHint("Choose a playlist on this device")
        .alert("New Playlist", isPresented: $isCreatingPlaylist) {
            TextField("Playlist name", text: $newPlaylistName)
            Button("Create and Add") { createAndAdd() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The playlist is created on this device. The track is added as soon as its file is available.")
        }
    }

    /// 本机歌单（真实存储；已删除的不会出现在这里）。
    private var playlists: [LocalPlaylist] {
        model.localPlaylists
    }

    /// 新建歌单并把这首歌加进去（新建后歌单真实存在，不会「凭空重建」）。
    private func createAndAdd() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard let playlist = model.localLibrary.playlists.create(name: name) else { return }
        Task { await model.addRemoteSongToPlaylist(song, playlistID: playlist.id) }
    }
}
