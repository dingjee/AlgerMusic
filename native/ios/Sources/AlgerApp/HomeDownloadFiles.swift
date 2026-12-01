import AlgerKit
import AVFoundation
import Foundation

struct HomeDownloadedTrack: Equatable, Identifiable {
    let song: RemoteSong
    let file: URL

    var id: String { file.path }
}

@MainActor
final class HomeDownloadFiles {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = false
        configuration.allowsExpensiveNetworkAccess = false
        configuration.allowsConstrainedNetworkAccess = false
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }()

    private static let formats = ["mp3", "flac", "m4a", "aac", "wav", "aif", "aiff", "caf", "alac"]

    static func track(for file: URL) -> RemoteSong? {
        let folder = file.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().lastPathComponent == "From iPad",
              let data = try? Data(contentsOf: folder.appendingPathComponent(".track.json")),
              let payload = try? JSONSerialization.jsonObject(with: data),
              let song = RemoteSong.parse(payload), folder.lastPathComponent == String(song.id) else { return nil }
        return song
    }

    func contains(_ song: RemoteSong, in downloads: URL) -> Bool {
        let files = try? FileManager.default.contentsOfDirectory(
            at: folder(for: song, in: downloads),
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        return files?.contains { file in
            guard Self.formats.contains(file.pathExtension.lowercased()),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true && (values.fileSize ?? 0) > 0
        } ?? false
    }

    func download(
        _ song: RemoteSong,
        candidates: [ResolvedAudio],
        in downloads: URL,
        verifyNetwork: () async throws -> Void
    ) async throws {
        for candidate in candidates.prefix(5) {
            guard let url = URL(string: candidate.url), ["https", "http"].contains(url.scheme ?? ""),
                  Self.formats.contains(candidate.format) else { continue }
            try await verifyNetwork()
            let response: (URL, URLResponse)
            do {
                response = try await session.download(from: url)
            } catch {
                try Task.checkCancellation()
                continue
            }
            let (temporaryFile, reply) = response
            defer { try? FileManager.default.removeItem(at: temporaryFile) }
            guard (reply as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let audio = temporaryFile.appendingPathExtension(candidate.format)
            try FileManager.default.moveItem(at: temporaryFile, to: audio)
            defer { try? FileManager.default.removeItem(at: audio) }
            guard await Self.isCompleteAudio(audio, songDuration: song.durationSeconds) else { continue }
            try await verifyNetwork()
            try save(audio, song: song, in: downloads)
            return
        }
        throw HomeDownloadError.invalidAudio
    }

    private func folder(for song: RemoteSong, in downloads: URL) -> URL {
        downloads.appendingPathComponent("From iPad", isDirectory: true)
            .appendingPathComponent(String(song.id), isDirectory: true)
    }

    private func save(_ temporary: URL, song: RemoteSong, in downloads: URL) throws {
        let destination = folder(for: song, in: downloads)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let name = song.name.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        let title = name.isEmpty ? String(song.id) : String(decoding: name.utf8.prefix(160), as: UTF8.self)
        let final = destination.appendingPathComponent(title).appendingPathExtension(temporary.pathExtension)
        let metadata = try JSONSerialization.data(withJSONObject: song.bridgePayload)
        try metadata.write(to: destination.appendingPathComponent(".track.json"), options: .atomic)
        try FileManager.default.moveItem(at: temporary, to: final)
    }

    private static func isCompleteAudio(_ file: URL, songDuration: Double) async -> Bool {
        let asset = AVURLAsset(url: file, options: [AVURLAssetAllowsCellularAccessKey: false])
        guard let audio = try? await asset.loadTracks(withMediaType: .audio), !audio.isEmpty,
              let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0
        else { return false }
        let tolerance = min(15, max(1.5, songDuration / 10))
        return songDuration <= 0 || (duration.seconds >= songDuration / 2 &&
            abs(duration.seconds - songDuration) <= tolerance)
    }
}
