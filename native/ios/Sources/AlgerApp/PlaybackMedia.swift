import AlgerKit
import AVFoundation
import CryptoKit
import Foundation
import UIKit

struct PlaybackMedia: Codable, Equatable {
    var cover: Data?
    var lyrics: PlaybackLyrics?
    var coverChecked = false
    var lyricsChecked = false
    var matchedSongID: Int64?
    var localArtist: String?
}

@MainActor
final class PlaybackMediaCache {
    private let network: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()

    func load(
        _ track: PlayerController.QueueItem,
        localURL: URL?,
        service: BridgeService?,
        publish: (PlaybackMedia) -> Void
    ) async {
        let song = track.song
        let key: String
        switch track {
        case _ where song.id > 0: key = "netease-\(song.id)"
        case .local(_, let url):
            if let root = url.pathComponents.firstIndex(of: "Documents") {
                key = "documents/" + url.pathComponents.dropFirst(root + 1).joined(separator: "/")
            } else {
                key = url.path
            }
        default: key = track.localID ?? song.name
        }
        let file = cacheFile(key: key)
        var media = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(PlaybackMedia.self, from: $0) } ?? PlaybackMedia()
        let cached = media
        publish(media)
        var localArtist = media.localArtist ?? song.artistText
        if let localURL {
            let sidecar = localURL.deletingPathExtension().appendingPathExtension("lrc")
            if media.lyrics == nil,
               let size = try? sidecar.resourceValues(forKeys: [.fileSizeKey, .fileAllocatedSizeKey]),
               let fileSize = size.fileSize, (1...512_000).contains(fileSize), (size.fileAllocatedSize ?? 0) > 0,
               let lrc = try? String(contentsOf: sidecar, encoding: .utf8) {
                let parsed = PlaybackLyrics.parse(lrc: lrc)
                if !parsed.isEmpty { media.lyrics = parsed; media.lyricsChecked = true }
            }
            if media.cover == nil || (song.id == 0 && localArtist.isEmpty) {
                let asset = AVURLAsset(url: localURL, options: [AVURLAssetAllowsCellularAccessKey: false])
                if let tags = try? await asset.load(.commonMetadata) {
                    if media.cover == nil, let item = tags.first(where: { $0.commonKey == .commonKeyArtwork }),
                       let data = try? await item.load(.dataValue), UIImage(data: data) != nil {
                        media.cover = data
                        media.coverChecked = true
                    }
                    if localArtist.isEmpty, let item = tags.first(where: { $0.commonKey == .commonKeyArtist }) {
                        localArtist = (try? await item.load(.stringValue)) ?? ""
                        if !localArtist.isEmpty { media.localArtist = localArtist }
                    }
                }
            }
        }
        guard !Task.isCancelled else { return }
        if media != cached {
            save(media, to: file)
            publish(media)
        }
        guard let service, !media.coverChecked || !media.lyricsChecked else { return }
        let id: Int64
        var coverURL = song.album.picUrl
        if song.id > 0 {
            id = song.id
        } else if let matched = media.matchedSongID {
            id = matched
        } else {
            guard !localArtist.isEmpty else { return }
            guard let response = try? await service.searchSongs(keywords: "\(song.name) \(localArtist)", limit: 8),
                  !Task.isCancelled else { return }
            let match = response.songs.first { candidate in
                candidate.name.compare(song.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                    && candidate.artists.contains { localArtist.localizedCaseInsensitiveContains($0.name) }
            }
            guard let match else { return }
            id = match.id
            coverURL = match.album.picUrl
            media.matchedSongID = id
        }
        if !media.lyricsChecked,
           let response = try? await service.callDictionary("net.lyric", params: ["id": id]), !Task.isCancelled {
            media.lyrics = PlaybackLyrics.parse(netLyricResponse: response)
            media.lyricsChecked = true
            save(media, to: file)
            publish(media)
        }
        guard !Task.isCancelled, !media.coverChecked else { return }
        if coverURL.isEmpty {
            guard let response = try? await service.callDictionary("net.songDetails", params: ["ids": [id]]),
                  !Task.isCancelled else { return }
            coverURL = (response["songs"] as? [Any])?.compactMap(RemoteSong.parse).first?.album.picUrl ?? ""
        }
        if !coverURL.isEmpty {
            guard let url = URL(string: coverURL), ["https", "http"].contains(url.scheme ?? ""),
                  let (data, response) = try? await network.data(from: url),
                  let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
                  data.count < 5_000_000, UIImage(data: data) != nil, !Task.isCancelled else { return }
            media.cover = data
        }
        media.coverChecked = true
        save(media, to: file)
        publish(media)
    }

    private func cacheFile(key: String) -> URL? {
        guard let root = try? ContainerPaths.applicationSupport() else { return nil }
        let directory = root.appendingPathComponent("PlaybackMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(name).json")
    }

    private func save(_ media: PlaybackMedia, to file: URL?) {
        guard let file, let data = try? JSONEncoder().encode(media) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

@MainActor
struct CellularPreview {
    private let maximumBytes = 640 * 1024

    func lookupFallback(songID: Int64, count: (UInt64) -> Void) async throws -> URL {
        var query = URLComponents()
        query.scheme = "https"
        query.host = "music-api.gdstudio.xyz"
        query.path = "/api.php"
        query.queryItems = [
            URLQueryItem(name: "types", value: "url"),
            URLQueryItem(name: "source", value: "netease"),
            URLQueryItem(name: "id", value: String(songID)),
            URLQueryItem(name: "br", value: "128"),
        ]
        guard let endpoint = query.url else { throw unavailable }
        let data = try await receive(URLRequest(url: endpoint), limit: 64 * 1024, isAudio: false, count: count)
        let reply = try JSONDecoder().decode(PreviewResponse.self, from: data)
        guard (1...160).contains(reply.br), let url = reply.url, ["http", "https"].contains(url.scheme ?? "") else {
            throw unavailable
        }
        return url
    }

    func load(from url: URL, count: (UInt64) -> Void) async throws -> URL {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(maximumBytes - 1)", forHTTPHeaderField: "Range")
        let payload = try await receive(request, limit: maximumBytes, isAudio: true, count: count)
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = caches.appendingPathComponent("MiniPreviews", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(UUID().uuidString).mp3")
        try payload.write(to: file, options: .atomic)
        return file
    }

    private struct PreviewResponse: Decodable {
        let url: URL?
        let br: Int
    }

    private var unavailable: FFIClientError {
        .bridge(code: "PreviewUnavailable", message: "音源没有可用的标准音质试听")
    }

    private func receive(_ request: URLRequest, limit: Int, isAudio: Bool, count: (UInt64) -> Void) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = request
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request)
        defer { count(UInt64(max(0, bytes.task.countOfBytesReceived))) }
        guard let http = response as? HTTPURLResponse else { throw unavailable }
        let length = response.expectedContentLength
        if isAudio {
            guard (1...Int64(limit)).contains(length),
                  http.statusCode == 200 || (http.statusCode == 206 && http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes 0-") == true)
            else { throw unavailable }
        } else {
            guard http.statusCode == 200, length <= Int64(limit) else { throw unavailable }
        }
        var payload = Data()
        for try await byte in bytes {
            guard payload.count < limit else { throw unavailable }
            payload.append(byte)
        }
        guard !payload.isEmpty else { throw unavailable }
        return payload
    }
}
