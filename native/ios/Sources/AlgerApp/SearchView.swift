import AlgerKit
import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.miniLayout) private var layout
    @State private var keyword = ""
    @FocusState private var isSearchFocused: Bool
    @State private var results: [RemoteSong] = []
    @State private var isSearching = false
    @State private var recommendationScroll = 0
    @State private var showingLogin = false
    @State private var loadingFM = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                List {
                    if model.showsWiFiExplore {
                        wifiRows
                        FollowedArtistsSection()
                        FollowedArtistNewSongsSection()
                    } else if model.hasCellular {
                        cellularRows
                    } else {
                        Label("请连接 Wi-Fi", systemImage: "wifi.slash")
                            .foregroundStyle(.secondary)
                    }
                    if model.isStartingBridge {
                        ProgressView("正在连接…")
                    } else if model.canUseNetwork && (isSearching || !results.isEmpty) {
                        searchRows
                    }
                    if model.showsWiFiExplore {
                        PublicPlaylistsSection(scroll: recommendationScroll)
                    }
                }
                .listStyle(.plain)
                .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { gesture in
                    if gesture.translation.height < -12 { recommendationScroll += 1 }
                })
                .onChange(of: isSearching) { searching in
                    if searching { reader.scrollTo("searchResults", anchor: .top) }
                }
            }
            .modifier(MiniReadingColumn())
            .navigationTitle("探索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if model.showsWiFiExplore {
                        NavigationLink { MiniSourceSettings() } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "slider.horizontal.3")
                                Text("音源")
                            }
                        }
                        .disabled(!model.canDownload)
                    }
                    accountButton
                }
            }
            .safeAreaInset(edge: layout == .phone ? .bottom : .top, spacing: 0) {
                if model.canUseNetwork { searchBar }
            }
            .task(id: model.artistAccount) { await model.refreshFollowedArtists() }
            .onChange(of: model.selectedTab) { tab in
                if tab != .explore { isSearchFocused = false }
            }
            .refreshable { await model.refreshArtistExplore() }
            .sheet(isPresented: $showingLogin) { LoginView() }
        }
    }

    @ViewBuilder
    private var accountButton: some View {
        if model.session?.loggedIn == true {
            Menu {
                Text(model.session?.account?.nickname ?? "网易云账号")
                Button("退出登录", role: .destructive) {
                    Task {
                        do { try await model.signOut() }
                        catch { model.toasts.show(error) }
                    }
                }
            } label: {
                ElderUI.roundIcon("person.fill", isSelected: true)
            }
            .accessibilityLabel("网易云账号")
            .accessibilityValue(model.session?.account?.nickname ?? "已登录")
            .disabled(!model.canDownload)
        } else {
            Button { showingLogin = true } label: {
                ElderUI.roundIcon("person")
            }
            .accessibilityLabel("登录网易云音乐")
            .disabled(!model.canDownload)
        }
    }

    private var wifiRows: some View {
        Section {
            if model.session?.loggedIn == true {
                Button { Task { await personalFM() } } label: {
                    Label(loadingFM ? "正在加载私人 FM…" : "私人 FM", systemImage: "dot.radiowaves.left.and.right")
                }
                .disabled(loadingFM || !model.canDownload)
                NavigationLink {
                    RecommendedTracks(title: "每日推荐", method: "net.dailySongs")
                } label: {
                    Label("每日推荐", systemImage: "calendar")
                }
                .disabled(!model.canDownload)
            }
        }
        .font(ElderUI.rowTitleFont)
    }

    private var cellularRows: some View {
        Section {
            Button {
                model.setCellularEnabled(!model.cellularEnabled)
            } label: {
                Label(model.cellularEnabled ? "关闭蜂窝数据" : "使用蜂窝数据继续", systemImage: "antenna.radiowaves.left.and.right")
            }
            .font(ElderUI.rowTitleFont)
            Text("蜂窝数据用量（估算）：\(ByteCountFormatter.string(fromByteCount: Int64(clamping: model.cellularBytes), countStyle: .decimal))")
                .font(ElderUI.captionFont)
        } footer: {
            Text("蜂窝网络仅用于搜索和标准音质试听，每首最多 30 秒。下载需要 Wi-Fi。")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            TextField("歌名或歌手", text: $keyword)
                .textFieldStyle(.roundedBorder)
                .focused($isSearchFocused)
                .frame(minHeight: 44)
                .submitLabel(.search)
                .onSubmit { Task { await search() } }
            Button { Task { await search() } } label: {
                Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
            }
            .accessibilityLabel("搜索")
            .disabled(isSearching || keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .font(ElderUI.rowTitleFont)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .modifier(MiniReadingColumn())
        .background(.bar)
    }

    private var searchRows: some View {
        Section {
            if isSearching { ProgressView("搜索中…") }
            ForEach(results) { song in
                SongRow(song: song, onPlay: {
                    if model.playTemporarily([song]), model.onlinePlayback?.songID != song.id {
                        model.toasts.show("已加入临时曲目", level: .success)
                    }
                })
            }
        } header: {
            Text("搜索结果").id("searchResults")
        }
    }

    private func search() async {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSearching, model.canUseNetwork else { return }
        isSearchFocused = false
        isSearching = true
        defer { isSearching = false }
        do {
            guard let (songs, total) = try await model.search(text) else { return }
            results = songs
            if songs.isEmpty { model.toasts.show("没有找到曲目") }
            else if total > songs.count { model.toasts.show("共 \(total) 首，显示前 \(songs.count) 首") }
        } catch {
            model.toasts.show(error)
        }
    }

    private func personalFM() async {
        guard let service = model.wifiService, model.session?.loggedIn == true, !loadingFM else { return }
        loadingFM = true
        defer { loadingFM = false }
        do {
            let response = try await service.callDictionary("net.personalFm")
            guard model.wifiService === service else { return }
            let songs = (response["songs"] as? [Any])?.compactMap(RemoteSong.parse) ?? []
            if songs.isEmpty { model.toasts.show("私人 FM 暂无曲目"); return }
            model.playTemporarily(songs)
            model.selectedTab = .play
        } catch { model.toasts.show(error) }
    }
}

struct SongRow: View {
    @EnvironmentObject private var model: AppModel
    @State private var downloading = false
    @State private var sending = false
    let song: RemoteSong
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(song.name).font(ElderUI.rowTitleFont).foregroundStyle(.primary).lineLimit(2)
                    Text(song.artistText).font(ElderUI.captionFont).foregroundStyle(.secondary).lineLimit(1)
                    if let playback = model.onlinePlayback, playback.songID == song.id {
                        switch playback.stage {
                        case .finding: Text("正在寻找音源…").foregroundStyle(.secondary)
                        case .buffering: Text("正在缓冲…").foregroundStyle(.secondary)
                        case .playing: Text("正在播放").foregroundStyle(.secondary)
                        case .paused: Text("已暂停，点按继续").foregroundStyle(.secondary)
                        case .failed: Text("播放失败，点按重试").foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.onlinePlayback?.songID == song.id && model.onlinePlayback?.isLoading == true)
            if model.canDownload {
                Button {
                    Task {
                        downloading = true
                        let accepted = await model.download(song: song)
                        downloading = false
                        if accepted { model.toasts.show("已加入下载队列", level: .success) }
                    }
                } label: {
                    if downloading { ProgressView().frame(width: 44, height: 44) }
                    else { Image(systemName: "arrow.down.circle").font(.system(size: 28)).frame(width: 44, height: 44) }
                }
                .buttonStyle(.plain)
                .disabled(downloading)
                .accessibilityLabel("下载 \(song.name)")
                if model.homeDownloads.isPad {
                    Button {
                        Task {
                            sending = true
                            defer { sending = false }
                            do {
                                try await model.homeDownloads.send(song)
                                model.toasts.show("已发送到 iPhone，连接 Wi-Fi 后下载", level: .success)
                            } catch {
                                model.toasts.show(error, needsAttention: true)
                            }
                        }
                    } label: {
                        if sending { ProgressView().frame(width: 44, height: 44) }
                        else { Image(systemName: "iphone.and.arrow.forward").font(.title2).frame(width: 44, height: 44) }
                    }
                    .buttonStyle(.plain)
                    .disabled(sending)
                    .accessibilityLabel("发送 \(song.name) 到 iPhone")
                }
            }
        }
        .padding(.vertical, 6)
    }
}

