import Foundation

#if canImport(AVFoundation)
import AVFoundation
#endif

/// 导入成功的一条记录（**文件确实就位后**才产生）。
public struct LocalImportedFile: Equatable {
    /// 落位后的文件（容器内；**稳定引用**）。
    public var url: URL
    /// 展示用歌名。
    public var name: String
    /// 展示用艺人。
    public var artist: String
    /// 展示用专辑（空 = 未知）。
    public var album: String
    /// 文件大小（字节）。
    public var fileSize: Int64
    /// 来源文件名（选取器里的名字）。
    public var sourceName: String
    /// 是否复制进曲库（false = 原本就在曲库里，没复制也没改名）。
    public var isCopied: Bool

    public init(
        url: URL,
        name: String,
        artist: String,
        album: String,
        fileSize: Int64,
        sourceName: String,
        isCopied: Bool
    ) {
        self.url = url
        self.name = name
        self.artist = artist
        self.album = album
        self.fileSize = fileSize
        self.sourceName = sourceName
        self.isCopied = isCopied
    }
}

/// 导入失败的一条记录（原因可读）。
public struct LocalImportFailure: Equatable {
    public var sourceName: String
    public var reason: String

    public init(sourceName: String, reason: String) {
        self.sourceName = sourceName
        self.reason = reason
    }
}

/// 一批导入的结果（成功 / 失败分开；**不把半截结果报成成功**）。
public struct LocalImportSummary: Equatable {
    public var imported: [LocalImportedFile]
    public var failures: [LocalImportFailure]

    public init(imported: [LocalImportedFile] = [], failures: [LocalImportFailure] = []) {
        self.imported = imported
        self.failures = failures
    }

    /// 全部成功（一个都没失败）。
    public var isSuccess: Bool { failures.isEmpty }
    public var importedCount: Int { imported.count }
    public var failureCount: Int { failures.count }

    /// 一句话总结（给提示条用）。
    public var summaryText: String {
        if isSuccess {
            return importedCount == 0 ? "No files were imported" : "Imported \(importedCount) file(s)"
        }
        if importedCount == 0 {
            return "Import failed: \(failures.first?.reason ?? "unknown reason")"
        }
        return "Imported \(importedCount), failed \(failureCount): \(failures.first?.reason ?? "unknown reason")"
    }
}

/// 导入失败的原因（可读）。
public enum LocalImportError: LocalizedError, Equatable {
    /// 不是音频文件。
    case unsupportedType(String)
    /// 源文件读不到。
    case unreadableSource(String)
    /// 复制 / 落位失败。
    case copyFailed(String)
    /// 落位后校验不通过（文件不完整）。
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedType(let name): return "Unsupported file type: \(name)"
        case .unreadableSource(let name): return "Could not read file: \(name)"
        case .copyFailed(let message): return "Import failed: \(message)"
        case .verificationFailed(let message): return "Import verification failed: \(message)"
        }
    }
}

/// 音频导入器：把系统选取器挑中的文件 **复制** 进本机曲库目录。
///
/// 三条纪律（阶段 3 本地管理）：
/// 1. **重名安全**：目标名按 Rust 下载约定 `艺人 - 歌名.ext` 生成；冲突时
///    追加 ` (1)`、` (2)`（与 `alger-core::download::unique_path` 同语义）——
///    **旧下载文件一律保留，不覆盖、不改名**；
/// 2. **不中途误报成功**：先复制到同目录临时文件 → 校验大小 → 再原子改名
///    落位；任一步失败都清掉临时文件并报失败，**成功只在文件确实就位后返回**；
/// 3. **稳定引用**：落位文件在 App 容器内（`Documents/Downloads/`），
///    之后不再依赖原始选取位置或临时授权。
public struct LocalFileImporter {
    /// 曲库目录（`Documents/Downloads/`）。
    public let libraryDirectory: URL

    public init(libraryDirectory: URL) {
        self.libraryDirectory = libraryDirectory
    }

