import AlgerKit
import SwiftUI

/// 收藏页（阶段 3 竖切）：账号下的 **网易云歌单 / 关注艺人 / 收藏专辑**。
///
/// - 全部需登录：未登录 / 断网 / 服务未连接给可行动提示；
/// - 三个分区独立加载、独立报错、各自重试；
/// - 收藏专辑走 OC 并行的 `subscribedAlbums()` 接缝（桥接未就绪时如实报错）；
/// - 换账号先清旧数据 + 请求票根裁决 —— 旧账号结果绝不显示给新账号；
/// - 歌单 / 专辑只读；点歌曲从其位置开始播放。
struct FavoritesView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var store = CatalogFavoritesStore()
    @State private var showingLogin = false

    var body: some View {
        NavigationStack {
            List {
                if !model.isOnline {
                    CatalogStatusRow(state: .offline)
                } else if !model.isLoggedIn {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Sign in to NetEase Cloud Music to see your online playlists, followed artists and saved albums.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button {
                            showingLogin = true
                        } label: {
                            Label("Sign in to NetEase Cloud Music", systemImage: "person.circle")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                } else if model.service == nil {
                    CatalogStatusRow(state: .unavailable, onRetry: connectBridge)
                } else {
                    playlistsSection
                    artistsSection
                    albumsSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Favorites")
            // 出现 / 断网恢复 / 服务重连 / 登录态变化：任一变就整体刷新。
            .task(id: refreshKey) { await refresh() }
            .refreshable { await refresh() }
            .sheet(isPresented: $showingLogin) {
                LoginView().environmentObject(model)
            }
        }
    }

    private struct RefreshKey: Hashable {
        var online: Bool
        var loggedIn: Bool
        var hasService: Bool
    }

    private var refreshKey: RefreshKey {
        RefreshKey(
            online: model.isOnline,
            loggedIn: model.isLoggedIn,
            hasService: model.service != nil
        )
    }

    private func refresh() async {
        await store.refresh(
            service: model.service,
            accountUserId: model.account?.userId,
            online: model.isOnline
        )
    }

    private func connectBridge() {
        Task { await model.connectBridge() }
    }

    // MARK: - 网易云歌单（只读）

    private var playlistsSection: some View {
        Section {
            switch store.playlistsState {
            case .loaded:
                ForEach(store.playlists) { playlist in
                    NavigationLink {
                        CatalogPlaylistDetailView(playlist: playlist)
                    } label: {
                        CatalogPlaylistRow(playlist: playlist)
                    }
                }
            case .loading where !store.playlists.isEmpty:
                ForEach(store.playlists) { playlist in
                    NavigationLink {
                        CatalogPlaylistDetailView(playlist: playlist)
                    } label: {
                        CatalogPlaylistRow(playlist: playlist)
                    }
                }
                CatalogStatusRow(state: .loading)
            case .loading, .idle:
                CatalogStatusRow(state: .loading)
            case .empty:
                CatalogStatusRow(state: .empty, emptyText: "This account has no NetEase Cloud Music playlists yet")
            case .offline, .needLogin:
                CatalogStatusRow(
                    state: store.playlistsState,
                    onLogin: { showingLogin = true }
                )
            case .unavailable:
                CatalogStatusRow(state: .unavailable, onRetry: connectBridge)
            case .failed:
                CatalogStatusRow(state: store.playlistsState, onRetry: { Task { await reloadPlaylists() } })
            }
        } header: {
            Text("NetEase Cloud Music Playlists")
        } footer: {
            Text("Online playlists are read-only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 关注的艺人

    private var artistsSection: some View {
        Section {
            switch store.artistsState {
            case .loaded:
                ForEach(store.artists) { artist in
                    NavigationLink {
                        CatalogSongListView(title: artist.name) { service in
                            try await service.artistTopSongs(id: artist.id)
                        }
                    } label: {
                        CatalogArtistRow(artist: artist)
                    }
                }
            case .loading where !store.artists.isEmpty:
                ForEach(store.artists) { artist in
                    NavigationLink {
                        CatalogSongListView(title: artist.name) { service in
                            try await service.artistTopSongs(id: artist.id)
                        }
                    } label: {
                        CatalogArtistRow(artist: artist)
                    }
                }
                CatalogStatusRow(state: .loading)
            case .loading, .idle:
                CatalogStatusRow(state: .loading)
            case .empty:
                CatalogStatusRow(state: .empty, emptyText: "This account has no followed artists yet")
            case .offline, .needLogin:
                CatalogStatusRow(
                    state: store.artistsState,
                    onLogin: { showingLogin = true }
                )
            case .unavailable:
                CatalogStatusRow(state: .unavailable, onRetry: connectBridge)
            case .failed:
                CatalogStatusRow(state: store.artistsState, onRetry: { Task { await reloadArtists() } })
            }
        } header: {
            Text("Followed Artists")
        }
    }

    // MARK: - 收藏的专辑

    private var albumsSection: some View {
        Section {
            switch store.albumsState {
            case .loaded:
                ForEach(store.albums, id: \.id) { album in
                    NavigationLink {
                        CatalogSongListView(title: album.name) { service in
                            try await service.albumCatalogSongs(id: album.id)
                        }
                    } label: {
                        CatalogAlbumRow(album: album)
                    }
                }
            case .loading where !store.albums.isEmpty:
                ForEach(store.albums, id: \.id) { album in
                    NavigationLink {
                        CatalogSongListView(title: album.name) { service in
                            try await service.albumCatalogSongs(id: album.id)
                        }
                    } label: {
                        CatalogAlbumRow(album: album)
                    }
                }
                CatalogStatusRow(state: .loading)
            case .loading, .idle:
                CatalogStatusRow(state: .loading)
            case .empty:
                CatalogStatusRow(state: .empty, emptyText: "This account has no saved albums yet")
            case .offline, .needLogin:
                CatalogStatusRow(
                    state: store.albumsState,
                    onLogin: { showingLogin = true }
                )
            case .unavailable:
                CatalogStatusRow(state: .unavailable, onRetry: connectBridge)
            case .failed:
                CatalogStatusRow(state: store.albumsState, onRetry: { Task { await reloadAlbums() } })
            }
        } header: {
            Text("Saved Albums")
        } footer: {
            Text("The saved-albums list depends on a newer service interface. Until it is available the error is shown as-is, and you can retry.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 分区重试

    private func reloadPlaylists() async {
        await store.reloadPlaylists(service: model.service, accountUserId: model.account?.userId, online: model.isOnline)
    }

    private func reloadArtists() async {
        await store.reloadArtists(service: model.service, accountUserId: model.account?.userId, online: model.isOnline)
    }

    private func reloadAlbums() async {
        await store.reloadAlbums(service: model.service, accountUserId: model.account?.userId, online: model.isOnline)
    }
}
