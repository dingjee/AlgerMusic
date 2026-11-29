import AlgerKit
import SwiftUI

// MARK: - 阶段 3 目录共享组件（发现 / 收藏竖切）
//
// 行组件、分区状态行与两个通用二级页（曲目列表 / 歌单详情）。
// 网络歌单 / 专辑一律 **只读**：只有浏览与播放，没有任何写入口。

/// 分区状态行：空 / 离线 / 需登录 / 服务未连接 / 失败可重试。
/// `.loaded` / `.idle` 由调用方渲染真实内容，不经这里。
struct CatalogStatusRow: View {
    let state: CatalogLoadState
    /// `.empty` 时的说明文案（如「这个账号还没有网易云歌单」→ 英文）。
    var emptyText: String = "Nothing here yet"
    var onRetry: (() -> Void)?
    var onLogin: (() -> Void)?

    var body: some View {
        switch state {
        case .idle, .loaded:
            EmptyView()
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        case .empty:
            Text(emptyText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        case .offline:
            Label {
                Text("Network unavailable: this loads automatically once you are back online. Local music is unaffected.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "wifi.slash")
            }
            .padding(.vertical, 4)
        case .needLogin:
            Button {
                onLogin?()
            } label: {
                Label("Sign in to NetEase Cloud Music to continue", systemImage: "person.circle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
        case .unavailable:
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text("The music service is not connected. Local playback is unaffected.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                Button("Reconnect") { onRetry?() }
                    .buttonStyle(.bordered)
            }
            .padding(.vertical, 4)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Retry") { onRetry?() }
                    .buttonStyle(.bordered)
            }
            .padding(.vertical, 4)
        }
    }
}

/// 网络曲目行：歌名 + 艺人 · 专辑 + 时长。
///
/// **统一操作行**（`RemoteSongActionRow`）：点歌名播放（从该位置起播），
/// 右侧是可点击的下载箭头与「加入本地歌单」菜单。
///
/// - 用法：`RemoteSongActionRow(song: song) { play(from: index) }`
/// - 队列语义不变：点歌从 **原有队列索引** 开始播放。

/// 歌单行：封面 + 名称 + 创建者 · 曲目数。
struct CatalogPlaylistRow: View {
    let playlist: RemotePlaylist

    var body: some View {
        HStack(spacing: 12) {
            // 歌单封面（渐进加载；没有图就是占位符号，不加文案）。
            ArtworkThumbnail(remoteURL: playlist.artworkURL, size: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.body)
                    .lineLimit(1)
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var caption: String {
        var parts: [String] = []
        if !playlist.creatorNickname.isEmpty { parts.append("by \(playlist.creatorNickname)") }
        if playlist.trackCount > 0 { parts.append(AppStrings.songCount(playlist.trackCount)) }
        return parts.joined(separator: " · ")
    }
}

/// 关注艺人行：名称 + 专辑 / 歌曲数量。
struct CatalogArtistRow: View {
    let artist: RemoteFollowedArtist

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .font(.body)
                    .lineLimit(1)
                Text("Albums \(artist.albumCount) · Songs \(artist.musicCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 收藏专辑行。
struct CatalogAlbumRow: View {
    let album: RemoteAlbum

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name)
                    .font(.body)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 通用曲目列表页

/// 通用「曲目列表」二级页：每日推荐 / 艺人热门歌曲 / 专辑曲目 / 歌单歌曲共用。
///
/// - 一次性加载 + 失败重试 + 下拉刷新；
/// - 点任意曲目从其位置开始整列播放（`PlayerController.play(items:startAt:)`）；
/// - **逐首操作**：每行右侧有可点击的下载箭头与「加入本地歌单」菜单；
/// - 换账号 / 断网恢复 / 服务重连自动重载，过期响应不落地。
struct CatalogSongListView: View {
    @EnvironmentObject private var model: AppModel
    let title: String
    /// 曲目加载器（桥接调用；抛错即失败态，可重试）。
    let load: (BridgeService) async throws -> [RemoteSong]

    @StateObject private var store = CatalogSongListStore()

    var body: some View {
        List {
            if store.state == .loaded || (store.state == .loading && !store.songs.isEmpty) {
                ForEach(Array(store.songs.enumerated()), id: \.element.id) { index, song in
                    RemoteSongActionRow(song: song) {
                        play(from: index)
                    }
                }
                if store.state == .loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Refreshing…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                CatalogStatusRow(
                    state: store.state,
                    emptyText: "No tracks this time",
                    onRetry: {
                        Task {
                            await model.connectBridge()
                            await reload()
                        }
                    }
                )
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        // 出现 / 断网恢复 / 服务重连 / 换账号：任一变就重载（离线时只置状态，不请求）。
        .task(id: loadKey) { await reload() }
        .refreshable { await reload() }
    }

    /// 重载触发键：联网 / 服务 / 账号任一变化即重载。
    private struct LoadKey: Hashable {
        var online: Bool
        var hasService: Bool
        var accountUserId: Int64?
    }

    private var loadKey: LoadKey {
        LoadKey(
            online: model.isOnline,
            hasService: model.service != nil,
            accountUserId: model.account?.userId
        )
    }

    private func reload() async {
        await store.load(service: model.service, accountUserId: model.account?.userId, online: model.isOnline) { service in
            try await load(service)
        }
    }

    private func play(from index: Int) {
        let items = store.songs.map { PlayerController.QueueItem.remote($0) }
        guard items.indices.contains(index) else { return }
        model.player.play(items: items, startAt: index)
    }
}

@MainActor
final class CatalogSongListStore: ObservableObject {
    @Published private(set) var state: CatalogLoadState = .idle
    @Published private(set) var songs: [RemoteSong] = []
    private var tracker = CatalogRequestTracker()

    func load(
        service: BridgeService?,
        accountUserId: Int64?,
        online: Bool,
        loader: (BridgeService) async throws -> [RemoteSong]
    ) async {
        guard let service else {
            state = .unavailable
            return
        }
        guard online else {
            state = .offline
            return
        }
        let ticket = tracker.begin(accountUserId: accountUserId)
        if songs.isEmpty { state = .loading }
        do {
            let loaded = try await loader(service)
            guard tracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            songs = loaded
            state = loaded.isEmpty ? .empty : .loaded
        } catch {
            guard tracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            state = .failed(DownloadStore.describe(error))
        }
    }
}

// MARK: - 歌单详情页（只读）

/// 歌单详情：概要 + 可播曲目列表（`net.playlistDetail`）。
struct CatalogPlaylistDetailView: View {
    let playlist: RemotePlaylist

    var body: some View {
        CatalogSongListView(title: playlist.name) { service in
            try await service.playlistDetail(id: playlist.id).songs
        }
    }
}

// MARK: - 发现页二级页（首屏收敛：长列表不进主页）

/// 歌单雷达完整列表（主页只放约 2 条预览）。
struct CatalogRadarListView: View {
    @ObservedObject var store: CatalogDiscoverStore

    var body: some View {
        List(store.radarPlaylists) { playlist in
            NavigationLink {
                CatalogPlaylistDetailView(playlist: playlist)
            } label: {
                CatalogPlaylistRow(playlist: playlist)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Playlist Radar")
    }
}

/// 已加载好的一批曲目（如私人 FM 当前批次）：不重新请求，点按从该位置播放。
///
/// 每行同样有 **下载箭头** 与 **加入本地歌单** 菜单（逐首操作统一口径）。
struct CatalogLoadedSongsView: View {
    @EnvironmentObject private var model: AppModel
    let title: String
    let songs: [RemoteSong]

    var body: some View {
        List(Array(songs.enumerated()), id: \.element.id) { index, song in
            RemoteSongActionRow(song: song) {
                play(from: index)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
    }

    private func play(from index: Int) {
        let items = songs.map { PlayerController.QueueItem.remote($0) }
        guard items.indices.contains(index) else { return }
        model.player.play(items: items, startAt: index)
    }
}
