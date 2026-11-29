import AVFoundation
import Foundation

/// 播放控制器（AVPlayer）：队列 + 当前曲目 + 进度。
///
/// - **队列**：点一首歌 → 从它开始播；「下一首 / 上一首」在队列内移动；
/// - **本地文件**：下载完成后可直接播（file:// URL）；
/// - **后台播放**：iOS 侧配置 `AVAudioSession`（`.playback`），
///   App 退到后台仍继续播（Info.plist 需声明 `UIBackgroundModes: audio`）。
public final class PlayerController: ObservableObject {
    /// 当前播放曲目（远程或本地文件）。
    public struct NowPlaying: Equatable {
        public var title: String
        public var artist: String
        public var isLocal: Bool
        public var sourceLabel: String
        /// 远程封面地址（在线曲目的专辑封面）。
        public var artworkRemoteURL: URL?
        /// 本机文件（内嵌封面从这里读；**不依赖网络**）。
        public var artworkLocalFileURL: URL?

        public init(
            title: String,
            artist: String,
            isLocal: Bool,
            sourceLabel: String,
            artworkRemoteURL: URL? = nil,
            artworkLocalFileURL: URL? = nil
        ) {
            self.title = title
            self.artist = artist
            self.isLocal = isLocal
            self.sourceLabel = sourceLabel
            self.artworkRemoteURL = artworkRemoteURL
            self.artworkLocalFileURL = artworkLocalFileURL
        }

        public static func == (lhs: NowPlaying, rhs: NowPlaying) -> Bool {
            lhs.title == rhs.title
                && lhs.artist == rhs.artist
                && lhs.isLocal == rhs.isLocal
                && lhs.artworkRemoteURL == rhs.artworkRemoteURL
                && lhs.artworkLocalFileURL == rhs.artworkLocalFileURL
        }
    }

    /// 队列项（远程曲目或本地文件）。
    public enum QueueItem: Equatable {
        case remote(RemoteSong)
        case local(RemoteSong, url: URL)
        case shared(RemoteSong, file: SharedMusicFile)

        public var title: String {
            switch self {
            case .remote(let song): return song.name
            case .local(let song, _), .shared(let song, _): return song.name
            }
        }

        public var artist: String {
            switch self {
            case .remote(let song): return song.artistText
            case .local(let song, _), .shared(let song, _): return song.artistText
            }
        }
    }

    /// 解析完成的远端音源。
    public struct ResolvedRemoteSource {
        public let url: URL
        public let sourceLabel: String
        /// **稳定音源标识**（桥接 `ResolvedAudio.source`，如 `netease` / 第三方音源 kind）。
        ///
        /// 回退重解析时用它排除已试过的音源（`excludeSources`）。
        public let source: String?
        /// 实际编码（桥接给出时才有）。
        public let codec: String?
        /// 实际音质档位（桥接给出时才有）。
        public let quality: String?
        /// 实际码率（kbps；桥接给出时才有）。
        public let bitrateKbps: Int?

        public init(
            url: URL,
            sourceLabel: String,
            source: String? = nil,
            codec: String? = nil,
            quality: String? = nil,
            bitrateKbps: Int? = nil
        ) {
            self.url = url
            self.sourceLabel = sourceLabel
            self.source = source
            self.codec = codec
            self.quality = quality
            self.bitrateKbps = bitrateKbps
        }

