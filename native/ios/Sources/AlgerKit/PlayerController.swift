import AVFoundation
import Foundation

/// 播放控制器（AVPlayer）：队列 + 当前曲目 + 进度。
///
/// - **队列**：点一首歌 → 从它开始播；「下一首 / 上一首」在队列内移动；
/// - **本地文件**：下载完成后可直接播（file:// URL）；
/// - **后台播放**：iOS 侧配置 `AVAudioSession`（`.playback`），
///   App 退到后台仍继续播（Info.plist 需声明 `UIBackgroundModes: audio`）。
@MainActor
public final class PlayerController: ObservableObject {
    public struct NowPlaying: Equatable {
        public let title: String
        public let artist: String
        public let isLocal: Bool
        public let sourceLabel: String
    }

    public enum QueueItem: Equatable {
        case remote(RemoteSong)
        case local(RemoteSong, url: URL)
        case shared(RemoteSong, file: SharedMusicFile)

        public var song: RemoteSong {
            switch self {
            case .remote(let song), .local(let song, _), .shared(let song, _): return song
            }
        }

        public var title: String { song.name }

        public var localID: String? {
            switch self {
            case .remote: return nil
            case .local(_, let url): return url.standardizedFileURL.path
            case .shared(_, let file): return file.id
            }
        }

        public static func sharedFile(_ file: SharedMusicFile) -> Self {
            let song = RemoteSong(
                id: 0, name: file.title, artists: [],
                album: RemoteAlbum(id: 0, name: file.folder.name, picUrl: ""), durationMs: 0
            )
            return .shared(song, file: file)
        }
    }

    public enum PlaybackOrder: String, CaseIterable {
        case sequential, shuffled
    }

    public struct UpcomingTrack: Identifiable {
        public enum ID: Hashable {
            case local(String, nextCycle: Bool = false)
            case temporary(UUID)
            case position(Int)

            public var canRemove: Bool {
                if case .position = self { return false }
                return true
            }
        }

        public let id: ID
        public let item: QueueItem
    }

    public struct TemporaryAudio {
        public let url: URL
        public let sourceLabel: String
        public let preview: Bool

        public init(url: URL, sourceLabel: String, preview: Bool = false) {
            self.url = url
            self.sourceLabel = sourceLabel
            self.preview = preview
        }
    }

    public struct OnlinePlayback: Equatable {
        public enum Stage: Equatable { case finding, buffering, playing, paused, failed(String) }

        public let songID: Int64
        public let title: String
        public let stage: Stage

        public var isLoading: Bool { stage == .finding || stage == .buffering }
    }

    public typealias TemporaryResolver = @MainActor (RemoteSong) async throws -> TemporaryAudio
    public typealias TemporaryCandidateResolver = @MainActor (RemoteSong) async throws -> [TemporaryAudio]

    private struct TemporaryTrack {
        let id = UUID()
        let song: RemoteSong
        let resolve: TemporaryCandidateResolver
    }

    @Published public private(set) var queue: [QueueItem] = []
    @Published public private(set) var currentIndex: Int?
    @Published public private(set) var currentTrack: QueueItem?
    @Published public private(set) var isPlaying = false
    @Published public private(set) var nowPlaying: NowPlaying?
    @Published public private(set) var elapsed: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var lastError: String?
    @Published public private(set) var temporaryCount = 0
    @Published public private(set) var onlinePlayback: OnlinePlayback?
    @Published public private(set) var order: PlaybackOrder = .sequential