private struct PublicPlaylistsSection: View {
    private struct Playlist: Identifiable {
        let id: Int64
        let name: String
    }

    private static let pageSize = 5
    @EnvironmentObject private var model: AppModel
    @State private var playlists: [Playlist] = []
    @State private var serviceID: ObjectIdentifier?
    @State private var loading = false
    @State private var loaded = false
    @State private var hasMore = true
    @State private var offset = 0
    @State private var tailIDOnScreen: Int64?
    @State private var requestedByScroll = false
    let scroll: Int

    var body: some View {
        Section("推荐歌单") {
            ForEach(playlists) { playlist in
                NavigationLink {
                    RecommendedTracks(title: playlist.name, method: "net.playlistDetail", playlistID: playlist.id)
                } label: {
                    Text(playlist.name)
                        .font(ElderUI.rowTitleFont)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .onAppear {
                    if playlist.id == playlists.last?.id {
                        tailIDOnScreen = playlist.id
                        loadMoreIfNeeded()
                    }
                }
                .onDisappear {
                    if tailIDOnScreen == playlist.id { tailIDOnScreen = nil }
                }
            }
            if loading || model.isStartingBridge { ProgressView() }
            else if playlists.isEmpty && loaded {
                Text("暂无推荐歌单").foregroundStyle(.secondary)
            } else if playlists.isEmpty {
                Button("重试推荐歌单") { loadMoreIfNeeded(firstPage: true) }
                    .disabled(model.wifiService == nil)
            }
        }
        .task(id: model.wifiService.map(ObjectIdentifier.init)) {
            guard let service = model.wifiService else { return }
            let id = ObjectIdentifier(service)
            guard serviceID != id else { return }
            serviceID = id
            playlists = []
            offset = 0
            hasMore = true
            loaded = false
            loading = false
            tailIDOnScreen = nil
            requestedByScroll = false
            await load(service)
        }
        .onChange(of: scroll) { _ in
            guard loaded, !playlists.isEmpty, !loading else { return }
            requestedByScroll = true
            loadMoreIfNeeded()
        }
    }

    private func loadMoreIfNeeded(firstPage: Bool = false) {
        guard !loading, hasMore, let service = model.wifiService, serviceID == ObjectIdentifier(service) else { return }
        if !firstPage {
            guard requestedByScroll, let tailIDOnScreen, playlists.last?.id == tailIDOnScreen else { return }
        }
        requestedByScroll = false
        loading = true
        Task { await load(service) }
    }

    private func load(_ service: BridgeService) async {
        loading = true
        defer { if serviceID == ObjectIdentifier(service) { loading = false } }
        do {
            let response = try await service.callDictionary("net.topPlaylists", params: ["limit": Self.pageSize, "offset": offset])
            guard model.wifiService === service, !Task.isCancelled else { return }
            let rows = response["playlists"] as? [[String: Any]] ?? []
            var existing = Set(playlists.map(\.id))
            let page: [Playlist] = rows.compactMap { entry in
                guard let id = (entry["id"] as? NSNumber)?.int64Value, let name = entry["name"] as? String,
                      existing.insert(id).inserted else { return nil }
                return Playlist(id: id, name: name)
            }
            playlists.append(contentsOf: page)
            offset += rows.count
            loaded = true
            hasMore = rows.count == Self.pageSize && !page.isEmpty
        } catch {
            guard model.wifiService === service, !Task.isCancelled else { return }
            model.toasts.show(error, level: .warning)
        }
    }
}

private struct RecommendedTracks: View {
    @EnvironmentObject private var model: AppModel
    @State private var songs: [RemoteSong] = []
    @State private var loading = true
    @State private var loadFinished = false
    let title: String
    let method: String
    var playlistID: Int64? = nil

    var body: some View {
        List {
            if loading { ProgressView() }
            if loadFinished && songs.isEmpty { Text("暂无曲目").foregroundStyle(.secondary) }
            ForEach(songs) { song in
                SongRow(song: song) {
                    if model.playTemporarily([song]), model.onlinePlayback?.songID != song.id {
                        model.toasts.show("已加入临时曲目", level: .success)
                    }
                }
            }
        }
        .navigationTitle(title)
        .task {
            defer { loading = false }
            guard let service = model.wifiService else { model.toasts.show("请连接 Wi-Fi", level: .warning); return }
            do {
                let params: [String: Any] = playlistID.map { ["id": $0] } ?? [:]
                let response = try await service.callDictionary(method, params: params)
                guard model.wifiService === service, !Task.isCancelled else { return }
                let tracks = (response["songs"] as? [Any])?.compactMap(RemoteSong.parse) ?? []
                var seen = Set<Int64>()
                songs = tracks.filter { seen.insert($0.id).inserted }
                loadFinished = true
            } catch { model.toasts.show(error) }
        }
    }
}
