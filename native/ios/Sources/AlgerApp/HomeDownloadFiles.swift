import AlgerKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

@MainActor
final class HomeDownloadFiles {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = false
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration)
    }()

    private nonisolated static let formats = ["mp3", "flac", "m4a", "aac", "wav", "aif", "aiff", "caf", "alac"]

    nonisolated static func track(for file: URL, in downloads: URL) -> RemoteSong? {
        let folder = file.deletingLastPathComponent()
        if folder.standardizedFileURL.path == downloads.standardizedFileURL.path {
            let name = file.deletingPathExtension().lastPathComponent
            guard name.last == "]", let bracket = name.lastIndex(of: "["),
                  let id = Int64(name[name.index(after: bracket)..<name.index(before: name.endIndex)]),
                  let (song, filename) = flatTrack(id: id), filename == file.lastPathComponent else { return nil }
            return song
        }
        guard folder.deletingLastPathComponent().standardizedFileURL.path == legacyRoot(in: downloads).path,
              let data = try? Data(contentsOf: folder.appendingPathComponent(".track.json")),
              let payload = try? JSONSerialization.jsonObject(with: data),
              let song = RemoteSong.parse(payload), folder.lastPathComponent == String(song.id) else { return nil }
        return song
    }

    func existingURL(for song: RemoteSong, in downloads: URL) -> URL? {
        if let (_, filename) = Self.flatTrack(id: song.id) {
            let file = downloads.appendingPathComponent(filename)
            if Self.isAvailable(file) { return file }
        }
        let legacy = Self.legacyRoot(in: downloads).appendingPathComponent(String(song.id), isDirectory: true)
        let files = try? FileManager.default.contentsOfDirectory(
            at: legacy, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        return files?.first(where: Self.isAvailable)
    }

    func download(
        _ song: RemoteSong,
        candidates: [ResolvedAudio],
        in downloads: URL,
        verifyNetwork: () throws -> Void
    ) async throws {
        var transportError: Error?
        for candidate in candidates.prefix(5) {
            guard let url = URL(string: candidate.url), ["https", "http"].contains(url.scheme ?? ""),
                  Self.formats.contains(candidate.format) || candidate.format.isEmpty else { continue }
            try verifyNetwork()
            let response: (URL, URLResponse)
            do {
                response = try await session.download(from: url)
            } catch {
                try verifyNetwork()
                transportError = error
                continue
            }
            let (temporaryFile, reply) = response
            defer { try? FileManager.default.removeItem(at: temporaryFile) }
            guard (reply as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let extensions = [candidate.format, reply.suggestedFilename.map {
                URL(fileURLWithPath: $0).pathExtension.lowercased()
            }, reply.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension }]
            guard let ext = extensions.compactMap({ $0 }).first(where: Self.formats.contains) else { continue }
            let audio = temporaryFile.appendingPathExtension(ext)
            try FileManager.default.moveItem(at: temporaryFile, to: audio)
            defer { try? FileManager.default.removeItem(at: audio) }
            guard await Self.isCompleteAudio(audio, songDuration: song.durationSeconds) else { continue }
            try verifyNetwork()
            try save(audio, song: song, in: downloads)
            return
        }
        throw transportError ?? HomeDownloadError.invalidAudio
    }

    private nonisolated static func legacyRoot(in downloads: URL) -> URL {
        downloads.standardizedFileURL.appendingPathComponent("From iPad", isDirectory: true)
    }

    private nonisolated static func metadataURL(id: Int64) throws -> URL {
        try ContainerPaths.applicationSupport()
            .appendingPathComponent("ReceivedTracks", isDirectory: true)
            .appendingPathComponent("\(id).json")
    }

    private nonisolated static func flatTrack(id: Int64) -> (RemoteSong, String)? {
        guard let file = try? metadataURL(id: id),
              let data = try? Data(contentsOf: file),
              let metadata = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let song = RemoteSong.parse(metadata["song"]), song.id == id,
              let filename = metadata["filename"] as? String, !filename.isEmpty,
              !filename.contains("/"), !filename.contains(":"), Self.formats.contains(
                URL(fileURLWithPath: filename).pathExtension.lowercased()
              ) else { return nil }
        return (song, filename)
    }

    private static func isAvailable(_ file: URL) -> Bool {
        guard formats.contains(file.pathExtension.lowercased()),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true && (values.fileSize ?? 0) > 0
    }

    private func save(_ temporary: URL, song: RemoteSong, in downloads: URL) throws {
        let manager = FileManager.default
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let name = song.name.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        let title = name.isEmpty ? String(song.id) : String(decoding: name.utf8.prefix(150), as: UTF8.self)
        let metadata = try Self.metadataURL(id: song.id)
        try manager.createDirectory(at: metadata.deletingLastPathComponent(), withIntermediateDirectories: true)
        var number = 1
        while true {
            let suffix = number == 1 ? "" : " (\(number))"
            let final = downloads.appendingPathComponent("\(title)\(suffix) [\(song.id)]")
                .appendingPathExtension(temporary.pathExtension)
            if !manager.fileExists(atPath: final.path) {
                let data = try JSONSerialization.data(withJSONObject: [
                    "song": song.bridgePayload, "filename": final.lastPathComponent,
                ])
                try data.write(to: metadata, options: .atomic)
                do {
                    try manager.moveItem(at: temporary, to: final)
                    return
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // Files added from the Files app can race with the download.
                }
            }
            number += 1
        }
    }

    static func isCompleteAudio(_ file: URL, songDuration: Double) async -> Bool {
        let asset = AVURLAsset(url: file, options: [AVURLAssetAllowsCellularAccessKey: false])
        guard (try? await asset.load(.isPlayable)) == true,
              let audio = try? await asset.loadTracks(withMediaType: .audio), !audio.isEmpty,
              let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0
        else { return false }
        let tolerance = min(15, max(1.5, songDuration / 10))
        return songDuration <= 0 || (duration.seconds >= songDuration / 2 &&
            abs(duration.seconds - songDuration) <= tolerance)
    }
}
