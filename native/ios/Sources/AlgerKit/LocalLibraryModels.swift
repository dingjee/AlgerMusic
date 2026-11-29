import Foundation

/// 本机专辑（由本机曲库派生；**完全离线**，不依赖桥接 / 网络）。
///
/// 专辑来源优先级：下载队列元数据里的专辑名 → 文件所在 **第一层子目录** 名
/// → 兜底名「Local Files」（根目录下的下载文件，专辑未知）。
public struct LocalAlbum: Identifiable, Equatable {
    /// 稳定 id：专辑名（同名的合并成一个）。
    public let id: String
    public let name: String
    /// 专辑里的艺人（去重、保持出现顺序）。
    public let artistNames: [String]
    /// 专辑里的曲目。
    public let tracks: [LocalTrack]

    public init(name: String, artistNames: [String], tracks: [LocalTrack]) {
        self.id = name
        self.name = name
        self.artistNames = artistNames
        self.tracks = tracks
    }

    public var trackCount: Int { tracks.count }

    public var artistText: String {
        artistNames.isEmpty ? LocalArtist.unknownName : artistNames.joined(separator: " / ")
    }

    /// 兜底专辑（专辑未知的根目录文件）；浏览时排在最后。
    public var isCatchAll: Bool { name == LocalLibraryStore.unknownAlbumName }
}

/// 本机艺人（由本机曲库派生；**完全离线**）。
public struct LocalArtist: Identifiable, Equatable {
    /// 未知艺人（文件没有艺人信息时的归类名）。
    public static let unknownName = "Unknown Artist"

    /// 稳定 id：艺人名。
    public let id: String
    public let name: String
    /// 艺人的曲目。
    public let tracks: [LocalTrack]

    public init(name: String, tracks: [LocalTrack]) {
        self.id = name
        self.name = name
        self.tracks = tracks
    }

    public var trackCount: Int { tracks.count }

    /// 艺人名（空艺人归到「未知艺人」）。
    public var displayName: String { name.isEmpty ? Self.unknownName : name }

    /// 涉及的专辑名（去重、保持出现顺序）。
    public var albumNames: [String] {
        var seen: [String] = []
        for track in tracks where !seen.contains(track.album) { seen.append(track.album) }
        return seen
    }
}

/// 本机搜索结果（**分类**：歌曲 / 专辑 / 艺人 / 歌单）。
///
/// 搜索页据此在 **上方** 展示对应的本机类别；网络结果另算，互不影响。
public struct LocalSearchResults: Equatable {
    public var songs: [LocalTrack]
    public var albums: [LocalAlbum]
    public var artists: [LocalArtist]
    public var playlists: [LocalPlaylist]

    public init(
        songs: [LocalTrack] = [],
        albums: [LocalAlbum] = [],
        artists: [LocalArtist] = [],
        playlists: [LocalPlaylist] = []
    ) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
    }

    public var isEmpty: Bool {
        songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty
    }

    public var totalCount: Int {
        songs.count + albums.count + artists.count + playlists.count
    }
}
