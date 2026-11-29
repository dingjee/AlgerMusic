import AlgerKit
import Combine
import Foundation

/// 收藏页目录状态（阶段 3）：账号下的网络歌单 / 关注艺人 / 收藏专辑。
///
/// - 三个分区 **独立加载、独立报错、各自重试**；
/// - 收藏专辑走 OC 并行的 `subscribedAlbums()` 接缝
///   （`net.albumSublist`，Rust 侧就绪前如实报错，可重试，不造假数据）；
/// - 换账号时先清旧数据，且过期响应经 `CatalogRequestTracker` 裁决
///   **绝不落地** —— 旧账号的歌单/艺人不会出现在新账号界面上。
@MainActor
final class CatalogFavoritesStore: ObservableObject {
    /// 网易云歌单（只读）。
    @Published private(set) var playlistsState: CatalogLoadState = .idle
    @Published private(set) var playlists: [RemotePlaylist] = []
    /// 关注的艺人。
    @Published private(set) var artistsState: CatalogLoadState = .idle
    @Published private(set) var artists: [RemoteFollowedArtist] = []
    /// 收藏的专辑。
    @Published private(set) var albumsState: CatalogLoadState = .idle
    @Published private(set) var albums: [RemoteAlbum] = []

    /// 当前展示数据归属的账号（换账号先清空，防旧数据闪现）。
    private var dataOwner: Int64?
    private var playlistsTracker = CatalogRequestTracker()
    private var artistsTracker = CatalogRequestTracker()
    private var albumsTracker = CatalogRequestTracker()

    /// 整体刷新（进页 / 下拉 / 联网恢复 / 登录态变化）。
    func refresh(service: BridgeService?, accountUserId: Int64?, online: Bool) async {
        guard let service else {
            playlistsState = .unavailable
            artistsState = .unavailable
            albumsState = .unavailable
            return
        }
        guard online else {
            playlistsState = .offline
            artistsState = .offline
            albumsState = .offline
            return
        }
        guard let accountUserId else {
            playlists = []
            artists = []
            albums = []
            dataOwner = nil
            playlistsState = .needLogin
            artistsState = .needLogin
            albumsState = .needLogin
            return
        }
        if dataOwner != accountUserId {
            playlists = []
            artists = []
            albums = []
            dataOwner = accountUserId
        }
        async let loadedPlaylists = loadPlaylists(service: service, accountUserId: accountUserId)
        async let loadedArtists = loadArtists(service: service, accountUserId: accountUserId)
        async let loadedAlbums = loadAlbums(service: service, accountUserId: accountUserId)
        _ = await (loadedPlaylists, loadedArtists, loadedAlbums)
    }

    /// 单分区重试（分区内的「重试」按钮）。
    func reloadPlaylists(service: BridgeService?, accountUserId: Int64?, online: Bool) async {
        guard let service else { playlistsState = .unavailable; return }
        guard online else { playlistsState = .offline; return }
        guard let accountUserId else { playlistsState = .needLogin; return }
        await loadPlaylists(service: service, accountUserId: accountUserId)
    }

    func reloadArtists(service: BridgeService?, accountUserId: Int64?, online: Bool) async {
        guard let service else { artistsState = .unavailable; return }
        guard online else { artistsState = .offline; return }
        guard let accountUserId else { artistsState = .needLogin; return }
        await loadArtists(service: service, accountUserId: accountUserId)
    }

    func reloadAlbums(service: BridgeService?, accountUserId: Int64?, online: Bool) async {
        guard let service else { albumsState = .unavailable; return }
        guard online else { albumsState = .offline; return }
        guard let accountUserId else { albumsState = .needLogin; return }
        await loadAlbums(service: service, accountUserId: accountUserId)
    }

    // MARK: - 分区加载（过期响应不落地）

    private func loadPlaylists(service: BridgeService, accountUserId: Int64) async {
        let ticket = playlistsTracker.begin(accountUserId: accountUserId)
        if playlists.isEmpty { playlistsState = .loading }
        do {
            let list = try await service.userPlaylists(uid: accountUserId)
            guard playlistsTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            playlists = list
            playlistsState = list.isEmpty ? .empty : .loaded
        } catch {
            guard playlistsTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            playlistsState = .failed(DownloadStore.describe(error))
        }
    }

    private func loadArtists(service: BridgeService, accountUserId: Int64) async {
        let ticket = artistsTracker.begin(accountUserId: accountUserId)
        if artists.isEmpty { artistsState = .loading }
        do {
            let list = try await service.followedArtists()
            guard artistsTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            artists = list
            artistsState = list.isEmpty ? .empty : .loaded
        } catch {
            guard artistsTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            artistsState = .failed(DownloadStore.describe(error))
        }
    }

    private func loadAlbums(service: BridgeService, accountUserId: Int64) async {
        let ticket = albumsTracker.begin(accountUserId: accountUserId)
        if albums.isEmpty { albumsState = .loading }
        do {
            let list = try await service.subscribedAlbums()
            guard albumsTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            albums = list
            albumsState = list.isEmpty ? .empty : .loaded
        } catch {
            guard albumsTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            albumsState = .failed(DownloadStore.describe(error))
        }
    }
}
