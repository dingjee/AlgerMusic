import AlgerKit
import Combine
import Foundation
import Network

@MainActor
final class AppModel: ObservableObject {
    enum Tab: Hashable { case explore, play, downloads }
    typealias NetworkMode = FFIClient.MiniNetwork

    struct OwnedTrack: Identifiable, Equatable {
        let file: URL
        let song: RemoteSong
        let fromIPad: Bool

        var id: String { file.path }
    }

    struct Source: Identifiable {
        let id: String
        let name: String
    }

    static let builtInSources = [
        Source(id: "netease", name: "网易云官方"), Source(id: "pyncmd", name: "GD 音乐台（网易云）"),
        Source(id: "gdmusic", name: "GD 音乐台"), Source(id: "kugou", name: "酷狗"),
        Source(id: "kuwo", name: "酷我"), Source(id: "migu", name: "咪咕"),
    ]

    @Published var selectedTab: Tab = .play
    @Published private(set) var hasWiFi = false
    @Published private(set) var hasCellular = false
    @Published private(set) var showsWiFiExplore = false
    @Published private(set) var cellularEnabled = false
    @Published private(set) var cellularBytes: UInt64 = 0
    @Published private(set) var isStartingBridge = false
    @Published private(set) var fatalError: String?
    @Published private(set) var downloads: DownloadStore?
    @Published private(set) var ownedTracks: [OwnedTrack] = []
    @Published private(set) var session: SessionSnapshot? {
        didSet {
            if oldValue?.account?.userId != session?.account?.userId ||
                oldValue?.loggedIn != session?.loggedIn {
                followRequest = UUID()
                followMutation = nil
                followedArtists = nil
                followError = nil
            }
        }
    }
    @Published private(set) var followedArtists: [RemoteArtist]?
    @Published private(set) var followError: String?
    @Published private(set) var artistFeedRevision = 0
    @Published private(set) var followMutation: Int64?
    @Published var artistSelection: ArtistSelection?
    @Published private(set) var sourceFlags: [String: Bool] = [:]
    @Published private(set) var playbackMedia: PlaybackMedia?
    @Published private(set) var onlinePlayback: PlayerController.OnlinePlayback?

    let player = PlayerController()
    let toasts = ToastCenter()
    let homeDownloads = HomeDownloadSync()

    var mode: NetworkMode {
        if hasWiFi { return .wifi }
        return hasCellular && cellularEnabled ? .cellular : .offline
    }

    var canUseNetwork: Bool { mode != .offline && mode == bridgeMode && service != nil }
    var canDownload: Bool { mode == .wifi && canUseNetwork }
    var wifiService: BridgeService? { canDownload ? service : nil }

    private let pathMonitor = NWPathMonitor()
    private let networkQueue = DispatchQueue(label: "AlgerMusic.Network")
    private var systemNowPlaying: SystemNowPlaying?
    private let mediaCache = PlaybackMediaCache()
    private var started = false
    private var hasNetworkStatus = false
    private var wifiPresentationUpdate: Task<Void, Never>?
    private var client: FFIClient?
    private var service: BridgeService?
    private var bridgeMode: NetworkMode?
    private var countedAPIBytes: UInt64 = 0
    private var sessionPath: String?
    private var downloadsDirectory: URL?
    private var sharedFolders: [SharedMusicFolder] = []
    private var localScan: Task<Void, Never>?
    private var mediaTask: Task<Void, Never>?
    private var requestedLocalID: String?
    private var networkGeneration = UUID()
    private var followRequest = UUID()

    struct ArtistAccount: Hashable {
        let userID: Int64
        let generation: UUID
    }

    var artistAccount: ArtistAccount? {
        guard canDownload, session?.loggedIn == true, let userID = session?.account?.userId else { return nil }
        return ArtistAccount(userID: userID, generation: networkGeneration)
    }
    private var downloadChanges: AnyCancellable?
    private var trackChanges: AnyCancellable?
    private var playbackErrors: AnyCancellable?
    private var onlinePlaybackChanges: AnyCancellable?
    private var lastOnlineSelection: RemoteSong?
    private var downloadErrors: AnyCancellable?
    private var downloadFailures: AnyCancellable?

