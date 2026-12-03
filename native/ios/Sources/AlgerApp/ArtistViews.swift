import AlgerKit
import AVFoundation
import SwiftUI

struct ArtistSelection: Identifiable {
    let id = UUID()
    let songID: Int64
    let artists: [RemoteArtist]
    var sharedFile: SharedMusicFile?
}

struct TrackArtistLink: View {
    @EnvironmentObject private var model: AppModel
    var songID: Int64
    var artists: [RemoteArtist]
    var font: Font = ElderUI.captionFont

    var body: some View {
        let name = artists.map(\.name).filter { !$0.isEmpty }.joined(separator: " / ")
        if model.canUseNetwork, !name.isEmpty || songID > 0 {
            Button {
                model.artistSelection = ArtistSelection(songID: songID, artists: artists)
            } label: {
                Label(name.isEmpty ? "查看艺人" : name, systemImage: "person.crop.circle")
                    .font(font)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityHint("查看艺人热门曲目")
        } else if !name.isEmpty {
            Text(name).font(font).foregroundStyle(.secondary)
        }
    }
}

struct FollowedArtistsSection: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.artistAccount != nil {
            Section("关注的艺人") {
                if let artists = model.followedArtists {
                    if artists.isEmpty {
                        Text("还没有关注艺人").foregroundStyle(.secondary)
                    } else {
                        ForEach(artists.prefix(3)) { artist in
                            ArtistPageLink(artist: artist)
                        }
                        if artists.count > 3 {
                            NavigationLink("查看全部") { FollowedArtistsList() }
                        }
                    }
                } else if let error = model.followError {
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") { Task { await model.refreshFollowedArtists() } }
                } else {
                    ProgressView()
                }
            }
            .font(ElderUI.rowTitleFont)
        }
    }
}