        /// 面向用户的音质摘要（`FLAC · 320k`；没有就 nil）。
        public var qualitySummary: String? {
            var parts: [String] = []
            if let codec, !codec.isEmpty { parts.append(codec.uppercased()) }
            if let quality, !quality.isEmpty {
                parts.append(quality)
            } else if let bitrateKbps, bitrateKbps > 0 {
                parts.append("\(bitrateKbps)k")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// 一次 **真实有效播放** 的开始（音源就绪、开始出声）。
    ///
    /// 只在 `AVPlayerItem` 进入 `readyToPlay` 后才发一次 —— 排队、切歌、
    /// 解析失败都 **不算** 一次播放（收听历史据此计数）。
    public struct PlaybackStart {
        public var song: RemoteSong
        /// 是否本机文件。
        public var isLocal: Bool
        /// 来源标注（本地文件 / 音源名）。
        public var sourceLabel: String
        /// 实际播放地址。
        public var url: URL
        /// 实际编码（桥接给出时才有）。
        public var codec: String?
        /// 实际音质档位（桥接给出时才有）。
        public var quality: String?
        /// 实际码率（kbps；桥接给出时才有）。
        public var bitrateKbps: Int?

        public init(
            song: RemoteSong,
            isLocal: Bool,
            sourceLabel: String,
            url: URL,
            codec: String? = nil,
            quality: String? = nil,
            bitrateKbps: Int? = nil
        ) {
            self.song = song
            self.isLocal = isLocal
            self.sourceLabel = sourceLabel
            self.url = url
            self.codec = codec
            self.quality = quality
            self.bitrateKbps = bitrateKbps
        }

        /// 面向用户的音质摘要（`FLAC · 320k`；没有就 nil）。
        public var qualitySummary: String? {
            var parts: [String] = []
            if let codec, !codec.isEmpty { parts.append(codec.uppercased()) }
            if let quality, !quality.isEmpty {
                parts.append(quality)
            } else if let bitrateKbps, bitrateKbps > 0 {
                parts.append("\(bitrateKbps)k")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// 播放开始回调（应用层注入；用于收听历史）。
    /// 在主线程回调。
    public var onPlaybackStarted: ((PlaybackStart) -> Void)?

    /// 远端音源 **开始解析**（应用层据此提示「解析中」；真实阶段，不是假进度）。
    public var onRemoteResolving: ((RemoteSong) -> Void)?

    /// 远端音源 **解析失败**（取链失败；应用层据此如实反馈）。
    public var onRemoteResolveFailed: ((RemoteSong, String) -> Void)?

    /// 播放 **失败**（AV 层失败：地址失效、解码失败等）。
    public var onPlaybackFailed: ((RemoteSong, String) -> Void)?

    /// 远端曲目解析失败（应用层注入解析器后由播放器统一上报）。
    public enum RemoteSourceError: Error, LocalizedError {
        case resolverUnavailable
        case invalidAddress

        public var errorDescription: String? {
            switch self {
            case .resolverUnavailable: return "The music service is not connected, so the audio source is unavailable"
            case .invalidAddress: return "Invalid audio source address"
            }
        }
    }

    @Published public private(set) var queue: [QueueItem] = []
    @Published public private(set) var currentIndex: Int?
    @Published public private(set) var isPlaying = false
    @Published public private(set) var nowPlaying: NowPlaying?
    @Published public private(set) var elapsed: Double = 0
    @Published public private(set) var duration: Double = 0

    private let player = AVPlayer()
    private var sharedMusicAccess: SharedMusicAccess?
    public var currentSharedFileURL: URL? { sharedMusicAccess?.url }
    private var timeObserver: Any?
    /// 当前播放项的状态观察（只保留一个：切歌时换掉）。
    private var itemStatusObservation: NSKeyValueObservation?
    /// 播放器播放状态观察（`timeControlStatus`）。
    private var timeControlObservation: NSKeyValueObservation?
    /// 播放开始的一次性闸门（每个播放项一个）。
    private var startGate = PlaybackStartGate()
    /// 播放失败的一次性闸门（每个播放项一个）。
    private var hasReportedFailure = false
    /// **解析请求标识**：选曲 / 重选 / 清空都会变 —— 旧异步结果一律不得接管。
    private var resolutionToken: Int = 0
    /// 本次解析 **已试过的音源**（稳定 source id；回退时逐个排除）。
    private var triedSources: [String] = []
    /// 本次解析 **已尝试次数**（含首次；上限 `maxRemoteSourceAttempts`）。
    private var resolutionAttempts: Int = 0
    /// 用户 **主动暂停**（进行中的异步不得自动接管播放）。
    private var isUserPaused = false
    /// 播放失败原因（如音源不可用）。
    @Published public private(set) var lastError: String?

    /// 远端音源解析器（应用层注入，走桥接 `src.resolve`）。
    /// 注入前远端曲目只显示占位标题；注入后点按 / 队列推进都能自动落地播放。
    public var remoteSourceResolver: ((RemoteSong) async throws -> ResolvedRemoteSource)?

    /// 支持 **排除已试音源** 的解析器（回退重解析用）。
    ///
    /// 与 `remoteSourceResolver` **并存**：注入这条时优先用它（可带
    /// `excludeSources` 重新解析）；只注入旧的那条时 **行为不变**
    /// （只是没有换音源的能力，失败即如实报错）。
    public var remoteSourceResolverWithExclusions: ((RemoteSong, [String]) async throws -> ResolvedRemoteSource)?

    /// 远端音源 **最多尝试次数**（首次 + 回退；有限，防死循环）。
    public static let maxRemoteSourceAttempts = 3

    public init() {
        configureAudioSession()
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            self.elapsed = time.seconds.isFinite ? time.seconds : 0
            if let d = self.player.currentItem?.duration.seconds, d.isFinite, d > 0 {
                self.duration = d
            }
        }
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
            self.playNext()
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        itemStatusObservation?.invalidate()
        timeControlObservation?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 队列

    /// 从指定曲目开始播放（替换队列）。
    public func play(items: [QueueItem], startAt index: Int) {
        guard !items.isEmpty, items.indices.contains(index) else { return }
        queue = items
        currentIndex = index
        loadCurrent()
    }

    /// 播放单个远程曲目（音源解析走注入的 `remoteSourceResolver`）。
    public func play(song: RemoteSong) {
        play(items: [.remote(song)], startAt: 0)
    }

    /// 播放单个网络曲目（同 `play(song:)` 的语义化别名，App 层点按入口）。
    public func playRemote(_ song: RemoteSong) {
        play(items: [.remote(song)], startAt: 0)
    }

    /// 播放已下载的本地文件。
    public func playLocal(song: RemoteSong, url: URL) {
        play(items: [.local(song, url: url)], startAt: 0)
    }

    public func playShared(files: [SharedMusicFile], startAt index: Int) {
        let items: [QueueItem] = files.map { file in
            let song = RemoteSong(
                id: 0,
                name: file.title,
                artists: [],
                album: RemoteAlbum(id: 0, name: file.folder.name, picUrl: ""),
                durationMs: 0
            )
            return .shared(song, file: file)
        }
        play(items: items, startAt: index)
    }

    public func playNext() {
        guard let index = currentIndex else { return }
        if index + 1 < queue.count {
            currentIndex = index + 1
            loadCurrent()
        } else {
            stop()
        }
    }

    public func playPrevious() {
        guard let index = currentIndex, index > 0 else { return }
        currentIndex = index - 1
        loadCurrent()
    }

    /// 跳到队列中的某一项（切曲）。点当前项不重播。
    public func play(at index: Int) {
        guard queue.indices.contains(index), index != currentIndex else { return }
        currentIndex = index
        loadCurrent()
    }

    /// 追加到队列尾部（辅助方法；不打断当前播放）。
    public func append(items: [QueueItem]) {
        guard !items.isEmpty else { return }
        queue.append(contentsOf: items)
    }

    /// 追加一首网络曲目到队列尾部。
    public func append(song: RemoteSong) {
        append(items: [.remote(song)])
    }

    /// 当前队列项（不在播放为 nil；歌词定位用）。
    public var currentQueueItem: QueueItem? {
        guard let index = currentIndex, queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    /// 当前稳定条目（队列页「正在播放」区）。
    public var currentEntry: PlaybackQueueEntry? {
        guard let index = currentIndex, queue.indices.contains(index) else { return nil }
        return queueEntries[index]
    }

    /// 稳定队列条目（含出现序号 id，重复曲目不混淆）。
    public var queueEntries: [PlaybackQueueEntry] {
        var seen: [String: Int] = [:]
        return queue.enumerated().map { index, item in
            let base = Self.stableKey(for: item)
            let occurrence = seen[base, default: 0]
            seen[base] = occurrence + 1
            let id = occurrence == 0 ? base : "\(base)#\(occurrence + 1)"
            return PlaybackQueueEntry(id: id, index: index, item: item)
        }
    }

    /// 「稍后播放」= 当前曲目之后的条目。
    public var upcomingEntries: [PlaybackQueueEntry] {
        let start = (currentIndex ?? -1) + 1
        return Array(queueEntries[start...])
    }

    /// 排序（SwiftUI `onMove` 语义）：当前曲目保持播放与音源归属，
    /// 正在解析的曲目不回退（解析按曲目身份落地，见 `resolveCurrentRemoteIfNeeded`）。
    public func moveQueue(fromOffsets: IndexSet, toOffset: Int) {
        let plan = PlaybackQueuePlan.move(
            items: queue,
            currentIndex: currentIndex,
            fromOffsets: fromOffsets,
            toOffset: toOffset
        )
        applyPlan(plan)
    }

    /// 移除队列项（全队列下标）。移除当前项时按「下一首」语义跳到
    /// 接替位；没有接替位则停止。
    public func removeQueueItems(at offsets: IndexSet) {
        guard !offsets.isEmpty else { return }
        let plan = PlaybackQueuePlan.remove(items: queue, currentIndex: currentIndex, offsets: offsets)
        applyPlan(plan)
        if plan.removedCurrent {
            if let fallback = plan.fallbackIndex, queue.indices.contains(fallback) {
                currentIndex = fallback
                loadCurrent()
            } else {
                stop()
            }
        }
    }

    /// 清空「稍后播放」（保留当前曲目继续播放；没有当前曲目则清空整队）。
    public func clearUpcoming() {
        queue = PlaybackQueuePlan.clearUpcoming(items: queue, currentIndex: currentIndex)
    }

    /// 应用整理结果：只动队列数组与当前下标，**不触碰 AVPlayer**。
    private func applyPlan(_ plan: PlaybackQueuePlan.Outcome) {
        queue = plan.items
        if !plan.removedCurrent {
            currentIndex = plan.currentIndex
        }
    }

    /// 队列项稳定键（远程按歌曲 id；本地按 id + 文件路径）。
    private static func stableKey(for item: QueueItem) -> String {
        switch item {
        case .remote(let song):
            return "r:\(song.id)"
        case .local(let song, let url):
            return "l:\(song.id):\(url.absoluteString)"
        case .shared(_, let file):
            return "s:\(file.id)"
        }
    }

    /// 曲目的 **专辑封面地址**（空 / 非法地址 → nil）。
    static func artworkURL(for song: RemoteSong) -> URL? {
        let raw = song.album.picUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    public func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
            // 用户 **主动暂停**：进行中的解析 / 回退落地时 **不得自动接管播放**。
            isUserPaused = true
        } else {
            guard player.currentItem != nil else { return }
            player.play()
            isPlaying = true
            isUserPaused = false
        }
    }

    /// 跳转播放进度（秒；超出时长时钳制）。
    public func seek(to seconds: Double) {
        let limit = duration > 0 ? duration : seconds
        let clamped = min(max(0, seconds), limit)
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        elapsed = clamped
    }

    public func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        sharedMusicAccess = nil
        isPlaying = false
        nowPlaying = nil
        elapsed = 0
        duration = 0
        currentIndex = nil
        // 清空 → 旧的解析 / 回退异步 **不得接管**。
        resolutionToken += 1
    }

    // MARK: - 内部

    private func loadCurrent() {
        guard let index = currentIndex, queue.indices.contains(index) else { return }
        // **新的解析请求标识**：选曲 / 重选 / 队列推进都会让旧异步作废。
        resolutionToken += 1
        // 新选择 = 新的播放意图（解除「用户主动暂停」）。
        isUserPaused = false
        triedSources = []
        resolutionAttempts = 0
        let item = queue[index]
        switch item {
        case .remote(let song):
            nowPlaying = NowPlaying(
                title: song.name,
                artist: song.artistText,
                isLocal: false,
                sourceLabel: "",
                artworkRemoteURL: Self.artworkURL(for: song)
            )
            // **远程地址解析是异步的**（桥接 src.resolve）：解析器注入后由
            // 这里自动落地；未注入（如桥接不可用）时保持占位标题。
            lastError = nil
            resolveCurrentRemoteIfNeeded()
        case .local(let song, let url):
            playResolved(url: url, song: song, sourceLabel: "Local file")
        case .shared(let song, let file):
            do {
                let access = try file.playbackAccess()
                playResolved(url: access.url, song: song, sourceLabel: "Music folder", sharedAccess: access)
            } catch {
                player.pause()
                player.replaceCurrentItem(with: nil)
                sharedMusicAccess = nil
                nowPlaying = nil
                reportError(error.localizedDescription)
            }
        }
    }

    /// 异步解析当前远端曲目并落地播放。
    ///
    /// 过期判定按 **曲目身份**（歌曲 id）**与请求标识**（`resolutionToken`）：
    /// 排序 / 移除队列会让当前项下标平移，但这 **不算切歌** —— 正在解析的
    /// 曲目不回退，解析结果落地时仍归属同一首歌；真正切歌 / 重选 / 清空后，
    /// 旧结果一律丢弃（**不得接管**）。
    private func resolveCurrentRemoteIfNeeded() {
        guard let index = currentIndex,
              queue.indices.contains(index),
              case .remote(let song) = queue[index],
              hasRemoteResolver
        else { return }
        let expectedID = song.id
        let token = resolutionToken
        attemptRemoteResolve(song: song, expectedID: expectedID, token: token)
    }

    /// 是否有可用的解析器（新旧两种注入都算）。
    private var hasRemoteResolver: Bool {
        remoteSourceResolver != nil || remoteSourceResolverWithExclusions != nil
    }

    /// 一次解析尝试（**回退**：`excluded` = 已试过的稳定 source id）。
    ///
    /// 落地条件（三条都要满足）：
    /// 1. 请求标识仍是当前（没被选曲 / 重选 / 清空顶掉）；
    /// 2. 仍是同一首歌（按歌曲 id）；
    /// 3. 没被用户暂停（暂停时只备好播放项，不自动接管播放）。
    private func attemptRemoteResolve(song: RemoteSong, expectedID: Int64, token: Int) {
        guard token == resolutionToken else { return }
        resolutionAttempts += 1
        let excluded = triedSources
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onRemoteResolving?(song)
            do {
                let source = try await self.resolveRemoteSource(song, excluding: excluded)
                guard self.isResolutionCurrent(token: token, songID: expectedID) else { return }
                // 记下已试音源（回退时排除它）。
                if let id = source.source, !id.isEmpty, !self.triedSources.contains(id) {
                    self.triedSources.append(id)
                }
                self.playResolved(
                    url: source.url,
                    song: song,
                    sourceLabel: source.sourceLabel,
                    codec: source.codec,
                    quality: source.quality,
                    bitrateKbps: source.bitrateKbps,
                    autoPlay: !self.isUserPaused
                )
            } catch {
                guard self.isResolutionCurrent(token: token, songID: expectedID) else { return }
                let message = "Failed to get the audio source: \(DownloadStore.describe(error))"
                self.reportError(message)
                self.onRemoteResolveFailed?(song, message)
            }
        }
    }

    /// 当前队列项是否仍是指定远端曲目（按歌曲 id；下标平移不算切歌）。
    private func isCurrentRemoteTrack(id: Int64) -> Bool {
        guard let index = currentIndex,
              queue.indices.contains(index),
              case .remote(let current) = queue[index]
        else { return false }
        return current.id == id
    }

    /// 解析结果是否仍可落地（**请求标识 + 曲目身份**都要对）。
    private func isResolutionCurrent(token: Int, songID: Int64) -> Bool {
        token == resolutionToken && isCurrentRemoteTrack(id: songID)
    }

    /// 解析远端音源（新旧注入都支持；新的可带排除列表）。
    private func resolveRemoteSource(
        _ song: RemoteSong,
        excluding excluded: [String]
    ) async throws -> ResolvedRemoteSource {
        if let resolver = remoteSourceResolverWithExclusions {
            return try await resolver(song, excluded)
        }
        if let resolver = remoteSourceResolver {
            // 旧注入方式：**行为不变**（没有排除能力，回退不可用）。
            return try await resolver(song)
        }
        throw RemoteSourceError.resolverUnavailable
    }

    /// 播放已解析出的地址（远程 URL 或本地文件 URL）。
    ///
    /// - `autoPlay`：false 时只备好播放项、**不自动接管播放**
    ///   （用户主动暂停过 → 进行中的异步不得替他按下播放）。
    public func playResolved(
        url: URL,
        song: RemoteSong,
        sourceLabel: String,
        codec: String? = nil,
        quality: String? = nil,
        bitrateKbps: Int? = nil,
        autoPlay: Bool = true,
        sharedAccess: SharedMusicAccess? = nil
    ) {
        nowPlaying = NowPlaying(
            title: song.name,
            artist: song.artistText,
            isLocal: url.isFileURL,
            sourceLabel: sourceLabel,
            artworkRemoteURL: url.isFileURL ? nil : Self.artworkURL(for: song),
            artworkLocalFileURL: url.isFileURL ? url : nil
        )
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        sharedMusicAccess = sharedAccess
        observePlaybackStart(
            item: item,
            song: song,
            url: url,
            sourceLabel: sourceLabel,
            codec: codec,
            quality: quality,
            bitrateKbps: bitrateKbps
        )
        if autoPlay {
            player.play()
            isPlaying = true
        } else {
            isPlaying = false
        }
        lastError = nil
    }

    /// 观察播放状态：**真正开始播放**才回调一次。
    ///
    /// 判定要同时满足（见 `PlaybackStartDecision`）：
    /// - 当前播放项 **就是这一项**（身份一致；被替换的旧项不计）；
    /// - 播放项 **就绪**（`readyToPlay`）；
    /// - 播放器 **正在播放**（`timeControlStatus == .playing`）——
    ///   只是就绪但被暂停 / 没真正出声 → **不计**；
    /// - 本次播放 **还没上报过**（一次性门控）。
    private func observePlaybackStart(
        item: AVPlayerItem,
        song: RemoteSong,
        url: URL,
        sourceLabel: String,
        codec: String? = nil,
        quality: String? = nil,
        bitrateKbps: Int? = nil
    ) {
        startGate = PlaybackStartGate()
        hasReportedFailure = false
        itemStatusObservation?.invalidate()
        timeControlObservation?.invalidate()

        // 候选信号一：播放项就绪（**只是候选**，还不算真实开始）。
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self else { return }
            switch item.status {
            case .readyToPlay:
                self.confirmPlaybackStart(
                    item: item,
                    song: song,
                    url: url,
                    sourceLabel: sourceLabel,
                    codec: codec,
                    quality: quality,
                    bitrateKbps: bitrateKbps
                )
            case .failed:
                // AV 层失败（地址失效 / 解码失败）：**如实反馈**，不假装在播。
                self.handleItemFailure(item: item, song: song)
            default:
                break
            }
        }
        // 候选信号二：播放器进入 playing（真正开始出声）。
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            self?.confirmPlaybackStart(
                item: item,
                song: song,
                url: url,
                sourceLabel: sourceLabel,
                codec: codec,
                quality: quality,
                bitrateKbps: bitrateKbps
            )
        }
        // 极快就绪的情况（本地小文件）：挂观察时可能已经就绪。
        if item.status == .readyToPlay {
            confirmPlaybackStart(
                item: item,
                song: song,
                url: url,
                sourceLabel: sourceLabel,
                codec: codec,
                quality: quality,
                bitrateKbps: bitrateKbps
            )
        }
    }

    /// 在 **主线程** 核对播放状态后决定是否上报一次「真实有效播放开始」。
    private func confirmPlaybackStart(
        item: AVPlayerItem,
        song: RemoteSong,
        url: URL,
        sourceLabel: String,
        codec: String? = nil,
        quality: String? = nil,
        bitrateKbps: Int? = nil
    ) {
        // KVO 回调线程不确定 → 统一回主线程核对。
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.confirmPlaybackStart(
                    item: item,
                    song: song,
                    url: url,
                    sourceLabel: sourceLabel,
                    codec: codec,
                    quality: quality,
                    bitrateKbps: bitrateKbps
                )
            }
            return
        }
        let shouldReport = PlaybackStartDecision.shouldReport(
            isCurrentItem: player.currentItem === item,
            itemStatus: item.status,
            timeControlStatus: player.timeControlStatus,
            alreadyReported: startGate.isSet
        )
        guard shouldReport else { return }
        startGate.set()
        onPlaybackStarted?(PlaybackStart(
            song: song,
            isLocal: url.isFileURL,
            sourceLabel: sourceLabel,
            url: url,
            codec: codec,
            quality: quality,
            bitrateKbps: bitrateKbps
        ))
    }

