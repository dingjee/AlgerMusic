import Foundation

/// 「远端曲目 → 本地歌单」的编排（**入单的单一职责点**）。
///
/// 语义（与界面表现一一对应）：
/// 1. **能确认同一首歌录音的有效本地文件** → 直接写歌单（不下载）；
/// 2. **文件还没有** → 持久化「目标歌单 + 远端曲目」，并触发下载；
///    下载完成且文件验证通过后再写歌单（`reconcile()`）；
/// 3. **已经在下载** → 只追加目标歌单，**不重复下载**；
/// 4. **断网** → 目标照样持久化，下载走「待联网任务」，联网后自动开始；
/// 5. **歌单已被删除** → 意图作废，**绝不重建歌单**；
/// 6. **失败** → 意图保留（可重试），失败原因交给界面呈现。
///
/// 依赖全部由外部注入（闭包），因此本编排 **可在宿主测试里跑**（见
/// `PlaylistAddCoordinatorTests`）。
@MainActor
public final class PlaylistAddCoordinator {
    /// 一次「加入歌单」的结果。
    public enum Outcome: Equatable {
        /// 已写入歌单。
        case added(playlistName: String, trackName: String)
        /// 已在歌单里（不重复写）。
        case alreadyPresent(playlistName: String, trackName: String)
        /// 已开始下载，完成后自动写入歌单。
        case queued(playlistName: String, trackName: String)
        /// 断网：已存待联网任务，联网后自动开始。
        case waitingForNetwork(playlistName: String, trackName: String)
        /// 失败（意图保留，可重试）。
        case failed(String)
    }

    /// 一次对账（下载完成 / 启动 / 回前台）的结果。
    public struct ReconcileReport: Equatable {
        /// 成功写入歌单的条目（歌单名 + 曲目名）。
        public var added: [String] = []
        /// 歌单已被删除而作废的条目（歌单名 + 曲目名）。
        public var dropped: [String] = []
        /// 仍未就绪的条目（歌单名 + 曲目名）。
        public var waiting: [String] = []

        public init() {}
    }

    /// 本机曲库按歌曲 id 找曲目（**文件必须真实存在**才返回）。
    public typealias LocalTrackLookup = (Int64) -> LocalTrack?
    /// 入队下载（带目标歌单 id 列表）。
    public typealias EnqueueDownload = (RemoteSong, [String]) async throws -> Void
    /// 断网时登记「待联网任务」。
    public typealias SavePending = (RemoteSong) -> Void

    private let playlists: LocalPlaylistStore
    private let intents: PlaylistAddIntentStore
    private let localTrack: LocalTrackLookup
    private let isOnline: () -> Bool
    private let isDownloadActive: (Int64) -> Bool
    private let enqueue: EnqueueDownload
    private let savePending: SavePending

    public init(
        playlists: LocalPlaylistStore,
        intents: PlaylistAddIntentStore,
        localTrack: @escaping LocalTrackLookup,
        isOnline: @escaping () -> Bool,
        isDownloadActive: @escaping (Int64) -> Bool,
        enqueue: @escaping EnqueueDownload,
        savePending: @escaping SavePending
    ) {
        self.playlists = playlists
        self.intents = intents
        self.localTrack = localTrack
        self.isOnline = isOnline
        self.isDownloadActive = isDownloadActive
        self.enqueue = enqueue
        self.savePending = savePending
    }

    // MARK: - 加入歌单

    /// 把远端曲目加入本地歌单。
    ///
    /// - 歌单不存在 → 失败（**不重建**）；
    /// - 已有可用文件 → 直接写入；
    /// - 否则 → 持久化意图 + 触发下载（断网 → 待联网任务）。
    public func add(song: RemoteSong, to playlistID: UUID) async -> Outcome {
        guard let playlist = playlists.playlist(id: playlistID) else {
            return .failed("That playlist no longer exists.")
        }
        // 已有同一首歌的有效本地文件 → 直接入单（不下载）。
        if let track = localTrack(song.id) {
            guard playlists.reference(for: track) != nil else {
                return .failed("That file is outside the media folder, so it cannot join a playlist.")
            }
            let added = playlists.add(track: track, to: playlistID)
            // 文件已就位 → 之前的待办作废（目标已达成）。
            for intent in intents.intents(forSongID: song.id)
            where intent.playlistID == playlistID {
                intents.remove(id: intent.id)
            }
            return added
                ? .added(playlistName: playlist.name, trackName: track.name)
                : .alreadyPresent(playlistName: playlist.name, trackName: track.name)
        }
        // 文件还没有 → 目标持久化（重启后仍在）。
        intents.add(song: song, playlistID: playlistID)
        let targets = intents.playlistIDs(forSongID: song.id)
        guard isOnline() else {
            savePending(song)
            return .waitingForNetwork(playlistName: playlist.name, trackName: song.name)
        }
        // 已经在下载 → 只追加目标歌单（**不重复下载**）。
        if isDownloadActive(song.id) {
            return .queued(playlistName: playlist.name, trackName: song.name)
        }
        do {
            try await enqueue(song, targets)
            return .queued(playlistName: playlist.name, trackName: song.name)
        } catch {
            return .failed(DownloadStore.describe(error))
        }
    }

    // MARK: - 对账（下载完成 / 启动 / 回前台）

    /// 对账：把 **已就绪** 的待办写进歌单。
    ///
    /// - 文件已就位 → 写歌单 + 销掉待办；
    /// - 歌单已删除 → 销掉待办（不重建歌单）；
    /// - 还没就绪 → 保留待办（等下载完成再来一次）。
    @discardableResult
    public func reconcile() -> ReconcileReport {
        var report = ReconcileReport()
        for intent in intents.items {
            guard let playlist = playlists.playlist(id: intent.playlistID) else {
                intents.remove(id: intent.id)
                report.dropped.append("\(playlistNamePlaceholder(intent)) · \(intent.songName)")
                continue
            }
            guard let track = localTrack(intent.songID) else {
                report.waiting.append("\(playlist.name) · \(intent.songName)")
                continue
            }
            // 文件在媒体根外 → 无法用相对引用表示（待办保留，如实记原因）。
            guard playlists.reference(for: track) != nil else {
                intents.markError(
                    id: intent.id,
                    message: "The file is outside the media folder, so it cannot join a playlist."
                )
                report.waiting.append("\(playlist.name) · \(intent.songName)")
                continue
            }
            let added = playlists.add(track: track, to: intent.playlistID)
            intents.remove(id: intent.id)
            report.added.append(
                added
                    ? "\(playlist.name) · \(track.name)"
                    : "\(playlist.name) · \(track.name) (already in the playlist)"
            )
        }
        return report
    }

    /// 歌单已删时的占位名（只用于提示文案）。
    private func playlistNamePlaceholder(_ intent: PlaylistAddIntent) -> String {
        "Deleted playlist"
    }
}