private struct FollowedArtistsList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List {
            if model.artistAccount == nil {
                Text("请连接 Wi-Fi 并登录网易云音乐").foregroundStyle(.secondary)
            } else if let artists = model.followedArtists {
                if artists.isEmpty {
                    Text("还没有关注艺人").foregroundStyle(.secondary)
                }
                ForEach(artists) { artist in ArtistPageLink(artist: artist) }
            } else if let error = model.followError {
                Text(error).foregroundStyle(.secondary)
                Button("重试") { Task { await model.refreshFollowedArtists() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("关注的艺人")
        .refreshable { await model.refreshFollowedArtists() }
    }
}

struct FollowedArtistNewSongsSection: View {
    @EnvironmentObject private var model: AppModel
    @State private var result: FeedResult?
    @State private var reload = 0

    private struct FeedKey: Hashable {
        let account: AppModel.ArtistAccount
        let artistIDs: Set<Int64>
        let revision: Int
        let reload: Int
    }

    private struct FeedResult {
        let key: FeedKey
        let songs: [RemoteSong]
        var error: String?
    }

    private var key: FeedKey? {
        guard let account = model.artistAccount, let artists = model.followedArtists, !artists.isEmpty else { return nil }
        return FeedKey(
            account: account, artistIDs: Set(artists.map(\.id)), revision: model.artistFeedRevision, reload: reload
        )
    }

    var body: some View {
        if let key {
            Section("关注艺人新曲") {
                if let result, result.key == key {
                    if let error = result.error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") { reload += 1 }
                    } else if result.songs.isEmpty {
                        Text("暂无新曲").foregroundStyle(.secondary)
                    } else {
                        ForEach(result.songs.prefix(3)) { song in
                            catalogSongRow(song, model: model)
                        }
                        if result.songs.count > 3 {
                            NavigationLink("查看全部新曲") {
                                FollowedArtistNewSongsList(account: key.account, artistIDs: key.artistIDs, songs: result.songs)
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .task(id: key) { await load(key) }
        }
    }

    private func load(_ request: FeedKey) async {
        guard let service = model.wifiService else { return }
        do {
            let songs = try await service.followedArtistSongs(artistIDs: request.artistIDs)
            guard !Task.isCancelled, key == request else { return }
            result = FeedResult(key: request, songs: songs)
        } catch {
            guard !Task.isCancelled, key == request else { return }
            result = FeedResult(key: request, songs: [], error: DownloadStore.describe(error))
        }
    }
}

private struct FollowedArtistNewSongsList: View {
    @EnvironmentObject private var model: AppModel
    let account: AppModel.ArtistAccount
    let artistIDs: Set<Int64>
    let songs: [RemoteSong]

    var body: some View {
        List {
            if model.artistAccount == account, Set(model.followedArtists?.map(\.id) ?? []) == artistIDs {
                ForEach(songs) { song in catalogSongRow(song, model: model) }
            } else {
                Text("请连接 Wi-Fi 并登录网易云音乐").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关注艺人新曲")
    }
}

private struct ArtistPageLink: View {
    let artist: RemoteArtist

    var body: some View {
        NavigationLink {
            ArtistPage(artist: artist)
        } label: {
            Label(artist.name, systemImage: "person.crop.circle")
                .font(ElderUI.rowTitleFont)
        }
    }
}

private struct ArtistPage: View {
    @EnvironmentObject private var model: AppModel
    let artist: RemoteArtist
    @State private var songs: [RemoteSong]?
    @State private var error: String?
    @State private var reload = 0

    var body: some View {
        List {
            if model.artistAccount != nil {
                followButton
            }
            Section("热门曲目") {
                if !model.canUseNetwork {
                    Text("请联网查看艺人热门曲目").foregroundStyle(.secondary)
                } else if let songs {
                    if songs.isEmpty { Text("暂无热门曲目").foregroundStyle(.secondary) }
                    ForEach(songs) { song in catalogSongRow(song, model: model) }
                } else if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") { reload += 1 }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle(artist.name)
        .task(id: model.artistAccount) {
            if model.followedArtists == nil { await model.refreshFollowedArtists() }
        }
        .task(id: RequestKey(connection: model.artistConnectivity, reload: reload)) { await loadSongs() }
        .refreshable {
            await loadSongs()
            await model.refreshFollowedArtists()
        }
    }

    @ViewBuilder private var followButton: some View {
        if let followed = model.followedArtists {
            let isFollowing = followed.contains { $0.id == artist.id }
            Button {
                Task { await model.toggleArtistFollow(artist) }
            } label: {
                Label(isFollowing ? "取消关注" : "关注艺人", systemImage: isFollowing ? "person.fill.checkmark" : "person.badge.plus")
            }
            .disabled(model.followMutation != nil)
            .font(ElderUI.rowTitleFont)
        } else if let error = model.followError {
            Text(error).foregroundStyle(.secondary)
            Button("重试加载关注状态") { Task { await model.refreshFollowedArtists() } }
        } else {
            ProgressView()
        }
    }

    private func loadSongs() async {
        error = nil
        guard let connection = model.artistConnectivity else { songs = nil; return }
        do {
            var seen = Set<Int64>()
            let result = try await model.readArtistCatalog { service in
                try await service.artistTopSongs(id: artist.id)
            }
            guard !Task.isCancelled, model.artistConnectivity == connection else { return }
            songs = result.filter { seen.insert($0.id).inserted }
        } catch {
            guard !Task.isCancelled, model.artistConnectivity == connection else { return }
            songs = nil
            self.error = DownloadStore.describe(error)
        }
    }
}

private struct RequestKey: Hashable {
    let connection: UUID?
    let reload: Int
}

struct TrackArtistPage: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let selection: ArtistSelection
    @State private var candidates: [RemoteArtist]?
    @State private var direct = false
    @State private var error: String?
    @State private var reload = 0

    var body: some View {
        NavigationStack {
            Group {
                if direct, let artist = candidates?.first {
                    ArtistPage(artist: artist)
                } else {
                    List {
                        if !model.canUseNetwork {
                            Text("请联网查看艺人").foregroundStyle(.secondary)
                        } else if let candidates {
                            if candidates.isEmpty { Text("没有找到匹配的艺人").foregroundStyle(.secondary) }
                            ForEach(candidates) { artist in ArtistPageLink(artist: artist) }
                        } else if let error {
                            Text(error).foregroundStyle(.secondary)
                            Button("重试") { reload += 1 }
                        } else {
                            ProgressView()
                        }
                    }
                    .navigationTitle("艺人")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task(id: RequestKey(connection: model.artistConnectivity, reload: reload)) { await loadArtists() }
        }
    }

    private func loadArtists() async {
        guard let connection = model.artistConnectivity else { return }
        error = nil
        if !direct { candidates = nil }
        do {
            let result = try await model.readArtistCatalog { service in
                try await lookupArtists(service)
            }
            guard !Task.isCancelled, model.artistConnectivity == connection else { return }
            direct = result.direct
            candidates = result.artists
        } catch {
            guard !Task.isCancelled, model.artistConnectivity == connection else { return }
            self.error = DownloadStore.describe(error)
        }
    }

    private func lookupArtists(_ service: BridgeService) async throws -> (artists: [RemoteArtist], direct: Bool) {
        let known = selection.artists.filter { $0.id > 0 }
        if !known.isEmpty { return (known, known.count == 1) }
        if selection.songID > 0,
           let song = try await service.songDetails(id: selection.songID) {
            let artists = song.artists.filter { $0.id > 0 }
            if !artists.isEmpty { return (artists, artists.count == 1) }
        }
        var names = selection.artists.map(\.name)
        if let file = selection.sharedFile {
            let access = try file.playbackAccess(localOnly: true)
            defer { withExtendedLifetime(access) {} }
            let asset = AVURLAsset(url: access.url, options: [AVURLAssetAllowsCellularAccessKey: false])
            let tags = try await asset.load(.commonMetadata)
            if let tag = tags.first(where: { $0.commonKey == .commonKeyArtist }),
               let name = try await tag.load(.stringValue) { names.append(name) }
        }
        var seen = Set<Int64>()
        var results: [RemoteArtist] = []
        for name in names.flatMap({ $0.components(separatedBy: " / ") }) where !name.isEmpty {
            try Task.checkCancellation()
            results += try await service.searchArtists(named: name).filter { seen.insert($0.id).inserted }
        }
        return (results, false)
    }
}

@MainActor
private func catalogSongRow(_ song: RemoteSong, model: AppModel) -> some View {
    SongRow(song: song) {
        if model.playTemporarily([song]), model.onlinePlayback?.songID != song.id {
            model.toasts.show("已加入临时曲目", level: .success)
        }
    }
}
