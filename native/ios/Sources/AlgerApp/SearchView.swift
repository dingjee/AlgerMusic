import AlgerKit
import SwiftUI

/// 搜索页：**一个**系统 `searchable` 输入框，结果逻辑上只有两组 ——
/// **本机在上 / 在线在下**，每组按歌曲 / 歌单 / 艺人 / 专辑呈现。
///
/// - **本机区**：`LocalLibraryStore.searchLocal` 同步过滤本机曲库与本地
///   歌单，**完全离线可用、不依赖桥**，也不会被网络失败阻塞；
/// - **在线区**：`OnlineSearchModel` 四路并行（歌曲 `net.search` +
///   歌单/艺人/专辑 `net.searchCatalog`），各区独立加载 / 失败 / 重试 /
///   「查看全部」，过期响应按代数丢弃；
/// - 在线歌曲行用 B 会话导出的 `RemoteSongActionRow(song:onPlay:)`
///   （直接下载 + 菜单加入本地歌单；点行播放走既有队列语义）；
/// - 历史说明勘误：网络非歌曲类目的桥接接口 **已接入**
///   （`net.searchCatalog`，见 native/ios/AGENTS.md 阶段 3）——只有
///   运行中的 `AlgerFFI.xcframework` 为旧构建（未注册该方法）时才按
///   「未接入」如实呈现，并不是「上游接口尚未接入」。
struct SearchView: View {
    @EnvironmentObject private var model: AppModel

    /// iOS 26 壳注入的 **全局搜索** 关键词绑定（WWDC25 #323：`searchable`
    /// 挂在 TabView 上、搜索框由系统接管）。`nil` = legacy 手机壳 / iPad 壳：
    /// 页内自带那个 searchable（历史行为不变）。
    private let externalKeyword: Binding<String>?
    /// 页内关键词（仅 legacy / iPad 路径使用）。
    @State private var internalKeyword = ""

    init(keyword: Binding<String>? = nil) {
        self.externalKeyword = keyword
    }

    /// 当前生效的关键词绑定（外部注入优先；值与写回同源）。
    private var keyword: Binding<String> {
        externalKeyword ?? $internalKeyword
    }

    @StateObject private var online = OnlineSearchModel()

    var body: some View {
        NavigationStack {
            if externalKeyword != nil {
                // 现代壳：唯一搜索框在 TabView 上（壳负责），页内不再挂
                // 第二个 searchable。
                searchList
            } else {
                searchList
                    .searchable(text: keyword, prompt: "Song or artist")
            }
        }
        // 搜索触发：关键词变化 → 本地区即时过滤（纯计算），在线区去抖
        // 自动搜索（系统搜索逐字更新；代数去重使连打只采纳最后一次）。
        .task(id: keyword.wrappedValue) {
            let text = keyword.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                online.reset()
                return
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled,
                  text == keyword.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return }
            runSearch()
        }
        .task(id: model.isOnline) {
            // 恢复联网后自动重跑上次失败 / 离线的在线搜索；本机区不受影响。
            guard model.isOnline else { return }
            if online.needsOnlineRetry {
                runSearch()
            }
        }
        .task {
            // 本机歌单（本地持久化；搜索页也要能看到）。
            model.localLibrary.loadPlaylists()
        }
    }

    private var searchList: some View {
        SearchContent(
            store: model.localLibrary,
            playlists: model.localLibrary.playlists,
            keyword: keyword,
            online: online,
            onPlayLocal: { model.play(local: $0) },
            onPlayRemote: { model.play(song: $0) },
            onRetry: { online.retry($0, keyword: keyword.wrappedValue, service: model.service, isOnline: model.isOnline) },
            onLoadAll: { online.loadAll($0, keyword: keyword.wrappedValue, service: model.service, isOnline: model.isOnline) }
        )
    }

    private func runSearch() {
        online.search(keyword: keyword.wrappedValue, service: model.service, isOnline: model.isOnline)
    }
}

/// 搜索内容（独立子视图以观察本机曲库与在线搜索状态变化）。
private struct SearchContent: View {
    @ObservedObject var store: LocalLibraryStore
    @ObservedObject var playlists: LocalPlaylistStore
    @Binding var keyword: String
    @ObservedObject var online: OnlineSearchModel
    let onPlayLocal: (LocalTrack) -> Void
    let onPlayRemote: (RemoteSong) -> Void
    let onRetry: (OnlineSearchModel.Section) -> Void
    let onLoadAll: (OnlineSearchModel.Section) -> Void