    private let player = AVPlayer()
    private var sharedMusicAccess: SharedMusicAccess?
    private var timeObserver: Any?
    private var endObservers: [NSObjectProtocol] = []
    @Published public private(set) var systemPlaybackRate: Float = 0
    @Published public private(set) var hasStartedCurrentItem = false
    private var wantsPlayback = false
    private var resumeAfterInterruption = false
    private var rateObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var stallWatch: Task<Void, Never>?
    private var statusObserver: NSKeyValueObservation?
    private var temporary: [TemporaryTrack] = []
    private var temporaryCandidates: ArraySlice<TemporaryAudio> = []
    private var temporaryLoad: Task<Void, Never>?
    private var onlineDeadline = ContinuousClock.now
    private var previewFile: URL?
    private var localTime: Double = 0
    private var localWasPlaying = false
    private var localIndicesByID: [String: Int] = [:]
    private var excludedLocalIDs: Set<String> = []
    private var shuffledIDs: [String] = []
    private var nextShuffledIDs: [String] = []

    public var currentLocalURL: URL? {
        switch currentTrack {
        case .local(_, let url): return url
        case .shared: return sharedMusicAccess?.url
        default: return nil
        }
    }

    public init() {
        configureAudioSession()
        rateObserver = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.updateSystemPlayback() }
        }
        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.updateSystemPlayback()
                self?.updateStallWatch()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let time = player.currentTime().seconds
                elapsed = time.isFinite ? time : 0
                if let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds > 0 {
                    duration = previewFile == nil ? seconds : min(seconds, 30)
                }
            }
        }
        for name in [Notification.Name.AVPlayerItemDidPlayToEndTime, .AVPlayerItemFailedToPlayToEndTime] {
            endObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] notification in
                guard let item = notification.object as? AVPlayerItem else { return }
                Task { @MainActor [weak self] in
                    guard let self, item === player.currentItem else { return }
                    let expected = currentTrack?.song.durationSeconds ?? 0
                    let endedEarly = !temporary.isEmpty && previewFile == nil && expected >= 30
                        && player.currentTime().seconds < expected - min(15, expected / 10)
                    if name == .AVPlayerItemFailedToPlayToEndTime || endedEarly {
                        handlePlaybackFailure(item)
                    } else {
                        playNext()
                    }
                }
            })
        }
    }

    deinit {
        temporaryLoad?.cancel()
        stallWatch?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        for observer in endObservers { NotificationCenter.default.removeObserver(observer) }
        if let previewFile { try? FileManager.default.removeItem(at: previewFile) }
    }

    public func setOrder(_ order: PlaybackOrder) {
        guard self.order != order else { return }
        self.order = order
        resetShuffle()
    }

    public func prepareLocalQueue(_ items: [QueueItem]) {
        let included = items.filter { item in
            item.localID.map { !excludedLocalIDs.contains($0) } ?? true
        }
        updateLocalQueue(included, preservingShuffle: false)
    }

    public func restoreLocalTrack(id: String) {
        excludedLocalIDs.remove(id)
    }

    public func removeDeletedLocalTrack(id: String) {
        excludedLocalIDs.remove(id)
        guard let index = localIndicesByID[id] else { return }
        var remaining = queue
        remaining.remove(at: index)
        updateLocalQueue(remaining, preservingShuffle: true)
    }

    private func updateLocalQueue(_ items: [QueueItem], preservingShuffle: Bool) {
        let selected = currentIndex.flatMap { queue.indices.contains($0) ? queue[$0].localID : nil }
        let previousIndex = currentIndex
        let indices = Dictionary(items.enumerated().compactMap { index, entry in
            entry.localID.map { ($0, index) }
        }, uniquingKeysWith: { first, _ in first })
        let changed = Set(localIndicesByID.keys) != Set(indices.keys)
        localIndicesByID = indices
        queue = items
        currentIndex = selected.flatMap { indices[$0] } ?? items.indices.first
        if changed {
            if preservingShuffle, let previousIndex, !items.isEmpty {
                if selected.flatMap({ indices[$0] }) == nil {
                    currentIndex = previousIndex % items.count
                }
                let oldLast = shuffledIDs.last
                shuffledIDs.removeAll { indices[$0] == nil }
                nextShuffledIDs.removeAll { indices[$0] == nil }
                if oldLast != shuffledIDs.last { prepareNextShuffle() }
            } else {
                resetShuffle()
            }
        }
        guard temporary.isEmpty else {
            if currentIndex.flatMap({ queue[$0].localID }) != selected { localTime = 0 }
            return
        }
        if let currentIndex, items[currentIndex].localID == selected, player.currentItem != nil {
            currentTrack = items[currentIndex]
            return
        }
        loadLocal(autoplay: false)
    }

    public func play(at index: Int) {
        guard queue.indices.contains(index) else { return }
        clearTemporary()
        currentIndex = index
        loadLocal()
    }

    public func enqueueTemporary(_ songs: [RemoteSong], resolve: @escaping TemporaryResolver) {
        enqueueTemporaryCandidates(songs) { [try await resolve($0)] }
    }

    @discardableResult
    public func enqueueTemporaryCandidates(
        _ songs: [RemoteSong], deduplicate: Bool = false, resolve: @escaping TemporaryCandidateResolver
    ) -> Bool {
        var queued = Set(temporary.map { $0.song.id })
        let songs = deduplicate ? songs.filter { queued.insert($0.id).inserted } : songs
        guard !songs.isEmpty else { return false }
        let shouldStart = temporary.isEmpty
        if shouldStart {
            localTime = elapsed
            localWasPlaying = isPlaying
        }
        temporary.append(contentsOf: songs.map { TemporaryTrack(song: $0, resolve: resolve) })
        temporaryCount = temporary.count
        if shouldStart { loadTemporary() }
        return true
    }

    public func stopRemotePlayback() {
        guard !temporary.isEmpty else { return }
        clearTemporary()
        loadLocal(autoplay: localWasPlaying, seekTo: localTime)
    }

    public func upcomingTracks(limit: Int) -> [QueueItem] {
        upcomingEntries(limit: limit).map(\.item)
    }

    public func upcomingEntries(limit: Int) -> [UpcomingTrack] {
        guard limit > 0 else { return [] }
        let remoteTracks = temporary.dropFirst().prefix(limit).map {
            UpcomingTrack(id: .temporary($0.id), item: .remote($0.song))
        }
        guard remoteTracks.count < limit, let index = currentIndex, queue.indices.contains(index) else {
            return remoteTracks
        }

        // A temporary batch returns to the selected local track before advancing.
        let offset = temporary.isEmpty ? 1 : 0
        let count = min(limit - remoteTracks.count, queue.count - offset)
        guard order == .shuffled, let current = queue[index].localID,
              let position = shuffledIDs.firstIndex(of: current) else {
            return remoteTracks + (0..<count).map { localEntry(at: (index + offset + $0) % queue.count) }
        }
        let ids = shuffledIDs.dropFirst(position + offset).prefix(count)
        let next = nextShuffledIDs.prefix(count - ids.count)
        let currentCycle = ids.compactMap { id in
            localIndicesByID[id].map { localEntry(at: $0) }
        }
        let nextCycle = next.compactMap { id in
            localIndicesByID[id].map { localEntry(at: $0, nextCycle: true) }
        }
        return remoteTracks + currentCycle + nextCycle
    }

    public func removeUpcoming(_ id: UpcomingTrack.ID) {
        switch id {
        case .local(let path, _):
            guard let index = localIndicesByID[path], !temporary.isEmpty || index != currentIndex else { return }
            excludedLocalIDs.insert(path)
            var remaining = queue
            remaining.remove(at: index)
            updateLocalQueue(remaining, preservingShuffle: true)
        case .temporary(let id):
            guard let index = temporary.indices.dropFirst().first(where: { temporary[$0].id == id }) else { return }
            temporary.remove(at: index)
            temporaryCount = temporary.count
        case .position:
            break
        }
    }

    private func localEntry(at index: Int, nextCycle: Bool = false) -> UpcomingTrack {
        let item = queue[index]
        let id = item.localID.map { UpcomingTrack.ID.local($0, nextCycle: nextCycle) } ?? .position(index)
        return UpcomingTrack(id: id, item: item)
    }

    public func playNext() {
        if !temporary.isEmpty {
            advanceTemporary()
            return
        }
        guard let index = currentIndex else { return }
        if order == .shuffled, let id = queue[index].localID,
           let position = shuffledIDs.firstIndex(of: id) {
            if shuffledIDs.indices.contains(position + 1) {
                playLocal(id: shuffledIDs[position + 1])
            } else if queue.count > 1 {
                shuffledIDs = nextShuffledIDs
                prepareNextShuffle()
                if let first = shuffledIDs.first { playLocal(id: first) }
            } else {
                play(at: index)
            }
        } else {
            play(at: (index + 1) % queue.count)
        }
    }

    public func playPrevious() {
        if !temporary.isEmpty {
            stopRemotePlayback()
            return
        }
        guard let index = currentIndex else { return }
        if order == .shuffled, let id = queue[index].localID,
           let position = shuffledIDs.firstIndex(of: id), position > 0 {
            playLocal(id: shuffledIDs[position - 1])
        } else if order == .sequential, index > 0 {
            play(at: index - 1)
        } else {
            play(at: index)
        }
    }

    public func togglePlayPause() {
        if wantsPlayback { pause() } else { resume() }
    }

    public func resume() {
        guard player.currentItem != nil else {
            if temporary.isEmpty, let index = currentIndex { play(at: index) }
            else {
                wantsPlayback = true
                if let track = temporary.first { setOnlinePlayback(track.song, .finding) }
            }
            return
        }
        resumeAfterInterruption = false
        wantsPlayback = true
        activateAudioSession()
        player.play()
        if temporary.isEmpty { isPlaying = true }
        updateStallWatch()
    }

    public func pause() {
        resumeAfterInterruption = false
        wantsPlayback = false
        player.pause()
        isPlaying = false
        if let track = temporary.first { setOnlinePlayback(track.song, .paused) }
        updateStallWatch()
    }

    public func seek(to seconds: Double) {
        guard seconds.isFinite, player.currentItem != nil, duration > 0 else { return }
        let target = min(max(0, seconds), duration)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        elapsed = target
    }

    public func reportError(_ message: String) {
        lastError = message
    }

    private func resetShuffle() {
        let current = currentIndex.flatMap { queue[$0].localID }
        shuffledIDs = (current.map { [$0] } ?? []) + queue.compactMap(\.localID).filter { $0 != current }.shuffled()
        prepareNextShuffle()
    }

    private func prepareNextShuffle() {
        guard let last = shuffledIDs.last else {
            nextShuffledIDs = []
            return
        }
        nextShuffledIDs = shuffledIDs.dropLast().shuffled() + [last]
    }

    private func playLocal(id: String) {
        if let index = localIndicesByID[id] { play(at: index) }
    }

    private func loadLocal(autoplay: Bool = true, seekTo time: Double = 0) {
        resetItem()
        guard let index = currentIndex, queue.indices.contains(index) else { return }
        let entry = queue[index]
        switch entry {
        case .remote: return
        case .local(_, let url):
            load(entry, url: url, label: "本地文件", autoplay: autoplay, seekTo: time)
        case .shared(_, let file):
            do {
                let access = try file.playbackAccess(localOnly: true)
                sharedMusicAccess = access
                load(entry, url: access.url, label: "共享文件夹", autoplay: autoplay, seekTo: time)
            } catch {
                reportError(error.localizedDescription)
            }
        }
    }

    private func loadTemporary() {
        temporaryLoad?.cancel()
        temporaryCandidates = []
        resetItem()
        guard let next = temporary.first else { return }
        let deadline = ContinuousClock.now + .seconds(24)
        onlineDeadline = deadline
        setOnlinePlayback(next.song, .finding)
        wantsPlayback = true
        temporaryLoad = Task { [weak self] in
            do {
                let candidates = try await Self.resolve(next, until: deadline)
                guard let self, !Task.isCancelled else {
                    for candidate in candidates where candidate.preview {
                        try? FileManager.default.removeItem(at: candidate.url)
                    }
                    return
                }
                temporaryCandidates = candidates.prefix(5)
                await tryNextCandidate(for: next.song)
            } catch {
                guard let self, !Task.isCancelled else { return }
                failTemporary(next.song, message: DownloadStore.describe(error))
            }
        }
    }

    private func tryNextCandidate(for song: RemoteSong, seekTo time: Double = 0) async {
        while !Task.isCancelled, ContinuousClock.now < onlineDeadline,
              let candidate = temporaryCandidates.popFirst() {
            let asset = AVURLAsset(url: candidate.url, options: [AVURLAssetAllowsCellularAccessKey: false])
            do {
                let expected = song.durationSeconds
                let timeout = min(.seconds(5), ContinuousClock.now.duration(to: onlineDeadline))
                try await verify(asset, expected: expected, preview: candidate.preview, timeout: timeout)
                try Task.checkCancellation()
                if candidate.preview { previewFile = candidate.url }
                setOnlinePlayback(song, wantsPlayback ? .buffering : .paused)
                load(.remote(song), url: candidate.url, label: candidate.sourceLabel,
                     autoplay: wantsPlayback, seekTo: time, asset: asset)
                return
            } catch {
                if candidate.preview { try? FileManager.default.removeItem(at: candidate.url) }
            }
        }
        guard !Task.isCancelled else { return }
        let message = ContinuousClock.now >= onlineDeadline ? "播放连接超时，请重试" : "没有可播放的完整音源，请重试"
        failTemporary(song, message: message)
    }

    private static func resolve(_ track: TemporaryTrack, until deadline: ContinuousClock.Instant) async throws -> [TemporaryAudio] {
        try await withThrowingTaskGroup(of: [TemporaryAudio].self) { group in
            group.addTask {
                let audio = try await track.resolve(track.song)
                if Task.isCancelled {
                    for candidate in audio where candidate.preview {
                        try? FileManager.default.removeItem(at: candidate.url)
                    }
                    throw CancellationError()
                }
                return audio
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }

    private func verify(_ asset: AVURLAsset, expected: Double, preview: Bool, timeout: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    let duration = try await asset.load(.duration).seconds
                    let tracks = try await asset.loadTracks(withMediaType: .audio)
                    let tolerance = min(15, max(1.5, expected / 10))
                    let matches = preview
                        ? duration >= min(expected > 0 ? expected / 2 : 10, 10)
                        : expected <= 0 || (abs(duration - expected) <= tolerance && duration >= expected / 2)
                    guard !tracks.isEmpty, duration.isFinite, duration > 0, matches
                    else { throw URLError(.cannotDecodeContentData) }
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    asset.cancelLoading()
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } onCancel: { asset.cancelLoading() }
    }

    private func setOnlinePlayback(_ song: RemoteSong, _ stage: OnlinePlayback.Stage) {
        let playback = OnlinePlayback(songID: song.id, title: song.name, stage: stage)
        if onlinePlayback != playback { onlinePlayback = playback }
    }

    private func failTemporary(_ song: RemoteSong, message: String) {
        advanceTemporary(autoplayLocal: localWasPlaying)
        if temporary.isEmpty { setOnlinePlayback(song, .failed(message)) }
        reportError(message)
    }

    private func advanceTemporary(autoplayLocal: Bool = true) {
        temporary.removeFirst()
        temporaryCount = temporary.count
        if temporary.isEmpty {
            clearTemporary()
            loadLocal(autoplay: autoplayLocal, seekTo: localTime)
        } else {
            loadTemporary()
        }
    }

    private func clearTemporary() {
        temporaryLoad?.cancel()
        temporaryLoad = nil
        temporary.removeAll()
        temporaryCandidates = []
        temporaryCount = 0
        onlinePlayback = nil
    }

    private func handlePlaybackFailure(_ item: AVPlayerItem) {
        guard item === player.currentItem else { return }
        if let track = temporary.first {
            let time = elapsed
            let autoplay = wantsPlayback
            if hasStartedCurrentItem { onlineDeadline = ContinuousClock.now + .seconds(12) }
            setOnlinePlayback(track.song, .finding)
            temporaryLoad?.cancel()
            resetItem()
            wantsPlayback = autoplay
            temporaryLoad = Task { [weak self] in
                await self?.tryNextCandidate(for: track.song, seekTo: time)
            }
        } else {
            pause()
            reportError("无法播放本地曲目")
        }
    }

    private func resetItem() {
        stallWatch?.cancel()
        stallWatch = nil
        statusObserver?.invalidate()
        statusObserver = nil
        wantsPlayback = false
        resumeAfterInterruption = false
        hasStartedCurrentItem = false
        systemPlaybackRate = 0
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let previewFile { try? FileManager.default.removeItem(at: previewFile) }
        previewFile = nil
        sharedMusicAccess = nil
        currentTrack = nil
        nowPlaying = nil
        isPlaying = false
        elapsed = 0
        duration = 0
        lastError = nil
    }

    private func load(
        _ entry: QueueItem, url: URL, label: String, autoplay: Bool,
        seekTo time: Double = 0, asset: AVURLAsset? = nil
    ) {
        let item = AVPlayerItem(asset: asset ?? AVURLAsset(url: url, options: [AVURLAssetAllowsCellularAccessKey: false]))
        if previewFile != nil { item.forwardPlaybackEndTime = CMTime(seconds: 30, preferredTimescale: 600) }
        player.replaceCurrentItem(with: item)
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in self?.handlePlaybackFailure(item) }
        }
        if time > 0 { player.seek(to: CMTime(seconds: time, preferredTimescale: 600)) }
        currentTrack = entry
        nowPlaying = NowPlaying(title: entry.title, artist: entry.song.artistText,
                                isLocal: entry.localID != nil, sourceLabel: label)
        if autoplay { resume() }
        else { isPlaying = false }
        lastError = nil
    }

    private func updateStallWatch() {
        guard wantsPlayback, let track = temporary.first, player.timeControlStatus != .playing,
              let item = player.currentItem
        else {
            stallWatch?.cancel()
            stallWatch = nil
            return
        }
        guard stallWatch == nil else { return }
        setOnlinePlayback(track.song, .buffering)
        let timeout = hasStartedCurrentItem ? .seconds(10) : min(.seconds(6), ContinuousClock.now.duration(to: onlineDeadline))
        stallWatch = Task { [weak self] in
            do { try await Task.sleep(for: timeout) }
            catch { return }
            self?.handlePlaybackFailure(item)
        }
    }

    private func updateSystemPlayback() {
        guard currentTrack != nil, player.currentItem != nil else { return }
        let rate = player.timeControlStatus == .playing ? player.rate : 0
        if systemPlaybackRate != rate { systemPlaybackRate = rate }
        if rate > 0 {
            if !hasStartedCurrentItem { hasStartedCurrentItem = true }
            if !isPlaying { isPlaying = true }
            if let track = temporary.first { setOnlinePlayback(track.song, .playing) }
        } else if player.timeControlStatus == .paused {
            isPlaying = false
        }
    }

    private func configureAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification] {
            endObservers.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: .main) {
                [weak self] notification in
                let info = notification.userInfo
                let interruption = info?[AVAudioSessionInterruptionTypeKey] as? UInt
                let options = info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let route = info?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if interruption == AVAudioSession.InterruptionType.began.rawValue {
                        let wasPlaying = wantsPlayback
                        pause()
                        resumeAfterInterruption = wasPlaying
                    } else if interruption == AVAudioSession.InterruptionType.ended.rawValue {
                        let resumePlayback = resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                        resumeAfterInterruption = false
                        if resumePlayback { resume() }
                    } else if route == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                        pause()
                    }
                }
            })
        }
        #endif
    }

    private func activateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }
}