    /// 播放失败提示（音源解析失败等）。
    public func reportError(_ message: String) {
        lastError = message
        isPlaying = false
    }

    /// 播放项失败（AV 层）：**换音源重试** 或 如实报错。
    ///
    /// 判定顺序（三条硬规矩）：
    /// 1. **只认当前播放项**（主线程核对 `player.currentItem === item`）：
    ///    切歌后旧项的 KVO 失败 **不得误伤新曲**；
    /// 2. **已经正常开始播放** → 不切源（如实报错，播放中断即中断）；
    /// 3. **远端 + 还没真正出声 + 还有次数** → 换一个音源重解析
    ///    （排除已试过的 source），成功后照常只记 **一次** 播放。
    private func handleItemFailure(item: AVPlayerItem, song: RemoteSong) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.handleItemFailure(item: item, song: song)
            }
            return
        }
        // ① 旧播放项的失败通知 → 直接丢弃（当前播的是别的）。
        guard player.currentItem === item else { return }
        // 只报一次（KVO 可能多次触发）。
        guard !hasReportedFailure else { return }
        hasReportedFailure = true
        let alreadyStarted = startGate.isSet
        // ② 已经开始正常播放 → 不切源；③ 远端 + 未出声 + 还有次数 → 换音源。
        if !alreadyStarted, canFallbackToNextSource(for: song) {
            isPlaying = false // 当前项已失败：先如实停住，回退成功后再播
            fallbackToNextSource(song: song)
            return
        }
        let reason = (item.error as NSError?)?.localizedDescription ?? item.error?.localizedDescription
        let message = reason.map { "Playback failed: \($0)" } ?? "Playback failed"
        reportError(message)
        onPlaybackFailed?(song, message)
    }

    /// 能否换一个音源重试（远端 + 次数未尽 + 有排除能力的解析器）。
    private func canFallbackToNextSource(for song: RemoteSong) -> Bool {
        guard resolutionAttempts < Self.maxRemoteSourceAttempts else { return false }
        guard remoteSourceResolverWithExclusions != nil else { return false }
        guard let index = currentIndex,
              queue.indices.contains(index),
              case .remote(let current) = queue[index]
        else { return false }
        return current.id == song.id
    }

    /// 换一个音源重新解析（**排除已试过的 source**；请求标识不变，
    /// 期间用户切歌 / 重选 / 清空 → 旧回退自然作废）。
    private func fallbackToNextSource(song: RemoteSong) {
        let token = resolutionToken
        let expectedID = song.id
        attemptRemoteResolve(song: song, expectedID: expectedID, token: token)
    }

    // MARK: - 音频会话（iOS）

    private func configureAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            // 音频会话失败不阻断界面：播放时仍会尝试。
        }
        #endif
    }
}

/// 播放开始的一次性闸门（KVO 回调不在主线程，用锁保证只触发一次）。
private final class PlaybackStartGate {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// 「算不算一次真实有效播放开始」的判定（纯函数，便于回归）。
///
/// 单看 `readyToPlay` **不够**：曲目可能就绪后被暂停、或在真正出声前
/// 被替换掉。必须同时满足：
/// 1. **当前播放项就是这一项**（身份一致）；
/// 2. 播放项 **就绪**（`.readyToPlay`；失败不计）；
/// 3. 播放器 **正在播放**（`timeControlStatus == .playing`）；
/// 4. 本次播放 **还没上报过**（一次性门控）。
enum PlaybackStartDecision {
    static func shouldReport(
        isCurrentItem: Bool,
        itemStatus: AVPlayerItem.Status,
        timeControlStatus: AVPlayer.TimeControlStatus,
        alreadyReported: Bool
    ) -> Bool {
        guard isCurrentItem, !alreadyReported else { return false }
        guard itemStatus == .readyToPlay else { return false }
        guard timeControlStatus == .playing else { return false }
        return true
    }
}
