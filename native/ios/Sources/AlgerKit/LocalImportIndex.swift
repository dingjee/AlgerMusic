import Foundation

/// 导入记录：一次导入留下的 **展示元数据**（按稳定引用索引）。
///
/// **引用是媒体根相对路径**（`叶惠美/晴天.mp3`）：沙盒容器路径变了
/// （升级 / 恢复 / 换设备）导入元信息依然对得上（见 `LocalMediaReference`）。
public struct LocalImportRecord: Codable, Equatable {
    /// 稳定引用：**媒体根相对路径**。
    public var path: String
    /// 歌名。
    public var name: String
    /// 艺人。
    public var artist: String
    /// 专辑（空 = 未知）。
    public var album: String
    /// 导入时间。
    public var importedAt: Date
    /// 来源文件名（选取器里的名字）。
    public var sourceName: String

    public init(
        path: String,
        name: String,
        artist: String,
        album: String,
        importedAt: Date,
        sourceName: String
    ) {
        self.path = path
        self.name = name
        self.artist = artist
        self.album = album
        self.importedAt = importedAt
        self.sourceName = sourceName
    }
}

/// 导入记录存储：JSON 持久化（与歌单同目录，互不影响）。
///
/// 落盘位置：`Application Support/AlgerMusic/library/imports.json`。
public final class LocalImportIndex {
    /// 落盘文件。
    public let fileURL: URL
    /// 媒体根（相对引用的基准；`Documents/Downloads/`）。
    public let mediaRoot: URL
    /// 读盘问题（文件损坏等）。
    public private(set) var loadIssue: String?
    /// 最近一次保存失败原因。
    public private(set) var saveIssue: String?

    /// 记录表（键 = 媒体根相对引用）。
    private var records: [String: LocalImportRecord] = [:]
    private let now: () -> Date

    public init(
        fileURL: URL,
        root: URL,
        now: @escaping () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.mediaRoot = root
        self.now = now
    }

    /// 默认位置：`Application Support/AlgerMusic/library/imports.json`。
    public static func defaultFileURL() -> URL {
        let base = (try? ContainerPaths.applicationSupport())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("library", isDirectory: true)
            .appendingPathComponent("imports.json")
    }

    /// 全部记录（按导入时间倒序）。
    public var all: [LocalImportRecord] {
        records.values.sorted { $0.importedAt > $1.importedAt }
    }

    /// 某条记录（按相对引用）。
    public func record(path: String) -> LocalImportRecord? {
        records[Self.key(path)]
    }

    /// 读盘（文件损坏时备份并从空表继续；**顺带迁移旧数据的绝对路径**）。
    public func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            records = [:]
            loadIssue = nil
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(ImportFile.self, from: data)
            records = [:]
            var changed = false
            for record in envelope.records {
                guard let reference = mediaReference.normalizedStoredReference(record.path) else {
                    changed = true
                    continue
                }
                if reference != record.path {
                    changed = true
                    var migrated = record
                    migrated.path = reference
                    records[reference] = migrated
                } else {
                    records[reference] = record
                }
            }
            loadIssue = nil
            if changed { save() }
        } catch {
            let backup = backupCorruptedFile()
            records = [:]
            loadIssue = backup.map {
                "Failed to read the import index; the original file was backed up as \($0.lastPathComponent)"
            } ?? "Failed to read the import index: \(error.localizedDescription)"
        }
    }

    /// 写盘（原子写）。
    public func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = ImportFile(version: 1, records: all)
            try AtomicFileWriter.write(try encoder.encode(envelope), to: fileURL)
            saveIssue = nil
        } catch {
            saveIssue = "Failed to save the import index: \(error.localizedDescription)"
        }
    }

    /// 记一条导入（**先写记录、再落盘**；成功才返回 true）。
    ///
    /// `path` 是容器内的绝对路径 → 落盘时转成 **媒体根相对路径**；
    /// 文件不在媒体根内 → 不记录（相对引用无法表示）。
    @discardableResult
    public func record(
        path: String,
        name: String,
        artist: String,
        album: String,
        sourceName: String
    ) -> Bool {
        guard let reference = mediaReference.reference(for: URL(fileURLWithPath: path)) else {
            return false
        }
        let record = LocalImportRecord(
            path: reference,
            name: name,
            artist: artist,
            album: album,
            importedAt: now(),
            sourceName: sourceName
        )
        records[reference] = record
        save()
        return saveIssue == nil
    }

    /// 媒体根相对引用工具。
    private var mediaReference: LocalMediaReference {
        LocalMediaReference(root: mediaRoot)
    }

    /// 记录键（相对引用）。
    static func key(_ path: String) -> String {
        path
    }

    /// 损坏文件备份（返回备份路径；失败为 nil）。
    private func backupCorruptedFile() -> URL? {
        let dir = fileURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: now())
            .replacingOccurrences(of: ":", with: "-")
        let backup = dir.appendingPathComponent("\(fileURL.lastPathComponent).corrupt-\(stamp)")
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
            return backup
        } catch {
            return nil
        }
    }
}

/// 导入记录文件信封。
private struct ImportFile: Codable {
    var version: Int
    var records: [LocalImportRecord]
}
