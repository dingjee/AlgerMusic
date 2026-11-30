import Foundation

/// A folder that the user chose in the system document picker.
public struct SharedMusicFolder: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    private let bookmark: Data

    public init(selectedURL: URL) throws {
        guard selectedURL.startAccessingSecurityScopedResource() else {
            throw SharedMusicError.accessDenied
        }
        defer { selectedURL.stopAccessingSecurityScopedResource() }
        guard try selectedURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw SharedMusicError.invalidPath
        }
        id = UUID()
        name = selectedURL.lastPathComponent
        bookmark = try Self.makeBookmark(for: selectedURL)
    }

    private init(id: UUID, name: String, bookmark: Data) {
        self.id = id
        self.name = name
        self.bookmark = bookmark
    }

    private static func makeBookmark(for url: URL) throws -> Data {
        #if os(macOS)
        return try url.bookmarkData(options: .withSecurityScope)
        #else
        return try url.bookmarkData()
        #endif
    }

    private func resolve() throws -> (url: URL, stale: Bool) {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let url = try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    public func pointsToSameFolder(as other: SharedMusicFolder) -> Bool {
        if bookmark == other.bookmark { return true }
        guard let lhs = try? resolve().url, let rhs = try? other.resolve().url else { return false }
        return lhs.standardizedFileURL == rhs.standardizedFileURL
    }

    public func scan() throws -> SharedMusicSnapshot {
        let resolved = try resolve()
        let access = try SharedMusicAccess(root: resolved.url)
        let refreshed = try resolved.stale ? Self.makeBookmark(for: access.url) : nil
        let folder = refreshed.map {
            Self(id: id, name: access.url.lastPathComponent, bookmark: $0)
        } ?? self
        return try access.coordinatedRead { root in
            try SharedMusicSnapshot.scan(root: root, folder: folder)
        }
    }

    public func rename(_ file: SharedMusicFile, to proposedName: String) throws {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validComponent(name) else { throw SharedMusicError.invalidName }
        let ext = (file.filename as NSString).pathExtension
        let directory = Array(file.components.dropLast())
        try relocate(file, to: directory + ["\(name).\(ext)"])
    }

    public func move(_ file: SharedMusicFile, to directory: [String]) throws {
        try relocate(file, to: directory + [file.filename])
    }

    public func delete(_ file: SharedMusicFile) throws {
        let access = try access(to: file)
        var coordinationError: NSError?
        var operationError: Error?
        NSFileCoordinator().coordinate(writingItemAt: access.url, options: .forDeleting, error: &coordinationError) { url in
            do {
                try access.validate(url, directory: false)
                try FileManager.default.removeItem(at: url)
            } catch {
                operationError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let operationError { throw operationError }
    }

    private func relocate(_ file: SharedMusicFile, to components: [String]) throws {
        guard file.components != components else { return }
        let access = try access(to: file)
        let parent = try access.checkedURL(for: Array(components.dropLast()), directory: true)
        guard let filename = components.last, Self.validComponent(filename) else {
            throw SharedMusicError.invalidPath
        }
        let destination = parent.appendingPathComponent(filename)
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var operationError: Error?
        coordinator.coordinate(
            writingItemAt: access.url, options: .forMoving,
            writingItemAt: destination, options: [], error: &coordinationError
        ) { source, target in
            do {
                try access.validate(source, directory: false)
                try access.validate(target.deletingLastPathComponent(), directory: true)
                // Never overwrite another file, including a symlink or a provider placeholder.
                try FileManager.default.moveItem(at: source, to: target)
                coordinator.item(at: source, didMoveTo: target)
            } catch {
                operationError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let operationError { throw operationError }
    }

    fileprivate func access(to file: SharedMusicFile) throws -> SharedMusicAccess {
        guard file.folder.id == id else { throw SharedMusicError.invalidPath }
        return try SharedMusicAccess(root: resolve().url, components: file.components)
    }

    fileprivate static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.contains("/") && !component.contains("\0")
    }
}

public struct SharedMusicFile: Identifiable, Equatable, Sendable {
    public let folder: SharedMusicFolder
    public let components: [String]
    let scannedPath: String
    let isAvailableLocally: Bool

    public var id: String { "\(folder.id.uuidString)/\(components.joined(separator: "/"))" }
    public var filename: String { components.last ?? "" }
    public var title: String { (filename as NSString).deletingPathExtension }
    public var directory: [String] { Array(components.dropLast()) }

    public func playbackAccess(localOnly: Bool = false) throws -> SharedMusicAccess {
        let access = try folder.access(to: self)
        if localOnly {
            let values = try access.url.resourceValues(forKeys: LocalMusicLibrary.availabilityKeys)
            guard LocalMusicLibrary.isAvailableLocally(values) else { throw SharedMusicError.notDownloaded }
        }
        return access
    }
}

public struct SharedMusicSnapshot: Sendable {
    public let folder: SharedMusicFolder
    public let files: [SharedMusicFile]
    public let directories: [[String]]

    static let audioExtensions: Set<String> = [
        "mp3", "flac", "m4a", "aac", "wav", "aiff", "aif", "caf", "alac",
    ]

    static func scan(root: URL, folder: SharedMusicFolder) throws -> Self {
        let keys = LocalMusicLibrary.availabilityKeys.union([.isDirectoryKey])
        let rootCount = root.standardizedFileURL.pathComponents.count
        var readError: Error?
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
            errorHandler: { _, error in readError = error; return false }
        ) else { throw SharedMusicError.accessDenied }

        var files: [SharedMusicFile] = []
        var directories: [[String]] = [[]]
        for case let url as URL in entries {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                entries.skipDescendants()
                continue
            }
            let components = Array(url.standardizedFileURL.pathComponents.dropFirst(rootCount))
            if values.isDirectory == true {
                directories.append(components)
            } else if values.isRegularFile == true, audioExtensions.contains(url.pathExtension.lowercased()) {
                files.append(SharedMusicFile(
                    folder: folder,
                    components: components,
                    scannedPath: url.resolvingSymlinksInPath().path,
                    isAvailableLocally: LocalMusicLibrary.isAvailableLocally(values)
                ))
            }
        }
        if let readError { throw readError }
        func ordered(_ a: [String], _ b: [String]) -> Bool {
            a.joined(separator: "/").localizedStandardCompare(b.joined(separator: "/")) == .orderedAscending
        }
        return Self(folder: folder, files: files.sorted { ordered($0.components, $1.components) },
                    directories: directories.sorted(by: ordered))
    }
}

/// Keeps the folder authorized for the lifetime of a scan or AVPlayer item.
public final class SharedMusicAccess {
    private let root: URL
    private var isAccessing = false
    public private(set) var url: URL

    fileprivate init(root: URL, components: [String] = []) throws {
        self.root = root
        self.url = root
        guard root.startAccessingSecurityScopedResource() else { throw SharedMusicError.accessDenied }
        do {
            url = try checkedURL(for: components, directory: components.isEmpty)
            isAccessing = true
        } catch {
            root.stopAccessingSecurityScopedResource()
            throw error
        }
    }

    deinit {
        if isAccessing { root.stopAccessingSecurityScopedResource() }
    }

    fileprivate func checkedURL(for components: [String], directory: Bool) throws -> URL {
        guard components.allSatisfy(SharedMusicFolder.validComponent) else { throw SharedMusicError.invalidPath }
        let candidate = components.reduce(root) { $0.appendingPathComponent($1) }
        try validate(candidate, directory: directory)
        return candidate
    }

    fileprivate func validate(_ candidate: URL, directory: Bool) throws {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let original = candidate.standardizedFileURL.pathComponents
        let rootPath = root.standardizedFileURL.pathComponents
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard original.starts(with: rootPath),
              resolved == base + original.dropFirst(rootPath.count) else { throw SharedMusicError.invalidPath }
        let values = try candidate.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true,
              directory ? values.isDirectory == true : values.isRegularFile == true else {
            throw SharedMusicError.invalidPath
        }
    }

    fileprivate func coordinatedRead<T>(_ read: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { url in
            result = Result { try read(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw SharedMusicError.accessDenied }
        return try result.get()
    }
}

private enum SharedMusicError: LocalizedError {
    case accessDenied, invalidPath, invalidName, notDownloaded

    var errorDescription: String? {
        switch self {
        case .accessDenied: return "Allow access to this folder again in Files."
        case .invalidPath: return "The file or folder is no longer available at this location."
        case .invalidName: return "Enter a valid file name."
        case .notDownloaded: return "此曲目尚未保存在本机。"
        }
    }
}
