import AlgerKit
import Foundation
import XCTest

/// Spotify 导出文件解析回归（iOS 夹具移植）：两种官方格式、跳过计数、
/// 容错、多文件合并、**原曲序与重复曲目**。
final class SpotifyDataParserTests: XCTestCase {
    // MARK: - Playlist*.json（扁平字段，常见格式）

    func testParseFlatPlaylistItemsKeepsOrderAndFields() throws {
        let json = """
        {
          "playlists": [
            {
              "name": "Roadtrip",
              "uri": "spotify:playlist:37i9dQZF1E4units",
              "items": [
                {"track": {"trackName": "First", "artistName": "Alpha", "albumName": "Album One", "trackUri": "spotify:track:111", "msPlayed": 120000}},
                {"track": {"trackName": "Second", "artistName": "Beta", "albumName": "Album Two", "trackUri": "spotify:track:222", "msPlayed": 90000}},
                {"track": {"trackName": "Third", "artistName": "Alpha", "albumName": "Album One", "trackUri": "spotify:track:333", "msPlayed": 1}}
              ]
            }
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "Playlist1.json")
        XCTAssertEqual(result.issues, [])
        XCTAssertEqual(result.playlists.count, 1)
        let playlist = try XCTUnwrap(result.playlists.first)
        XCTAssertEqual(playlist.id, "spotify:playlist:37i9dQZF1E4units")
        XCTAssertEqual(playlist.name, "Roadtrip")
        XCTAssertEqual(playlist.sourceFileName, "Playlist1.json")
        XCTAssertEqual(playlist.tracks.map(\.name), ["First", "Second", "Third"], "必须保留原曲序")
        XCTAssertEqual(playlist.tracks[0].uri, "spotify:track:111")
        XCTAssertEqual(playlist.tracks[0].artistName, "Alpha")
        XCTAssertEqual(playlist.tracks[0].albumName, "Album One")
        // msPlayed 是试听时长，不是曲目时长：不得当作 duration。
        XCTAssertEqual(playlist.tracks[0].durationMs, 0)
        XCTAssertEqual(result.skippedTrackCount, 0)
    }

    // MARK: - 同一首歌重复出现（逐条保留）

    func testDuplicateTracksAreKeptInOriginalOrder() throws {
        let json = """
        {
          "playlists": [
            {
              "name": "Repeat",
              "uri": "spotify:playlist:dup",
              "items": [
                {"track": {"trackName": "Hook", "artistName": "Alpha", "albumName": "A", "trackUri": "spotify:track:h1"}},
                {"track": {"trackName": "Verse", "artistName": "Alpha", "albumName": "A", "trackUri": "spotify:track:v1"}},
                {"track": {"trackName": "Hook", "artistName": "Alpha", "albumName": "A", "trackUri": "spotify:track:h1"}}
              ]
            }
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "PlaylistDup.json")
        let playlist = try XCTUnwrap(result.playlists.first)
        XCTAssertEqual(playlist.tracks.map(\.name), ["Hook", "Verse", "Hook"], "重复曲目要逐条保留")
        XCTAssertEqual(playlist.tracks.map(\.matchKey), [
            "spotify:track:h1",
            "spotify:track:v1",
            "spotify:track:h1",
        ], "重复条目共享同一个匹配键")
        XCTAssertEqual(result.skippedTrackCount, 0, "重复条目不是跳过项")
    }

    // MARK: - trackMetadata（较新格式）

    func testParseTrackMetadataFormatWithDuration() throws {
        let json = """
        {
          "playlists": [
            {
              "name": "New Format",
              "items": [
                {"track": {"trackMetadata": {"trackName": "Song", "artistName": "Artist", "albumName": "Album", "trackUri": "spotify:track:abc", "duration": 210000}}}
              ]
            }
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "Playlist2.json")
        let track = try XCTUnwrap(result.playlists.first?.tracks.first)
        XCTAssertEqual(track.name, "Song")
        XCTAssertEqual(track.artistName, "Artist")
        XCTAssertEqual(track.albumName, "Album")
        XCTAssertEqual(track.uri, "spotify:track:abc")
        XCTAssertEqual(track.durationMs, 210_000, "duration 字段是曲目时长，要保留为匹配信号")
    }

    // MARK: - 跳过：播客 / 本地文件 / 无音乐数据

    func testSkipsEpisodesLocalFilesAndCountsThem() throws {
        let json = """
        {
          "playlists": [
            {
              "name": "Mixed",
              "items": [
                {"track": {"episodeName": "Ep 1", "showName": "Show", "episodeUri": "spotify:episode:1", "showUri": "spotify:show:1"}},
                {"track": {"trackName": "Voice", "artistName": "", "albumName": "", "trackUri": "spotify:episode:9"}},
                {"track": {"trackName": "Local", "artistName": "Me", "albumName": "", "trackUri": "spotify:local:Me:Local:180"}},
                {"track": {"trackUri": "spotify:track:kept", "trackName": "Kept", "artistName": "A", "albumName": "B"}},
                {"episodeName": "Bare Episode", "showName": "Show", "episodeUri": "spotify:episode:2", "showUri": "spotify:show:1"},
                {"track": {"artistName": "NoName", "albumName": "X"}}
              ]
            }
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "Playlist3.json")
        XCTAssertEqual(result.playlists.count, 1, "有可播放曲目时歌单要保留")
        let playlist = try XCTUnwrap(result.playlists.first)
        XCTAssertEqual(playlist.tracks.map(\.name), ["Kept"])
        XCTAssertEqual(result.skippedTrackCount, 5, "播客 ×3 + 本地文件 + 无曲名都要跳过并计数")
        XCTAssertEqual(playlist.skippedTrackCount, 5, "跳过数要落在歌单上")
    }

    func testPlaylistWithoutPlayableTracksIsSkippedEntirely() throws {
        let json = """
        {
          "playlists": [
            {"name": "Podcasts Only", "items": [
              {"track": {"episodeName": "Ep", "showName": "S", "episodeUri": "spotify:episode:1", "showUri": "spotify:show:1"}}
            ]}
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "Playlist4.json")
        XCTAssertTrue(result.playlists.isEmpty)
        XCTAssertEqual(result.skippedPlaylistCount, 1)
        XCTAssertTrue(result.issues.contains { $0.contains("Podcasts Only") }, "整单跳过要给出说明")
    }

    // MARK: - YourLibrary.json

    func testParseYourLibraryArtistsIncludingURIOnly() throws {
        let json = """
        {
          "artists": [
            {"artistName": "Named Artist", "artistUri": "spotify:artist:aaa"},
            {"artistUri": "spotify:artist:bbb"},
            {"artistName": "No URI"},
            {"albumName": "Not an artist"}
          ],
          "shows": [
            {"showName": "Podcast A", "showUri": "spotify:show:1"},
            {"showName": "Podcast B", "showUri": "spotify:show:2"}
          ],
          "albums": [
            {"albumName": "Album", "albumUri": "spotify:album:1"}
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "YourLibrary.json")
        XCTAssertEqual(result.artists.count, 3)
        XCTAssertEqual(result.artists[0].name, "Named Artist")
        XCTAssertEqual(result.artists[0].id, "spotify:artist:aaa")
        XCTAssertEqual(result.artists[1].name, "", "只有 URI 的条目照常导入")
        XCTAssertTrue(result.artists[1].isURLOnly)
        XCTAssertEqual(result.artists[1].id, "spotify:artist:bbb")
        XCTAssertEqual(result.artists[2].name, "No URI")
        XCTAssertEqual(result.artists[2].id, "artist-name:nouri", "无 URI 的艺人用紧凑归一化名做身份")
        XCTAssertEqual(result.skippedShowCount, 2)
        XCTAssertTrue(result.issues.contains { $0.contains("播客节目") })
        XCTAssertTrue(result.issues.contains { $0.contains("收藏专辑") })
    }

    func testYourLibraryPlaylistsWithoutItemsAreCountedNotImported() throws {
        let json = """
        {
          "artists": [],
          "playlists": [
            {"name": "Just A Stub", "uri": "spotify:playlist:xyz"}
          ]
        }
        """
        let result = SpotifyDataParser.parse(data: Data(json.utf8), fileName: "YourLibrary.json")
        XCTAssertTrue(result.playlists.isEmpty)
        XCTAssertEqual(result.skippedPlaylistCount, 1)
    }

    // MARK: - 容错

    func testMalformedJSONReportsIssueInsteadOfThrowing() {
        let result = SpotifyDataParser.parse(data: Data("{broken".utf8), fileName: "Broken.json")
        XCTAssertTrue(result.playlists.isEmpty)
        XCTAssertTrue(result.issues.contains { $0.contains("不是合法的 JSON") })
    }

    func testJSONWithoutSpotifyKeysReportsIssue() {
        let result = SpotifyDataParser.parse(data: Data(#"{"hello": "world"}"#.utf8), fileName: "Other.json")
        XCTAssertTrue(result.playlists.isEmpty)
        XCTAssertTrue(result.issues.contains { $0.contains("没有 Spotify 歌单或艺人") })
    }

    func testEmptyDataReportsIssue() {
        let result = SpotifyDataParser.parse(data: Data(), fileName: "Empty.json")
        XCTAssertTrue(result.issues.contains { $0.contains("空文件") })
    }

    // MARK: - 多文件合并（aggregate）

    func testAggregateMergesMultipleFilesAndDeduplicatesByIdentity() throws {
        let playlistsA = """
        {"playlists": [
          {"name": "A", "uri": "spotify:playlist:pa", "items": [
            {"track": {"trackName": "A1", "artistName": "X", "albumName": "", "trackUri": "spotify:track:a1"}},
            {"track": {"trackName": "A2", "artistName": "X", "albumName": "", "trackUri": "spotify:track:a2"}}
          ]},
          {"name": "Shared", "uri": "spotify:playlist:ps", "items": [
            {"track": {"trackName": "Old", "artistName": "X", "albumName": "", "trackUri": "spotify:track:old"}}
          ]}
        ]}
        """
        let playlistsB = """
        {"playlists": [
          {"name": "B", "items": [
            {"track": {"trackName": "B1", "artistName": "Y", "albumName": "", "trackUri": "spotify:track:b1"}}
          ]},
          {"name": "Shared", "uri": "spotify:playlist:ps", "items": [
            {"track": {"trackName": "New", "artistName": "X", "albumName": "", "trackUri": "spotify:track:new"}}
          ]}
        ], "artists": [
          {"artistUri": "spotify:artist:q"},
          {"artistUri": "spotify:artist:r", "artistName": "Named"}
        ]}
        """
        let library = """
        {"artists": [
          {"artistUri": "spotify:artist:q", "artistName": "Upgraded Name"},
          {"artistUri": "spotify:artist:s"}
        ]}
        """
        let summary = SpotifyDataParser.aggregate([
            (name: "Playlist1.json", data: Data(playlistsA.utf8)),
            (name: "Playlist2.json", data: Data(playlistsB.utf8)),
            (name: "YourLibrary.json", data: Data(library.utf8)),
        ])
        XCTAssertEqual(summary.fileCount, 3)
        XCTAssertEqual(summary.playlists.count, 3, "同身份歌单只保留一份（后出现的胜出）")
        let shared = try XCTUnwrap(summary.playlists.first { $0.id == "spotify:playlist:ps" })
        XCTAssertEqual(shared.tracks.first?.name, "New")
        XCTAssertEqual(shared.sourceFileName, "Playlist2.json")
        XCTAssertEqual(summary.playlists.map(\.name), ["A", "Shared", "B"], "歌单保持首次出现顺序")
        XCTAssertEqual(summary.artists.count, 3)
        let upgraded = try XCTUnwrap(summary.artists.first { $0.id == "spotify:artist:q" })
        XCTAssertEqual(upgraded.name, "Upgraded Name", "只有 URI 的旧条目要被带名字的条目补名")
        XCTAssertEqual(summary.artists.first?.id, "spotify:artist:q", "艺人保持首次出现顺序")
    }

    func testAggregateNamelessPlaylistIdentityIsNormalized() throws {
        let file1 = """
        {"playlists": [{"name": "My Mix  cafe", "items": [
          {"track": {"trackName": "T", "artistName": "A", "albumName": "", "trackUri": "spotify:track:t1"}}
        ]}]}
        """
        let file2 = """
        {"playlists": [{"name": "My Mix Café", "items": [
          {"track": {"trackName": "T2", "artistName": "A", "albumName": "", "trackUri": "spotify:track:t2"}}
        ]}]}
        """
        let summary = SpotifyDataParser.aggregate([
            (name: "Playlist1.json", data: Data(file1.utf8)),
            (name: "Playlist2.json", data: Data(file2.utf8)),
        ])
        XCTAssertEqual(summary.playlists.count, 1, "无 URI 歌单按归一化名合并（变音/大小写不敏感）")
        XCTAssertEqual(summary.playlists.first?.tracks.first?.name, "T2")
    }

    func testAggregateKeepsBadFileIssueWithoutDroppingOtherFiles() {
        let good = """
        {"playlists": [{"name": "Fine", "uri": "spotify:playlist:ok", "items": [
          {"track": {"trackName": "T", "artistName": "A", "trackUri": "spotify:track:t"}}
        ]}]}
        """
        let summary = SpotifyDataParser.aggregate([
            (name: "Broken.json", data: Data("{oops".utf8)),
            (name: "Good.json", data: Data(good.utf8)),
        ])
        XCTAssertEqual(summary.playlists.count, 1, "坏文件不能中断整批导入")
        XCTAssertEqual(summary.fileCount, 2)
        XCTAssertTrue(summary.issues.contains { $0.contains("Broken.json") })
    }

    // MARK: - URI 工具

    func testWebURLConversion() throws {
        XCTAssertEqual(
            SpotifyEntityURI.webURL(from: "spotify:artist:4tZwfgrHOu3BEsCJowFmTX")?.absoluteString,
            "https://open.spotify.com/artist/4tZwfgrHOu3BEsCJowFmTX"
        )
        XCTAssertNil(SpotifyEntityURI.webURL(from: "https://example.com"))
        XCTAssertNil(SpotifyEntityURI.webURL(from: "spotify:artist"))
    }

    func testMatchKeyFallbackForURIlessTrack() {
        let track = SpotifyImportedTrack(uri: "", name: "Don't Stop", artistName: "AC/DC", albumName: "")
        let again = SpotifyImportedTrack(uri: "", name: "dont Stop", artistName: "ac dc", albumName: "")
        XCTAssertEqual(track.matchKey, again.matchKey, "无 URI 的条目用归一化键，标点/大小写不敏感")
        let withURI = SpotifyImportedTrack(uri: "spotify:track:z", name: "Don't Stop", artistName: "AC/DC", albumName: "")
        XCTAssertEqual(withURI.matchKey, "spotify:track:z")
    }
}
