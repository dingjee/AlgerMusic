import Foundation

/// 本机可直接播放的曲目（`Documents/Downloads/` 里的音频文件）。
public struct LocalTrack: Identifiable, Equatable {
    /// 稳定唯一标识（**文件绝对路径**；导入后不再变动）。
    ///
    /// 用它做「稳定引用」：歌单、播放历史都按它指向本机文件。
    public let id: String
    public let name: String
    public let artist: String
    /// 专辑名：下载队列元数据 → 导入记录 → 文件所在第一层子目录 → 「Local Files」。
    public let album: String
    public let url: URL
    public let fileSize: Int64
    public let modifiedAt: Date?
    /// 与下载队列元数据对上时的网易云歌曲 id（对不上为 nil，播放不受影响）。
    public let songID: Int64?

    public var artistText: String { artist.isEmpty ? "Local file" : artist }

    public init(
        id: String,
        name: String,
        artist: String,
        album: String,
        url: URL,
        fileSize: Int64,
        modifiedAt: Date?,
        songID: Int64?
    ) {
        self.id = id
        self.name = name
        self.artist = artist
        self.album = album
        self.url = url
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.songID = songID
    }
}

/// 本机曲库：直接扫描下载目录里的音频文件，**不依赖下载队列或桥接**。
///
/// 队列被清空、桥接暂不可用、未登录、断网时仍能找到并播放音乐。
/// 元数据优先级：下载队列已完成任务（按路径匹配）→ 导入记录 → 文件名解析
/// （Rust 下载命名约定 `艺人 - 歌名.ext`，见 `sanitize_filename`）。
///
/// 扫描 **递归** 进子目录（第一层子目录名 = 专辑），深度上限 `maxScanDepth`。
///
/// 阶段 3 追加：**专辑 / 艺人派生浏览**、**本地歌单**（`LocalPlaylistStore`）、
/// **分类检索**（`searchLocal`）；导入由 `LocalFileImporter` 负责。
@MainActor
public final class LocalLibraryStore: ObservableObject {
    /// 本机可播放的音频扩展名（扫描只看扩展名与存在性，不解码）。
    nonisolated public static let audioExtensions: Set<String> = [
        "mp3", "flac", "m4a", "aac", "wav", "ogg", "opus", "ape", "wma", "aiff",
    ]

    /// 专辑未知的兜底名（根目录下的下载文件）。
    nonisolated public static let unknownAlbumName = "Local Files"

    /// 扫描的最大子目录深度（防止误扫到很深的内容）。
    nonisolated public static let maxScanDepth = 4
    /// 单次扫描的最大文件数（超出只提示，不中断）。
    nonisolated public static let maxScanFiles = 5000

    @Published public private(set) var tracks: [LocalTrack] = []
    /// 本机专辑（由曲目派生；离线可用）。
    @Published public private(set) var albums: [LocalAlbum] = []
    /// 本机艺人（由曲目派生；离线可用）。
    @Published public private(set) var artists: [LocalArtist] = []
    @Published public private(set) var isScanning = false
    @Published public private(set) var scanIssue: String?

    /// 扫描目录（默认容器 `Documents/Downloads/`）。
    public let directory: URL
    /// 媒体根相对引用工具（**持久化口径**：只存相对路径）。
    public let mediaReference: LocalMediaReference
    /// 本机歌单（持久化；与曲库扫描互不影响）。
    public let playlists: LocalPlaylistStore
    /// 导入记录（导入文件的展示元数据；按媒体根相对引用索引）。
    public let imports: LocalImportIndex

    public init(
        directory: URL,
        playlistFile: URL? = nil,
        importIndexFile: URL? = nil
    ) {
        self.directory = directory
        self.mediaReference = LocalMediaReference(root: directory)
        self.playlists = LocalPlaylistStore(
            fileURL: playlistFile ?? LocalPlaylistStore.defaultFileURL(),
            root: directory
        )
        self.imports = LocalImportIndex(
            fileURL: importIndexFile ?? LocalImportIndex.defaultFileURL(),
            root: directory
        )
        // 启动即读盘：歌单与导入记录随曲库一起就绪（读盘顺带迁移旧数据）。
        self.playlists.load()
        self.imports.load()
    }