    private var trimmedKeyword: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            localSections
            onlineSections
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Search")
        // 搜索框不在本列表上：现代壳挂在 TabView（系统接管搜索态），
        // legacy / iPad 壳挂在 SearchView 的 NavigationStack。这里只有结果。
    }

    // MARK: 本机组（上）：歌曲 / 专辑 / 艺人 / 歌单

    @ViewBuilder
    private var localSections: some View {
        if trimmedKeyword.isEmpty {
            Section("On This Device") {
                Text("On-device matches are shown first")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else {
            let results = store.searchLocal(trimmedKeyword)
            if results.isEmpty {
                Section("On This Device") {
                    Text("No on-device matches")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                if !results.songs.isEmpty {
                    Section("On This Device · Songs · \(results.songs.count)") {
                        ForEach(results.songs) { track in
                            LocalTrackRow(track: track) {
                                onPlayLocal(track)
                            }
                        }
                    }
                }
                if !results.albums.isEmpty {
                    Section("On This Device · Albums · \(results.albums.count)") {
                        ForEach(results.albums) { album in
                            NavigationLink {
                                LocalAlbumDetailView(store: store, albumName: album.name)
                            } label: {
                                LocalAlbumRow(album: album)
                            }
                        }
                    }
                }
                if !results.artists.isEmpty {
                    Section("On This Device · Artists · \(results.artists.count)") {
                        ForEach(results.artists) { artist in
                            NavigationLink {
                                LocalArtistDetailView(store: store, artistName: artist.name)
                            } label: {
                                LocalArtistRow(artist: artist)
                            }
                        }
                    }
                }
                if !results.playlists.isEmpty {
                    Section("On This Device · Playlists · \(results.playlists.count)") {
                        ForEach(results.playlists) { playlist in
                            NavigationLink {
                                LocalPlaylistDetailView(
                                    playlists: playlists,
                                    library: store,
                                    playlistID: playlist.id
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name)
                                        .font(.body)
                                    Text(AppStrings.songCount(playlist.trackCount))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: 在线组（下）：歌曲 / 歌单 / 艺人 / 专辑（四路并行、各自状态）

    @ViewBuilder
    private var onlineSections: some View {
        if trimmedKeyword.isEmpty {
            Section("Online") {
                Text("Go online to search NetEase Cloud Music")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else {
            onlineSection(.songs, header: "Online · Songs")
            ForEach(CatalogKind.allCases) { kind in
                onlineSection(section(for: kind), header: "Online · \(kind.displayName)s")
            }
        }
    }

    private func section(for kind: CatalogKind) -> OnlineSearchModel.Section {
        switch kind {
        case .playlist: return .playlist
        case .artist: return .artist
        case .album: return .album
        }
    }

    @ViewBuilder
    private func onlineSection(
        _ section: OnlineSearchModel.Section,
        header: String
    ) -> some View {
        let state = online.state(section)
        Section(header) {
            switch state.phase {
            case .idle:
                Text("Go online to search NetEase Cloud Music")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .loading:
                HStack {
                    ProgressView()
                    Text("Searching…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            case .offline:
                Label("Network unavailable: showing on-device results only", systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .unavailable:
                Text("Online search is not available with the current music service. On-device results above still work.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .failed(let message):
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Button("Retry") { onRetry(section) }
                        .font(.footnote)
                }
            case .done:
                sectionResults(section, state: state)
            }
        }
    }

    /// 一区的结果行 + 汇总 / 「查看全部」。
    @ViewBuilder
    private func sectionResults(
        _ section: OnlineSearchModel.Section,
        state: OnlineSearchModel.KindState
    ) -> some View {
        if section == .songs {
            if online.songs.isEmpty {
                Text("No matching songs")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                summaryLine(total: state.total, loaded: online.songs.count)
                // 在线歌曲行：B 会话的公用 View（直接下载 + 加入本地歌单菜单）。
                ForEach(online.songs) { song in
                    RemoteSongActionRow(song: song, onPlay: { onPlayRemote(song) })
                }
                viewAllRow(section, total: state.total, loaded: online.songs.count, complete: state.isComplete)
            }
        } else {
            let rows = online.hits[section.catalogKind!] ?? []
            if rows.isEmpty {
                Text("No matching \(section.catalogKind!.displayNameLowercased)s")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                summaryLine(total: state.total, loaded: rows.count)
                ForEach(rows) { hit in
                    // 详情 **复用 Catalog 入口**（歌单详情 / 专辑曲目 / 艺人热门）。
                    NavigationLink {
                        catalogDestination(hit: hit, kind: section.catalogKind!)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(hit.name)
                                .font(.body.weight(.medium))
                                .lineLimit(2)
                            if !hit.detail.isEmpty {
                                Text(hit.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                viewAllRow(section, total: state.total, loaded: rows.count, complete: state.isComplete)
            }
        }
    }

    private func summaryLine(total: Int, loaded: Int) -> some View {
        Group {
            if total > loaded {
                Text("\(AppStrings.resultCount(total)) found, showing the first \(loaded)")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func viewAllRow(
        _ section: OnlineSearchModel.Section,
        total: Int,
        loaded: Int,
        complete: Bool
    ) -> some View {
        if !complete, total > loaded {
            Button {
                onLoadAll(section)
            } label: {
                Label {
                    Text("Show all \(AppStrings.resultCount(total))")
                } icon: {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .font(.footnote)
            }
        }
    }

    /// 网络类目的详情页（复用 Catalog 的入口，不另造一套）。
    @ViewBuilder
    private func catalogDestination(hit: CatalogHit, kind: CatalogKind) -> some View {
        switch kind {
        case .playlist:
            CatalogPlaylistDetailView(
                playlist: RemotePlaylist(
                    id: hit.id,
                    name: hit.name,
                    description: hit.detail.isEmpty ? nil : hit.detail,
                    coverImgUrl: hit.picUrl
                )
            )
        case .album:
            CatalogSongListView(title: hit.name) { service in
                try await service.albumCatalogSongs(id: hit.id)
            }
        case .artist:
            CatalogSongListView(title: hit.name) { service in
                try await service.artistTopSongs(id: hit.id)
            }
        }
    }
}
