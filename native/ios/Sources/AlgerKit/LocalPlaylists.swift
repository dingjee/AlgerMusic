import Foundation

/// 曲目快照：文件被移走 / 删除后，歌单里仍能显示名字（引用不丢信息）。
public struct LocalTrackSnapshot: Codable, Equatable {
    /// 稳定引用（**媒体根相对路径**；持久化口径，见 `LocalMediaReference`）。
    public var id: String
    public var name: String
    public var artist: String
    public var album: String

    public init(id: String, name: String, artist: String, album: String = "") {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
    }

    /// 从本机曲目生成快照（**引用转成媒体根相对路径**）。
    public init(track: LocalTrack, reference: String) {
        self.init(
            id: reference,
            name: track.name,
            artist: track.artistText,
            album: track.album
        )
    }
}

/// 本机歌单（纯本地；**持久化**在
/// `Application Support/AlgerMusic/library/playlists.json`）。
///
/// 曲目引用是 **媒体根相对路径**（`叶惠美/晴天.mp3` 这样的相对引用）：
/// 沙盒容器路径变了（升级 / 恢复 / 换设备）也不会丢映射。
/// 文件真的不在了，条目降级为快照显示（见 `LocalPlaylistEntry`）。
public struct LocalPlaylist: Identifiable, Codable, Equatable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    /// 曲目引用（**媒体根相对路径**，保持加入顺序）。
    public var trackIDs: [String]
    /// 曲目快照（与 `trackIDs` 一一对应）。
    public var snapshots: [LocalTrackSnapshot]

    public init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date,
        updatedAt: Date,
        trackIDs: [String] = [],
        snapshots: [LocalTrackSnapshot] = []
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.trackIDs = trackIDs
        self.snapshots = snapshots
    }

    public var trackCount: Int { trackIDs.count }
}

/// 歌单里的一条曲目：文件在 → 用本机曲目；文件不在 → 用快照（标为缺失）。
public struct LocalPlaylistEntry: Identifiable, Equatable {
    public var id: String { snapshot.id }
    public var snapshot: LocalTrackSnapshot
    /// 对应的本机曲目（文件不在时为 nil）。
    public var track: LocalTrack?

    public init(snapshot: LocalTrackSnapshot, track: LocalTrack?) {
        self.snapshot = snapshot
        self.track = track
    }

    /// 文件已不在本机（引用失效，但信息还在）。
    public var isMissing: Bool { track == nil }
    public var name: String { track?.name ?? snapshot.name }
    public var artistText: String { track?.artistText ?? snapshot.artist }
}

/// 本机歌单存储：JSON 持久化 + 常见编辑（新建 / 改名 / 删除 / 加歌 / 删歌 / 排序）。
///
/// - **落盘位置**：`Application Support/AlgerMusic/library/playlists.json`
///   （App 内部数据，不进「文件」App；与下载 / 历史存储互不影响）；
/// - **每次编辑立即落盘**（原子写：临时文件 + 替换），重启后仍在；
/// - 文件损坏时 **备份原文件** 再从空表继续（界面能看到原因，不丢数据）。
@MainActor
public final class LocalPlaylistStore: ObservableObject {
    /// 读盘问题（文件损坏等）。
    @Published public private(set) var loadIssue: String?
    /// 最近一次保存失败原因。
    @Published public private(set) var saveIssue: String?

    /// 歌单（新的在前）。
    @Published public private(set) var playlists: [LocalPlaylist] = []

    /// 落盘文件。
    public let fileURL: URL
    /// 媒体根（相对引用的基准；`Documents/Downloads/`）。
    public let mediaRoot: URL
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

    /// 默认位置：`Application Support/AlgerMusic/library/playlists.json`。
    ///
    /// 容器取不到时退回临时目录（不影响启动）。
    public static func defaultFileURL() -> URL {
        let base = (try? ContainerPaths.applicationSupport())
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("library", isDirectory: true)
            .appendingPathComponent("playlists.json")
    }