    /// 默认目录：`ContainerPaths.downloadsDirectory()`；容器不可用时仍退回
    /// **`Documents/Downloads` 路径本身** —— 绝不退回 Documents 根，
    /// 扫描边界永远不越过下载目录。
    public static func defaultDirectory() -> URL? {
        if let dir = try? ContainerPaths.downloadsDirectory() {
            return dir
        }
        if let docs = try? FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) {
            return docs.appendingPathComponent("Downloads", isDirectory: true)
        }
        return nil
    }

    public convenience init() {
        let dir = Self.defaultDirectory()
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.init(directory: dir)
    }

    /// 扫描合并状态：进行中标志 + 后到请求的最新元数据。
    /// 并发触发（回前台 / 目录观察 / 下载完成 / 导入同时发生）时，后到的
    /// 请求只排队，收尾后合并成一次重扫 —— **最新请求的结果最后落地**，
    /// 旧结果绝不覆盖新结果。
    private var isScanInFlight = false
    private var queuedMetadata: [DownloadTask]?

    /// 重新扫描目录；`metadata` 传下载队列任务（可空），用于补全歌曲 id 与命名。
    ///
    /// **并发合并**：已有扫描在跑时只记录最新请求并立即返回，等它收尾后
    /// 按最新元数据再扫一次 —— 结果按触发顺序落地，不会出现旧结果覆盖
    /// 新结果，也不会并发跑多个全量扫描。
    public func rescan(metadata tasks: [DownloadTask] = []) async {
        if isScanInFlight {
            queuedMetadata = tasks
            return
        }
        isScanInFlight = true
        isScanning = true
        defer {
            isScanning = false
            isScanInFlight = false
        }
        var current = tasks
        while true {
            await performScan(metadata: current)
            guard let queued = queuedMetadata else { break }
            queuedMetadata = nil
            current = queued
        }
    }

    /// 单次扫描并落地结果（内部；并发合并由 `rescan` 负责）。
    private func performScan(metadata tasks: [DownloadTask]) async {
        let dir = directory
        let imported = imports.all
        let scanned = await Task.detached(priority: .utility) {
            Self.scan(directory: dir, metadata: tasks, imports: imported)
        }.value
        tracks = scanned.tracks
        scanIssue = scanned.issue
        rebuildCollections()
    }

    /// 记录一次导入（**导入成功后**调用；元数据落盘，曲库浏览/搜索立刻可见）。
    @discardableResult
    public func recordImport(_ imported: LocalImportedFile) -> Bool {
        imports.record(
            path: imported.url.path,
            name: imported.name,
            artist: imported.artist,
            album: imported.album,
            sourceName: imported.sourceName
        )
    }

    /// 载入本机歌单（界面出现时调用；重复调用幂等）。
    public func loadPlaylists() {
        playlists.load()
    }

    /// 关键词过滤（歌名 / 艺人包含匹配，大小写不敏感）；空关键词返回全部。
    public func search(_ keyword: String) -> [LocalTrack] {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return tracks }
        let lowered = text.lowercased()
        return tracks.filter {
            $0.name.lowercased().contains(lowered) || $0.artist.lowercased().contains(lowered)
        }
    }

    /// **分类检索**：本机歌曲 / 专辑 / 艺人 / 歌单（搜索页「上方」用）。
    ///
    /// 完全离线：只查本机曲库与本地歌单，不触网。
    public func searchLocal(_ keyword: String) -> LocalSearchResults {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return LocalSearchResults() }
        let lowered = text.lowercased()

        let songs = tracks.filter {
            $0.name.lowercased().contains(lowered)
                || $0.artist.lowercased().contains(lowered)
                || $0.album.lowercased().contains(lowered)
        }
        let matchedAlbums = albums.filter { album in
            album.name.lowercased().contains(lowered)
                || album.artistNames.contains { $0.lowercased().contains(lowered) }
        }
        let matchedArtists = artists.filter { $0.name.lowercased().contains(lowered) }
        let matchedPlaylists = playlists.playlists.filter { playlist in
            if playlist.name.lowercased().contains(lowered) { return true }
            return playlist.snapshots.contains {
                $0.name.lowercased().contains(lowered)
                    || $0.artist.lowercased().contains(lowered)
            }
        }
        return LocalSearchResults(
            songs: songs,
            albums: matchedAlbums,
            artists: matchedArtists,
            playlists: matchedPlaylists
        )
    }

    /// 已知网易云歌曲 id 对应的本机文件（后续阶段离线播放网络曲目用）。
    public func localURL(forSongID id: Int64) -> URL? {
        tracks.first { $0.songID == id }?.url
    }

    /// 按稳定引用（**运行期**绝对路径）取曲目。
    public func track(id: String) -> LocalTrack? {
        let key = Self.standardized(id)
        return tracks.first { $0.id == key }
    }

    /// 按 **媒体根相对引用** 取曲目（持久化口径；限定在媒体根内）。
    ///
    /// 容器路径变了（升级 / 恢复）也照样命中：相对引用 + 当前媒体根。
    public func track(reference: String) -> LocalTrack? {
        guard let url = mediaReference.url(for: reference) else { return nil }
        return track(id: url.path)
    }

    // MARK: - 扫描（纯函数，便于测试；nonisolated 以便后台扫描）

    nonisolated public static func scan(
        directory: URL,
        metadata: [DownloadTask],
        imports: [LocalImportRecord] = []
    ) -> (tracks: [LocalTrack], issue: String?) {
        var metaByPath: [String: DownloadTask] = [:]
        for task in metadata where task.isDone && !task.path.isEmpty {
            metaByPath[standardized(task.path)] = task
        }
        var importByPath: [String: LocalImportRecord] = [:]
        let mediaReference = LocalMediaReference(root: directory)
        for record in imports {
            // 相对引用 → 绝对路径（**限定在媒体根内**；越界直接忽略）。
            guard let url = mediaReference.url(for: record.path) else { continue }
            importByPath[standardized(url.path)] = record
        }

        var tracks: [LocalTrack] = []
        var issue: String?
        var visited = 0

        /// 递归扫描：子目录的 **第一层** 名字即专辑。
        func walk(_ dir: URL, depth: Int, albumHint: String?) {
            guard depth <= maxScanDepth else { return }
            let contents: [URL]
            do {
                contents = try FileManager.default.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [
                        .isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
                    ],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                // 目录不存在（首次使用）视为空曲库，不算问题；其余报可读错误。
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain
                    && (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError) {
                    return
                }
                issue = issue ?? "Unable to read the local folder: \(error.localizedDescription)"
                return
            }

            for url in contents {
                visited += 1
                if visited > maxScanFiles {
                    issue = issue ?? "Too many local files; showing only the first \(maxScanFiles)"
                    return
                }
                let values = try? url.resourceValues(
                    forKeys: [
                        .isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
                    ]
                )
                if values?.isDirectory == true {
                    // 第一层子目录名 = 专辑（更深层级沿用第一层）。
                    walk(url, depth: depth + 1, albumHint: albumHint ?? url.lastPathComponent)
                    continue
                }
                guard values?.isRegularFile ?? true else { continue }
                guard audioExtensions.contains(url.pathExtension.lowercased()) else { continue }

                let meta = metaByPath[standardized(url.path)]
                let imported = importByPath[standardized(url.path)]
                let parsed = parseFilename(url.deletingPathExtension().lastPathComponent)
                // 展示信息优先级：下载队列元数据 → 导入记录 → 文件名约定。
                let name = firstNonEmpty(meta?.name, imported?.name, parsed.name)
                let artist = firstNonEmpty(meta?.artist, imported?.artist, parsed.artist)
                let album: String = {
                    if let metaAlbum = meta?.album, !metaAlbum.isEmpty { return metaAlbum }
                    if let importedAlbum = imported?.album, !importedAlbum.isEmpty { return importedAlbum }
                    return albumHint ?? unknownAlbumName
                }()
                tracks.append(LocalTrack(
                    id: standardized(url.path),
                    name: name,
                    artist: artist,
                    album: album,
                    url: url,
                    fileSize: Int64(values?.fileSize ?? 0),
                    modifiedAt: values?.contentModificationDate,
                    songID: meta?.id
                ))
            }
        }

        walk(directory, depth: 0, albumHint: nil)

        // 最近加入的在前。
        tracks.sort { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        return (tracks, issue)
    }

    /// 路径标准化（**稳定引用**的统一口径：歌单 / 曲库都用它做键）。
    nonisolated public static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// 文件名解析：`艺人 - 歌名` →（艺人，歌名）；无合格分隔符时整段视为歌名。
    nonisolated public static func parseFilename(_ stem: String) -> (artist: String, name: String) {
        let trimmed = stem.trimmingCharacters(in: .whitespaces)
        guard let range = trimmed.range(of: " - ") else {
            return ("", trimmed)
        }
        let artist = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let name = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if artist.isEmpty || name.isEmpty { return ("", trimmed) }
        return (artist, name)
    }

    /// 取第一个非空值（扫描里的元数据合并用）。
    nonisolated static func firstNonEmpty(_ candidates: String?...) -> String {
        for candidate in candidates {
            guard let candidate else { continue }
            if !candidate.isEmpty { return candidate }
        }
        return ""
    }

    // MARK: - 派生集合

    /// 重新派生专辑 / 艺人（扫描后调用）。
    private func rebuildCollections() {
        var albumOrder: [String] = []
        var albumTracks: [String: [LocalTrack]] = [:]
        var artistOrder: [String] = []
        var artistTracks: [String: [LocalTrack]] = [:]

        for track in tracks {
            if albumTracks[track.album] == nil {
                albumOrder.append(track.album)
                albumTracks[track.album] = []
            }
            albumTracks[track.album]?.append(track)

            let artistKey = track.artist.isEmpty ? LocalArtist.unknownName : track.artist
            if artistTracks[artistKey] == nil {
                artistOrder.append(artistKey)
                artistTracks[artistKey] = []
            }
            artistTracks[artistKey]?.append(track)
        }

        albums = albumOrder.map { name in
            let items = albumTracks[name] ?? []
            var names: [String] = []
            for track in items where !track.artist.isEmpty && !names.contains(track.artist) {
                names.append(track.artist)
            }
            return LocalAlbum(name: name, artistNames: names, tracks: items)
        }
        .sorted { lhs, rhs in
            // 兜底专辑（「Local Files」）排最后。
            if lhs.isCatchAll != rhs.isCatchAll { return !lhs.isCatchAll }
            return lhs.name.localizedCompare(rhs.name) == .orderedAscending
        }

        artists = artistOrder
            .map { LocalArtist(name: $0, tracks: artistTracks[$0] ?? []) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }
}
