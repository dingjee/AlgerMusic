import Foundation

/// The on-device recordings available to Mini's offline playback queue.
public enum LocalMusicLibrary {
    public struct Snapshot: Sendable {
        public let owned: [URL]
        public let shared: [SharedMusicFile]
    }

    static let availabilityKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
    ]

    public static func scan(documentsDirectory: URL?, sharedFolders: [SharedMusicFolder]) -> Snapshot {
        let owned = documentsDirectory.map(scanDocuments) ?? []
        var seen = Set(owned.map { $0.resolvingSymlinksInPath().path })
        var shared: [SharedMusicFile] = []
        for folder in sharedFolders {
            if Task.isCancelled { break }
            guard let snapshot = try? folder.scan() else { continue }
            for file in snapshot.files where file.isAvailableLocally {
                if seen.insert(file.scannedPath).inserted {
                    shared.append(file)
                }
            }
        }
        return Snapshot(owned: owned, shared: shared)
    }

    private static func scanDocuments(_ directory: URL) -> [URL] {
        guard let entries = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: Array(availabilityKeys), options: [.skipsHiddenFiles]
        ) else { return [] }

        var songs: [URL] = []
        for case let url as URL in entries {
            if Task.isCancelled { break }
            guard SharedMusicSnapshot.audioExtensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: availabilityKeys),
                  isAvailableLocally(values) else { continue }
            songs.append(url.standardizedFileURL)
        }
        return songs.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func isAvailableLocally(_ values: URLResourceValues) -> Bool {
        guard values.isRegularFile == true, values.isSymbolicLink != true else { return false }
        if values.isUbiquitousItem == true {
            let status = values.ubiquitousItemDownloadingStatus
            guard status == .current || status == .downloaded else { return false }
        }
        // A non-materialized file provider entry can have a logical size but no allocated bytes.
        return (values.fileAllocatedSize ?? 0) > 0
    }
}