    deinit {
        pathMonitor.cancel()
        wifiPresentationUpdate?.cancel()
    }

    func start(sharedFolderData: Data) {
        guard !started else { return }
        started = true
        systemNowPlaying = SystemNowPlaying(
            player: player, artwork: $playbackMedia.map { $0?.cover }.removeDuplicates().eraseToAnyPublisher()
        )
        let preferences = UserDefaults.standard
        cellularBytes = UInt64(preferences.string(forKey: "miniCellularBytes") ?? "") ?? 0
        sourceFlags = preferences.dictionary(forKey: "miniSourceFlags") as? [String: Bool] ?? [:]
        player.setOrder(PlayerController.PlaybackOrder(rawValue: preferences.string(forKey: "miniPlaybackOrder") ?? "") ?? .sequential)
        do {
            downloadsDirectory = try ContainerPaths.downloadsDirectory()
            sessionPath = try ContainerPaths.sessionFile().path
        } catch {
            fatalError = error.localizedDescription
            toasts.show(error, needsAttention: true)
        }
        onlinePlaybackChanges = player.$onlinePlayback.removeDuplicates().sink { [weak self] playback in
            self?.onlinePlayback = playback
        }
        playbackErrors = player.$lastError.compactMap { $0 }.sink { [weak self] error in
            self?.toasts.show(error, level: .error)
        }
        trackChanges = player.$currentTrack.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshPlaybackMedia() }
        }
        updateSharedFolders(sharedFolderData)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let wifi = connected && path.usesInterfaceType(.wifi)
            let cellular = connected && path.usesInterfaceType(.cellular)
            DispatchQueue.main.async {
                guard let self else { return }
                self.updatePath(wifi: wifi, cellular: cellular)
                self.homeDownloads.checkRunningNetwork(isOnWiFi: self.isOnDownloadWiFi)
                Task { await self.syncHomeDownloads() }
            }
        }
        pathMonitor.start(queue: networkQueue)
    }

    private func updatePath(wifi: Bool, cellular: Bool) {
        let initial = !hasNetworkStatus
        let wifiChanged = wifi != hasWiFi
        guard initial || wifiChanged || cellular != hasCellular else { return }
        let previous = mode
        hasNetworkStatus = true
        hasWiFi = wifi
        hasCellular = cellular
        if wifi || !cellular { cellularEnabled = false }
        if initial, wifi, selectedTab == .play { selectedTab = .explore }
        if wifiChanged {
            updateExplorePresentation(wifi: wifi)
        }
        if initial || previous != mode { networkChanged() }
    }

    private func updateExplorePresentation(wifi: Bool) {
        wifiPresentationUpdate?.cancel()
        wifiPresentationUpdate = nil
        if wifi {
            showsWiFiExplore = true
        } else if showsWiFiExplore {
            // Keep Explore stable during short interruptions. Transport permissions
            // still follow the live path immediately.
            wifiPresentationUpdate = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard let self, !Task.isCancelled, !hasWiFi else { return }
                showsWiFiExplore = false
            }
        }
    }

    func setCellularEnabled(_ enabled: Bool) {
        guard hasCellular, !hasWiFi, cellularEnabled != enabled else { return }
        cellularEnabled = enabled
        networkChanged()
    }

    private func networkChanged() {
        networkGeneration = UUID()
        player.stopRemotePlayback()
        session = nil
        refreshPlaybackMedia()
        configureBridge()
    }

    private func configureBridge() {
        guard let sessionPath, !isStartingBridge else { return }
        guard service == nil || mode != bridgeMode else { return }
        let previousClient = client
        let previousCount = countedAPIBytes
        let wasMetered = bridgeMode == .cellular
        client = nil
        service = nil
        bridgeMode = nil
        countedAPIBytes = 0
        isStartingBridge = true
        Task { [weak self] in
            guard let self else { return }
            if let previousClient {
                let finalCount = await Task.detached { previousClient.shutdown() }.value
                if wasMetered, finalCount > previousCount { addTraffic(finalCount - previousCount) }
            }
            let newMode = mode
            do {
                let client = try FFIClient(sessionPath: sessionPath, miniNetwork: newMode)
                let service = BridgeService(client: client)
                let store = DownloadStore(service: service)
                store.startObserving(client: client)
                self.client = client
                self.service = service
                bridgeMode = newMode
                downloads = store
                downloadChanges = store.$tasks.map { tasks in
                    tasks.filter { $0.isDone || $0.isFailed || ($0.status == "queued" && $0.error != nil) }
                }.removeDuplicates().sink { [weak self] _ in
                    self?.refreshLocalQueue()
                    if self?.homeDownloads.pendingCount ?? 0 > 0 {
                        Task { await self?.syncHomeDownloads() }
                    }
                }
                observeDownloadErrors(store)
                fatalError = nil
                isStartingBridge = false
                if newMode == .wifi {
                    try? await service.updateSettings(downloadDirectory: downloadsDirectory?.path)
                    if self.client === client {
                        await refreshSession()
                        refreshPlaybackMedia()
                    }
                }
                await store.refresh()
                await syncHomeDownloads()
            } catch {
                fatalError = error.localizedDescription
                toasts.show(error, needsAttention: true)
                isStartingBridge = false
            }
        }
    }

    private func observeDownloadErrors(_ store: DownloadStore) {
        downloadErrors = store.$lastError.compactMap { $0 }.sink { [weak self] error in
            guard error != FFIClientError.closed.errorDescription else { return }
            self?.toasts.show(error, level: .error)
        }
        downloadFailures = store.$tasks
            .scan((active: Set<Int64>(), error: String?.none)) { previous, tasks in
                let failed = tasks.first { $0.isFailed && previous.active.contains($0.id) }
                return (Set(tasks.filter(\.isActive).map(\.id)), failed?.error)
            }
            .compactMap(\.error)
            .sink { [weak self] error in self?.toasts.show(error, level: .error) }
    }

    func updateSharedFolders(_ data: Data) {
        sharedFolders = (try? JSONDecoder().decode([SharedMusicFolder].self, from: data)) ?? []
        refreshLocalQueue()
    }

    func refreshLocalQueue() {
        localScan?.cancel()
        let downloadsRoot = downloadsDirectory
        let directory = downloadsRoot?.deletingLastPathComponent()
        let folders = sharedFolders
        let scan = Task.detached(priority: .userInitiated) {
            let snapshot = LocalMusicLibrary.scan(documentsDirectory: directory, sharedFolders: folders)
            let transferred = snapshot.owned.compactMap { file in
                downloadsRoot.flatMap { HomeDownloadFiles.track(for: file, in: $0) }.map { (file, $0) }
            }
            return (snapshot, Dictionary(uniqueKeysWithValues: transferred))
        }
        localScan = Task { [weak self] in
            let (snapshot, transferred) = await withTaskCancellationHandler {
                await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            let completed = downloads?.tasks.compactMap { task in
                self.downloads?.localURL(for: task).map { ($0.standardizedFileURL.path, task) }
            } ?? []
            let byPath = Dictionary(completed, uniquingKeysWith: { first, _ in first })
            let owned = snapshot.owned.map { file in
                let task = byPath[file.path]
                let song = transferred[file] ??
                    Self.localSong(filename: file.deletingPathExtension().lastPathComponent, task: task)
                return OwnedTrack(file: file, song: song, fromIPad: transferred[file] != nil)
            }
            if ownedTracks != owned { ownedTracks = owned }
            let items = owned.map { PlayerController.QueueItem.local($0.song, url: $0.file) }
                + snapshot.shared.map(PlayerController.QueueItem.sharedFile)
            player.prepareLocalQueue(items)
            if let id = requestedLocalID {
                requestedLocalID = nil
                if let index = player.queue.firstIndex(where: { $0.localID == id }) {
                    player.play(at: index)
                } else {
                    toasts.show("找不到可播放的本地文件", level: .warning)
                }
            }
        }
    }

    func setPlaybackOrder(_ order: PlayerController.PlaybackOrder) {
        player.setOrder(order)
        UserDefaults.standard.set(order.rawValue, forKey: "miniPlaybackOrder")
    }

    func playShared(_ files: [SharedMusicFile], _ index: Int) {
        guard files.indices.contains(index) else { return }
        playFromLocalQueue(id: files[index].id)
    }

    func playDownload(_ task: DownloadTask) {
        guard let url = downloads?.localURL(for: task) else {
            refreshLocalQueue()
            toasts.show("本地文件已移走或删除，请重新下载", level: .warning)
            return
        }
        playFromLocalQueue(id: url.standardizedFileURL.path)
    }

    func playOwned(_ track: OwnedTrack) {
        guard FileManager.default.fileExists(atPath: track.file.path) else {
            refreshLocalQueue()
            toasts.show("找不到可播放的本地文件", level: .warning)
            return
        }
        playFromLocalQueue(id: track.id)
    }

    func deleteOwned(_ track: OwnedTrack) {
        guard let directory = downloadsDirectory?.deletingLastPathComponent() else { return }
        do {
            try DownloadStore.deleteOwnedFile(at: track.file, in: directory)
            didDeleteOwnedFile(track.file)
        } catch {
            toasts.show(error, needsAttention: true)
        }
    }

    private func didDeleteOwnedFile(_ file: URL) {
        let id = file.standardizedFileURL.path
        if requestedLocalID == id { requestedLocalID = nil }
        player.removeDeletedLocalTrack(id: id)
        ownedTracks.removeAll { $0.id == id }
        refreshLocalQueue()
    }

    func deleteDownload(_ task: DownloadTask) -> Bool {
        guard let store = downloads, let directory = downloadsDirectory,
              !task.isActive, store.tasks.contains(task) else {
            toasts.show("下载记录已变更，请重试", level: .warning)
            return false
        }
        do {
            let file = store.localURL(for: task)
            try store.deleteDownloadedFile(for: task, in: directory)
            if let file { didDeleteOwnedFile(file) }
            else { refreshLocalQueue() }
            return true
        } catch {
            toasts.show(error, needsAttention: true)
            return false
        }
    }

    private func playFromLocalQueue(id: String) {
        player.restoreLocalTrack(id: id)
        if let index = player.queue.firstIndex(where: { $0.localID == id }) {
            requestedLocalID = nil
            player.play(at: index)
        } else {
            requestedLocalID = id
            refreshLocalQueue()
        }
    }

    func search(_ keywords: String) async throws -> (songs: [RemoteSong], total: Int)? {
        guard canUseNetwork, let service, let client else { return nil }
        let generation = networkGeneration
        let metered = mode == .cellular
        defer { if metered { accountTraffic(from: client) } }
        do {
            let result = try await service.searchSongs(keywords: keywords, limit: metered ? 15 : 50)
            return generation == networkGeneration ? result : nil
        } catch {
            guard generation == networkGeneration else { return nil }
            throw error
        }
    }

    @discardableResult
    func playTemporarily(_ songs: [RemoteSong]) -> Bool {
        guard canUseNetwork else {
            toasts.show(hasWiFi ? "音源正在连接，请稍后重试" : "请连接 Wi-Fi", level: .warning)
            return false
        }
        requestedLocalID = nil
        if songs.count == 1, onlinePlayback?.songID == songs[0].id, onlinePlayback?.stage == .paused {
            player.resume()
            return true
        }
        let generation = networkGeneration
        return player.enqueueTemporaryCandidates(songs, deduplicate: true) { [weak self] song in
            guard let self, generation == networkGeneration else { throw CancellationError() }
            lastOnlineSelection = song
            return try await resolveTemporary(song)
        }
    }

    func retryOnlinePlayback() {
        if let lastOnlineSelection { playTemporarily([lastOnlineSelection]) }
    }

    private func resolveTemporary(_ song: RemoteSong) async throws -> [PlayerController.TemporaryAudio] {
        guard canUseNetwork, let service, let client else { throw CancellationError() }
        if mode == .cellular {
            let generation = networkGeneration
            defer { accountTraffic(from: client) }
            let enabled = Set(Self.builtInSources.filter(sourceEnabled).map(\.id))
            let previews = CellularPreview()
            let canUseFallback = enabled.contains("pyncmd")
            if enabled.contains("netease") {
                do {
                    let response = try await service.callDictionary("mini.preview", params: ["id": song.id])
                    guard generation == networkGeneration, !Task.isCancelled else { throw CancellationError() }
                    let url = try audioURL(response["url"] as? String)
                    let file = try await previews.load(from: url, count: addTraffic)
                    return [.init(url: file, sourceLabel: "标准音质试听", preview: true)]
                } catch {
                    guard canUseFallback, generation == networkGeneration, !Task.isCancelled else { throw error }
                }
            }
            guard canUseFallback else {
                throw FFIClientError.bridge(code: "PreviewUnavailable", message: "请启用网易云官方或 GD 音乐台（网易云）音源")
            }
            let url = try await previews.lookupFallback(songID: song.id, count: addTraffic)
            guard generation == networkGeneration, !Task.isCancelled else { throw CancellationError() }
            let file = try await previews.load(from: url, count: addTraffic)
            return [.init(url: file, sourceLabel: "标准音质试听", preview: true)]
        }
        let candidates = try await service.resolveCandidates(song: song, excluding: excludedSources)
        return candidates.compactMap { candidate in
            guard let url = try? audioURL(candidate.url) else { return nil }
            return .init(url: url, sourceLabel: candidate.sourceLabel)
        }
    }

    private func audioURL(_ string: String?) throws -> URL {
        guard let string, let url = URL(string: string), ["https", "http"].contains(url.scheme ?? "") else {
            throw FFIClientError.bridge(code: "InvalidURL", message: "音源地址无效")
        }
        return url
    }

    private func accountTraffic(from source: FFIClient) {
        guard client === source else { return }
        let bytes = source.networkBytes
        if bytes > countedAPIBytes {
            addTraffic(bytes - countedAPIBytes)
            countedAPIBytes = bytes
        }
    }

    private func addTraffic(_ bytes: UInt64) {
        guard bytes > 0 else { return }
        cellularBytes += bytes
        UserDefaults.standard.set(String(cellularBytes), forKey: "miniCellularBytes")
    }

    func isOnDownloadWiFi() -> Bool {
        let path = pathMonitor.currentPath
        return path.status == .satisfied && path.usesInterfaceType(.wifi)
    }

    @discardableResult
    func syncHomeDownloads(waitForBridge: Bool = false) async -> Bool {
        guard homeDownloads.isReceiving else { return false }
        if waitForBridge {
            for _ in 0..<50 {
                if wifiService != nil || (hasNetworkStatus && !hasWiFi) { break }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return false }
            }
        }
        guard let service = wifiService, let downloads, let directory = downloadsDirectory else {
            if waitForBridge, hasWiFi && !Task.isCancelled {
                toasts.show("下载服务暂不可用，请稍后重试", level: .warning)
            }
            return false
        }
        let saved = await homeDownloads.sync(with: service, store: downloads, downloads: directory,
                                              excluding: excludedSources, isOnWiFi: isOnDownloadWiFi)
        if saved { refreshLocalQueue() }
        return saved
    }

    func download(song: RemoteSong) async -> Bool {
        guard canDownload, let downloads else { return false }
        if downloads.tasks.contains(where: { $0.id == song.id && downloads.localURL(for: $0) != nil }) ||
            (downloadsDirectory.flatMap { homeDownloads.files.existingURL(for: song, in: $0) } != nil) {
            toasts.show("此曲目已下载", level: .success)
            return false
        }
        guard homeDownloads.reserve(song.id) else { return false }
        defer { homeDownloads.release(song.id) }
        return await downloads.enqueue(song: song, directory: downloadsDirectory?.path, excluding: excludedSources)
    }

    func retryDownload(id: Int64) async {
        guard canDownload, homeDownloads.reserve(id) else { return }
        defer { homeDownloads.release(id) }
        await downloads?.retry(id: id, excluding: excludedSources)
    }

    func refreshSession() async {
        guard let service = wifiService else { return }
        let snapshot = try? await service.sessionSnapshot()
        guard wifiService === service else { return }
        session = snapshot
    }

    func completeLogin(cookie: String) async -> Bool {
        guard let service = wifiService else { return false }
        do {
            try await service.setCookie(cookie)
            await refreshSession()
            return wifiService === service && session?.loggedIn == true
        } catch { return false }
    }

    func signOut() async throws {
        guard let service = wifiService else { return }
        _ = try await service.logout()
        await refreshSession()
    }

    var artistConnectivity: UUID? { canUseNetwork ? networkGeneration : nil }

    func readArtistCatalog<T>(_ read: (BridgeService) async throws -> T) async throws -> T {
        guard let generation = artistConnectivity, let service, let client else {
            throw URLError(.notConnectedToInternet)
        }
        let metered = mode == .cellular
        defer { if metered { accountTraffic(from: client) } }
        let result = try await read(service)
        guard artistConnectivity == generation, !Task.isCancelled else { throw CancellationError() }
        return result
    }

    func refreshArtistExplore() async {
        guard let account = artistAccount else { return }
        await refreshFollowedArtists()
        if artistAccount == account { artistFeedRevision += 1 }
    }

    func refreshFollowedArtists() async {
        guard let account = artistAccount, let service = wifiService, followMutation == nil else { return }
        let ticket = UUID()
        followRequest = ticket
        followError = nil
        do {
            let artists = try await service.followedArtists()
            guard !Task.isCancelled, artistAccount == account, followRequest == ticket else { return }
            followedArtists = artists
        } catch {
            guard !Task.isCancelled, artistAccount == account, followRequest == ticket else { return }
            followError = DownloadStore.describe(error)
        }
    }

    func toggleArtistFollow(_ artist: RemoteArtist) async {
        guard let account = artistAccount, let service = wifiService,
              let followedArtists, followMutation == nil else { return }
        let follow = !followedArtists.contains { $0.id == artist.id }
        followRequest = UUID()
        followMutation = artist.id
        defer { if artistAccount == account { followMutation = nil } }
        do {
            try await service.setFollowed(follow, artistID: artist.id, userID: account.userID)
            guard artistAccount == account else { return }
            self.followedArtists = follow ? [artist] + followedArtists : followedArtists.filter { $0.id != artist.id }
        } catch {
            guard artistAccount == account else { return }
            toasts.show(error)
        }
    }

    func sourceEnabled(_ source: Source) -> Bool {
        sourceFlags[source.id] ?? (source.id == "netease" || (session?.sources ?? ["pyncmd", "gdmusic", "kugou"]).contains(source.id))
    }

    func setSource(_ source: Source, enabled: Bool) {
        sourceFlags[source.id] = enabled
        UserDefaults.standard.set(sourceFlags, forKey: "miniSourceFlags")
    }

    private var excludedSources: [String] { Self.builtInSources.filter { !sourceEnabled($0) }.map(\.id) }

    private func refreshPlaybackMedia() {
        mediaTask?.cancel()
        playbackMedia = nil
        guard let track = player.currentTrack else { return }
        let localURL = player.currentLocalURL
        let service = wifiService
        mediaTask = Task { [weak self] in
            guard let self else { return }
            await mediaCache.load(track, localURL: localURL, service: service) { [weak self] media in
                guard let self, !Task.isCancelled, player.currentTrack == track else { return }
                playbackMedia = media
            }
        }
    }

    private static func localSong(filename: String, task: DownloadTask?) -> RemoteSong {
        RemoteSong(
            id: task?.id ?? 0, name: task?.name ?? filename,
            artists: task.map { [RemoteArtist(id: 0, name: $0.artist)] } ?? [],
            album: RemoteAlbum(id: 0, name: "本地下载", picUrl: ""), durationMs: task?.durationMs ?? 0
        )
    }
}