    /// 导入单个文件。
    ///
    /// - Parameters:
    ///   - source: 源文件（系统选取器给出的地址）。
    ///   - name: 歌名覆盖（默认取元数据 / 文件名）。
    ///   - artist: 艺人覆盖（默认取元数据 / 文件名）。
    ///   - album: 专辑覆盖（默认取音频标签里的专辑）。
    /// - Throws: `LocalImportError`（失败时 **不会** 留下半截文件）。
    public func importFile(
        at source: URL,
        name: String? = nil,
        artist: String? = nil,
        album: String? = nil
    ) async throws -> LocalImportedFile {
        let sourceName = source.lastPathComponent
        let fileExtension = source.pathExtension.lowercased()
        guard LocalLibraryStore.audioExtensions.contains(fileExtension) else {
            throw LocalImportError.unsupportedType(sourceName)
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw LocalImportError.unreadableSource(sourceName)
        }
        let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile ?? false else {
            throw LocalImportError.unreadableSource(sourceName)
        }
        let sourceSize = Int64(values?.fileSize ?? 0)

        // 已经在曲库里 → **不复制、不改名**，直接引用（保留旧下载文件）。
        if isInsideLibrary(source) {
            let stem = source.deletingPathExtension().lastPathComponent
            let parsed = LocalLibraryStore.parseFilename(stem)
            let resolvedAlbum = album ?? ""
            let displayName = name ?? parsed.name
            let displayArtist = artist ?? parsed.artist
            return LocalImportedFile(
                url: source,
                name: displayName.isEmpty ? stem : displayName,
                artist: displayArtist,
                album: resolvedAlbum,
                fileSize: sourceSize,
                sourceName: sourceName,
                isCopied: false
            )
        }

        // 元数据（尽力而为；读不到就用文件名约定）。
        let metadata = await Self.readMetadata(at: source)
        let stem = source.deletingPathExtension().lastPathComponent
        let parsed = LocalLibraryStore.parseFilename(stem)
        let resolvedName = Self.firstNonEmpty([name, metadata.title, parsed.name, stem])
        let resolvedArtist = Self.firstNonEmpty([artist, metadata.artist, parsed.artist])
        let resolvedAlbum = Self.firstNonEmpty([album, metadata.album])

        // 目标目录：曲库根目录（**平铺导入**，不按专辑建子目录 ——
        // 目录结构留给用户自己整理，曲库扫描时按第一层子目录识别专辑）。
        let targetDirectory = libraryDirectory
        let filename = Self.filename(artist: resolvedArtist, name: resolvedName, ext: fileExtension)

        do {
            try FileManager.default.createDirectory(
                at: targetDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            throw LocalImportError.copyFailed(error.localizedDescription)
        }

        // 复制 → 校验 → 原子落位（**成功只在落位之后**）。
        let destination = try Self.copyVerified(
            from: source,
            into: targetDirectory,
            filename: filename,
            expectedSize: sourceSize
        )
        return LocalImportedFile(
            url: destination,
            name: resolvedName,
            artist: resolvedArtist,
            album: resolvedAlbum,
            fileSize: sourceSize,
            sourceName: sourceName,
            isCopied: true
        )
    }

    /// 批量导入（逐个文件单独成败，**不会把失败报成成功**）。
    public func importFiles(_ sources: [URL]) async -> LocalImportSummary {
        var imported: [LocalImportedFile] = []
        var failures: [LocalImportFailure] = []
        for source in sources {
            // 系统选取器给的地址需要临时授权才能读。
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                imported.append(try await importFile(at: source))
            } catch {
                failures.append(LocalImportFailure(
                    sourceName: source.lastPathComponent,
                    reason: (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                ))
            }
        }
        return LocalImportSummary(imported: imported, failures: failures)
    }

    // MARK: - 内部

    /// 复制到临时文件 → 校验大小 → 原子改名落位。
    ///
    /// - 任何一步失败都会清掉临时文件并抛错，**不会**留下半截文件。
    private static func copyVerified(
        from source: URL,
        into directory: URL,
        filename: String,
        expectedSize: Int64
    ) throws -> URL {
        let temp = directory.appendingPathComponent(
            ".\(filename).\(UUID().uuidString).import"
        )
        defer { try? FileManager.default.removeItem(at: temp) }

        do {
            try FileManager.default.copyItem(at: source, to: temp)
        } catch {
            throw LocalImportError.copyFailed(error.localizedDescription)
        }

        // 校验：临时文件必须存在且大小与源一致（大小已知时）。
        guard FileManager.default.fileExists(atPath: temp.path) else {
            throw LocalImportError.verificationFailed("The copy did not finish")
        }
        if expectedSize > 0 {
            let copiedSize = Int64(
                (try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            )
            guard copiedSize == expectedSize else {
                throw LocalImportError.verificationFailed("File size mismatch")
            }
        }

        // 落位：同目录改名 = 原子操作；期间被别人占名则换下一个名字。
        for _ in 0..<8 {
            let destination = uniquePath(in: directory, filename: filename)
            guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
            do {
                try FileManager.default.moveItem(at: temp, to: destination)
            } catch {
                throw LocalImportError.copyFailed(error.localizedDescription)
            }
            guard FileManager.default.fileExists(atPath: destination.path) else {
                throw LocalImportError.verificationFailed("The file is unusable after it was moved into place")
            }
            return destination
        }
        throw LocalImportError.copyFailed("The destination filename kept conflicting")
    }

    /// 唯一文件名（与 Rust `unique_path` 同语义：`名字 (1).ext`）。
    nonisolated public static func uniquePath(in directory: URL, filename: String) -> URL {
        let candidate = directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let (stem, ext) = splitFilename(filename)
        for n in 1..<1000 {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let path = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: path.path) { return path }
        }
        return candidate
    }

    /// 目标文件名：`艺人 - 歌名.ext`（与 Rust 下载命名一致，便于曲库解析）。
    nonisolated public static func filename(artist: String, name: String, ext: String) -> String {
        let base = artist.isEmpty ? name : "\(artist) - \(name)"
        let stem = sanitize(base)
        let safeStem = stem.isEmpty ? "unknown" : stem
        return ext.isEmpty ? safeStem : "\(safeStem).\(ext)"
    }

    /// 文件名净化（与 Rust `sanitize_filename` 同语义）。
    nonisolated public static func sanitize(_ name: String) -> String {
        let cleaned = String(name.map { character -> Character in
            switch character {
            case "/", "\\", ":", "*", "?", "\"", "<", ">", "|", "\0":
                return "_"
            default:
                return character
            }
        })
        let trimmed = cleaned.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return trimmed
    }

    /// 拆分文件名（`a.b` → `("a", "b")`；无扩展名 → `("a", "")`）。
    nonisolated public static func splitFilename(_ filename: String) -> (stem: String, ext: String) {
        guard let dot = filename.lastIndex(of: "."), dot != filename.startIndex else {
            return (filename, "")
        }
        let stem = String(filename[..<dot])
        let ext = String(filename[filename.index(after: dot)...])
        return (stem, ext)
    }

    /// 源文件是否已经在曲库目录里（→ 不复制）。
    private func isInsideLibrary(_ url: URL) -> Bool {
        let library = libraryDirectory.standardizedFileURL.path
        let target = url.standardizedFileURL.path
        return target == library || target.hasPrefix(library.hasSuffix("/") ? library : library + "/")
    }

    /// 读取音频元数据（尽力而为；失败返回空）。
    private static func readMetadata(at url: URL) async -> SourceMetadata {
        #if canImport(AVFoundation)
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.commonMetadata) else {
            return SourceMetadata()
        }
        var title: String?
        var artist: String?
        var album: String?
        for item in items {
            guard let key = item.commonKey else { continue }
            let raw = (try? await item.load(.stringValue)) ?? ""
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch key {
            case .commonKeyTitle: title = title ?? value
            case .commonKeyArtist: artist = artist ?? value
            case .commonKeyAlbumName: album = album ?? value
            default: break
            }
        }
        return SourceMetadata(title: title, artist: artist, album: album)
        #else
        return SourceMetadata()
        #endif
    }

    /// 取第一个非空值（按候选顺序）。
    private static func firstNonEmpty(_ candidates: [String?]) -> String {
        for candidate in candidates {
            guard let candidate else { continue }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    /// 音频元数据（只取需要的三个字段）。
    private struct SourceMetadata {
        var title: String? = nil
        var artist: String? = nil
        var album: String? = nil
    }
}