    // MARK: - 读 / 写

    /// 读盘：恢复歌单；文件损坏时备份并从空表继续。
    ///
    /// **顺带迁移旧数据**：历史版本持久化的是绝对路径，读盘时转成
    /// 「媒体根相对路径」（转不了的条目丢弃），并立即回写。
    public func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            playlists = []
            loadIssue = nil
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(PlaylistFile.self, from: data)
            playlists = envelope.playlists.sorted { $0.updatedAt > $1.updatedAt }
            loadIssue = nil
            if migrateStoredReferences() {
                save()
            }
        } catch {
            let backup = backupCorruptedFile()
            playlists = []
            loadIssue = backup.map {
                "Failed to read local playlists; the original file was backed up as \($0.lastPathComponent)"
            } ?? "Failed to read local playlists: \(error.localizedDescription)"
        }
    }

    /// 写盘（原子写）。
    public func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = PlaylistFile(version: 1, playlists: playlists)
            try AtomicFileWriter.write(try encoder.encode(envelope), to: fileURL)
            saveIssue = nil
        } catch {
            saveIssue = "Failed to save local playlists: \(error.localizedDescription)"
        }
    }

    // MARK: - 查询

    /// 歌单（按 id）。
    public func playlist(id: UUID) -> LocalPlaylist? {
        playlists.first { $0.id == id }
    }

    /// 按名字查找歌单（同名取第一个；新建时用来提示「已存在」）。
    public func playlist(named name: String) -> LocalPlaylist? {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return playlists.first { $0.name == text }
    }

    /// 歌单条目（对照本机曲库解析引用）。
    public func entries(of playlist: LocalPlaylist, library: LocalLibraryStore) -> [LocalPlaylistEntry] {
        playlist.trackIDs.enumerated().map { index, id in
            let snapshot = playlist.snapshots.indices.contains(index)
                ? playlist.snapshots[index]
                : LocalTrackSnapshot(id: id, name: "", artist: "")
            // 引用是 **媒体根相对路径** → 运行期解析（限定在媒体根内）。
            return LocalPlaylistEntry(snapshot: snapshot, track: library.track(reference: id))
        }
    }

    // MARK: - 编辑

    /// 新建歌单（**立即落盘**）。
    @discardableResult
    public func create(name: String) -> LocalPlaylist? {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let stamp = now()
        let playlist = LocalPlaylist(id: UUID(), name: text, createdAt: stamp, updatedAt: stamp)
        playlists.insert(playlist, at: 0)
        save()
        return playlist
    }

    /// 改名（**立即落盘**）。
    public func rename(id: UUID, to name: String) {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = text
        playlists[index].updatedAt = now()
        save()
    }

    /// 删除歌单（**立即落盘**；不动任何音频文件）。
    public func delete(id: UUID) {
        playlists.removeAll { $0.id == id }
        save()
    }

    /// 加入曲目（重复加入视为成功但不重复记录）。
    ///
    /// 曲目不在媒体根内 → **不入歌单**（相对引用无法表示）。
    @discardableResult
    public func add(track: LocalTrack, to id: UUID) -> Bool {
        add(tracks: [track], to: id) > 0
    }

    /// 加入多首曲目（返回新增条数）。
    ///
    /// 引用按 **媒体根相对路径** 持久化（容器路径变了也不会失效）。
    @discardableResult
    public func add(tracks: [LocalTrack], to id: UUID) -> Int {
        guard !tracks.isEmpty, let index = playlists.firstIndex(where: { $0.id == id }) else { return 0 }
        var added = 0
        for track in tracks {
            guard let reference = reference(for: track) else { continue }
            guard !playlists[index].trackIDs.contains(reference) else { continue }
            playlists[index].trackIDs.append(reference)
            playlists[index].snapshots.append(LocalTrackSnapshot(track: track, reference: reference))
            added += 1
        }
        guard added > 0 else { return 0 }
        playlists[index].updatedAt = now()
        save()
        return added
    }

    /// 从歌单移除曲目（**只改歌单，不删文件**）。
    @discardableResult
    public func remove(trackID: String, from id: UUID) -> Bool {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return false }
        guard let position = playlists[index].trackIDs.firstIndex(of: trackID) else { return false }
        playlists[index].trackIDs.remove(at: position)
        if playlists[index].snapshots.indices.contains(position) {
            playlists[index].snapshots.remove(at: position)
        }
        playlists[index].updatedAt = now()
        save()
        return true
    }

    /// 调整曲目顺序（`offset` 为 -1 上移 / +1 下移）。
    @discardableResult
    public func move(trackID: String, in id: UUID, offset: Int) -> Bool {
        guard offset != 0, let index = playlists.firstIndex(where: { $0.id == id }) else { return false }
        guard let position = playlists[index].trackIDs.firstIndex(of: trackID) else { return false }
        let target = position + offset
        guard playlists[index].trackIDs.indices.contains(target) else { return false }
        playlists[index].trackIDs.swapAt(position, target)
        if playlists[index].snapshots.indices.contains(position),
           playlists[index].snapshots.indices.contains(target) {
            playlists[index].snapshots.swapAt(position, target)
        }
        playlists[index].updatedAt = now()
        save()
        return true
    }

    /// 清空歌单里的曲目（保留歌单本身）。
    @discardableResult
    public func removeAllTracks(from id: UUID) -> Bool {
        guard let index = playlists.firstIndex(where: { $0.id == id }), !playlists[index].trackIDs.isEmpty else {
            return false
        }
        playlists[index].trackIDs.removeAll()
        playlists[index].snapshots.removeAll()
        playlists[index].updatedAt = now()
        save()
        return true
    }

    // MARK: - 内部

    /// 媒体根相对引用工具。
    private var mediaReference: LocalMediaReference {
        LocalMediaReference(root: mediaRoot)
    }

    /// 曲目的相对引用（不在媒体根内 → nil）。
    public func reference(for track: LocalTrack) -> String? {
        mediaReference.reference(for: track.url)
    }

    /// 迁移旧数据里的绝对路径 → 媒体根相对路径（**返回是否发生迁移**）。
    ///
    /// 转不了的条目（根外 / 非法）直接丢弃：它们本来也不在曲库里。
    private func migrateStoredReferences() -> Bool {
        var changed = false
        for index in playlists.indices {
            var references: [String] = []
            var snapshots: [LocalTrackSnapshot] = []
            for (offset, stored) in playlists[index].trackIDs.enumerated() {
                guard let reference = mediaReference.normalizedStoredReference(stored) else {
                    changed = true
                    continue
                }
                if reference != stored { changed = true }
                references.append(reference)
                if playlists[index].snapshots.indices.contains(offset) {
                    var snapshot = playlists[index].snapshots[offset]
                    if snapshot.id != reference {
                        snapshot.id = reference
                        changed = true
                    }
                    snapshots.append(snapshot)
                } else {
                    snapshots.append(LocalTrackSnapshot(id: reference, name: "", artist: ""))
                    changed = true
                }
            }
            playlists[index].trackIDs = references
            playlists[index].snapshots = snapshots
        }
        return changed
    }

    /// 损坏文件备份（返回备份路径；失败为 nil）。
    private func backupCorruptedFile() -> URL? {
        let dir = fileURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: now())
            .replacingOccurrences(of: ":", with: "-")
        let backup = dir.appendingPathComponent(
            "\(fileURL.lastPathComponent).corrupt-\(stamp)"
        )
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
            return backup
        } catch {
            return nil
        }
    }
}

/// 歌单文件信封（版本号留给将来迁移）。
private struct PlaylistFile: Codable {
    var version: Int
    var playlists: [LocalPlaylist]
}
