import AlgerKit
import SwiftUI

/// 媒体库 · 歌曲分区（本机曲库；点按即播，完全离线）。
struct LibrarySongsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: LocalLibraryStore
    @State private var trackToAdd: LocalTrack?

    var body: some View {
        List {
            if store.tracks.isEmpty {
                Section {
                    emptyState
                }
            } else {
                Section("On-Device Songs · \(store.tracks.count)") {
                    ForEach(store.tracks) { track in
                        LocalTrackRow(track: track) {
                            model.play(local: track, in: store.tracks)
                        }
                        .contextMenu {
                            Button {
                                trackToAdd = track
                            } label: {
                                Label("Add to Playlist", systemImage: "text.badge.plus")
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await model.rescanLocalLibrary() }
        .sheet(item: $trackToAdd) { track in
            AddToPlaylistSheet(playlists: store.playlists, track: track)
        }
    }

    /// 空态：与设置页同一条路径指引（Files → On My iPhone / On My iPad →
    /// Alger Music → Downloads），并说明只索引支持的音频。
    ///
    /// **导入入口在设置页**（标题栏齿轮 → Import Music），这里只给指引。
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No songs on this device yet")
                .font(.headline)
            Text(AppStrings.libraryEmptyGuidance)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("You can also import audio files from the Files app in Settings (Import Music).")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(AppStrings.supportedAudioNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let issue = store.scanIssue {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 6)
    }
}

/// 媒体库 · 专辑分区（由本机曲库派生；离线可浏览）。
struct LibraryAlbumsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: LocalLibraryStore

    var body: some View {
        List {
            if store.albums.isEmpty {
                Section {
                    Text("No albums to browse on this device yet")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("On-Device Albums · \(store.albums.count)") {
                    ForEach(store.albums) { album in
                        NavigationLink {
                            LocalAlbumDetailView(store: store, albumName: album.name)
                        } label: {
                            LocalAlbumRow(album: album)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await model.rescanLocalLibrary() }
    }
}

/// 媒体库 · 艺人分区（由本机曲库派生；离线可浏览）。
struct LibraryArtistsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: LocalLibraryStore

    var body: some View {
        List {
            if store.artists.isEmpty {
                Section {
                    Text("No artists to browse on this device yet")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("On-Device Artists · \(store.artists.count)") {
                    ForEach(store.artists) { artist in
                        NavigationLink {
                            LocalArtistDetailView(store: store, artistName: artist.name)
                        } label: {
                            LocalArtistRow(artist: artist)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await model.rescanLocalLibrary() }
    }
}

/// 媒体库 · 歌单分区（本机歌单；新建 / 改名 / 删除都在本机完成）。
struct LibraryPlaylistsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var playlists: LocalPlaylistStore
    @State private var showingCreate = false
    @State private var newName = ""

    var body: some View {
        List {
            Section {
                Button {
                    newName = ""
                    showingCreate = true
                } label: {
                    Label("New Playlist", systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
            Section("On-Device Playlists · \(playlists.playlists.count)") {
                if playlists.playlists.isEmpty {
                    Text("No playlists yet. Create one, then add on-device songs to it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(playlists.playlists) { playlist in
                        NavigationLink {
                            LocalPlaylistDetailView(
                                playlists: playlists,
                                library: model.localLibrary,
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
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                playlists.delete(id: playlist.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .alert("New Playlist", isPresented: $showingCreate) {
            TextField("Playlist name", text: $newName)
            Button("Create") { createPlaylist() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Playlists stay on this device and are never uploaded.")
        }
    }

    private func createPlaylist() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if playlists.playlist(named: name) != nil {
            model.alertMessage = "A playlist with that name already exists."
            return
        }
        playlists.create(name: name)
    }
}

/// 专辑行：封面（**用专辑里第一个已知文件**代表）+ 名称 + 曲目数 / 艺人。
struct LocalAlbumRow: View {
    let album: LocalAlbum

    var body: some View {
        HStack(spacing: 12) {
            ArtworkThumbnail(
                localFileURL: representativeFile,
                size: 40,
                fallback: "square.stack"
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name)
                    .font(.body)
                    .lineLimit(1)
                Text("\(AppStrings.songCount(album.trackCount)) · \(album.artistText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    /// 代表文件：专辑里 **第一个已知文件**（优先有内容的，其次第一条）。
    private var representativeFile: URL? {
        album.tracks.first(where: { $0.fileSize > 0 })?.url ?? album.tracks.first?.url
    }
}

/// 艺人行。
struct LocalArtistRow: View {
    let artist: LocalArtist

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.displayName)
                    .font(.body)
                    .lineLimit(1)
                Text("\(AppStrings.songCount(artist.trackCount)) · \(artist.albumNames.joined(separator: " / "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 专辑详情（曲目来自本机曲库；离线可播）。
struct LocalAlbumDetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: LocalLibraryStore
    let albumName: String
    @State private var trackToAdd: LocalTrack?

    private var tracks: [LocalTrack] {
        store.albums.first { $0.name == albumName }?.tracks ?? []
    }

    var body: some View {
        List {
            if tracks.isEmpty {
                Section {
                    Text("This album's tracks are no longer on the device")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section(AppStrings.trackCount(tracks.count)) {
                    ForEach(tracks) { track in
                        LocalTrackRow(track: track) {
                            model.play(local: track, in: tracks)
                        }
                        .contextMenu {
                            Button {
                                trackToAdd = track
                            } label: {
                                Label("Add to Playlist", systemImage: "text.badge.plus")
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(albumName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $trackToAdd) { track in
            AddToPlaylistSheet(playlists: store.playlists, track: track)
        }
    }
}

/// 艺人详情（曲目 + 专辑；离线可播）。
struct LocalArtistDetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var store: LocalLibraryStore
    let artistName: String
    @State private var trackToAdd: LocalTrack?

    private var artist: LocalArtist? {
        store.artists.first { $0.name == artistName }
    }

    var body: some View {
        List {
            if let artist, !artist.albumNames.isEmpty {
                Section("Albums") {
                    ForEach(artist.albumNames, id: \.self) { albumName in
                        NavigationLink {
                            LocalAlbumDetailView(store: store, albumName: albumName)
                        } label: {
                            Text(albumName)
                        }
                    }
                }
            }
            if let artist, !artist.tracks.isEmpty {
                Section("Songs · \(artist.trackCount)") {
                    ForEach(artist.tracks) { track in
                        LocalTrackRow(track: track) {
                            model.play(local: track, in: artist.tracks)
                        }
                        .contextMenu {
                            Button {
                                trackToAdd = track
                            } label: {
                                Label("Add to Playlist", systemImage: "text.badge.plus")
                            }
                        }
                    }
                }
            } else {
                Section {
                    Text("This artist's tracks are no longer on the device")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(artist?.displayName ?? artistName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $trackToAdd) { track in
            AddToPlaylistSheet(playlists: store.playlists, track: track)
        }
    }
}

/// 歌单详情（编辑：改名 / 删歌 / 清空 / 删除歌单）。
struct LocalPlaylistDetailView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var playlists: LocalPlaylistStore
    @ObservedObject var library: LocalLibraryStore
    let playlistID: UUID
    @State private var showingRename = false
    @State private var newName = ""

    private var playlist: LocalPlaylist? { playlists.playlist(id: playlistID) }

    private var entries: [LocalPlaylistEntry] {
        guard let playlist else { return [] }
        return playlists.entries(of: playlist, library: library)
    }

    var body: some View {
        List {
            if playlist == nil {
                Section {
                    Text("This playlist has been deleted")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if entries.isEmpty {
                Section {
                    Text("This playlist has no songs yet")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Songs · \(entries.count)") {
                    ForEach(entries) { entry in
                        if let track = entry.track {
                            LocalTrackRow(track: track) {
                                model.play(local: track, in: entries.compactMap(\.track))
                            }
                        } else {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.name)
                                        .font(.body.weight(.medium))
                                        .lineLimit(2)
                                    Text("The file is no longer on this device")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "questionmark.circle")
                                    .font(.system(size: 22))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            guard entries.indices.contains(index) else { continue }
                            playlists.remove(trackID: entries[index].id, from: playlistID)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(playlist?.name ?? "Playlist")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        newName = playlist?.name ?? ""
                        showingRename = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    Button {
                        playlists.removeAllTracks(from: playlistID)
                    } label: {
                        Label("Remove All Songs", systemImage: "trash")
                    }
                    Button(role: .destructive) {
                        playlists.delete(id: playlistID)
                        dismiss()
                    } label: {
                        Label("Delete Playlist", systemImage: "xmark.bin")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .alert("Rename Playlist", isPresented: $showingRename) {
            TextField("Playlist name", text: $newName)
            Button("Save") { rename() }
            Button("Cancel", role: .cancel) { }
        }
    }

    private func rename() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        playlists.rename(id: playlistID, to: name)
    }
}

/// 「加入歌单」面板（选歌单 / 新建歌单并加入）。
struct AddToPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var playlists: LocalPlaylistStore
    let track: LocalTrack
    @State private var showingCreate = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        newName = ""
                        showingCreate = true
                    } label: {
                        Label("New Playlist and Add", systemImage: "plus")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                }
                Section("Add to Playlist") {
                    if playlists.playlists.isEmpty {
                        Text("No playlists yet")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(playlists.playlists) { playlist in
                        Button {
                            add(to: playlist)
                        } label: {
                            HStack {
                                Text(playlist.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                // 引用是 **媒体根相对路径**（与落盘口径一致）。
                                if let reference = playlists.reference(for: track),
                                   playlist.trackIDs.contains(reference) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("New Playlist", isPresented: $showingCreate) {
                TextField("Playlist name", text: $newName)
                Button("Create and Add") { createAndAdd() }
                Button("Cancel", role: .cancel) { }
            }
        }
    }

    private func add(to playlist: LocalPlaylist) {
        playlists.add(track: track, to: playlist.id)
    }

    private func createAndAdd() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let created = playlists.create(name: name)
        if let created {
            playlists.add(track: track, to: created.id)
        }
    }
}
