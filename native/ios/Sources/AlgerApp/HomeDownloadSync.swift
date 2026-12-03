import AlgerKit
import Combine
import UIKit

@MainActor
final class HomeDownloadSync: ObservableObject {
    private static let receivingKey = "homeDownloadsReceiving"

    @Published private(set) var isReceiving: Bool
    @Published private(set) var currentSong: String?
    @Published private(set) var songErrors: [Int64: String] = [:]
    @Published private(set) var isConfiguring = false
    @Published private(set) var isSyncing = false
    @Published private(set) var pendingCount: Int?
    @Published private(set) var message: String?

    private lazy var cloud = HomeDownloadCloud()
    let files = HomeDownloadFiles()
    private var work: Task<Bool, Never>?
    private var refreshRequested = false
    private var reservedSongs: Set<Int64> = []

    let isPhone = UIDevice.current.userInterfaceIdiom == .phone
    let isPad = UIDevice.current.userInterfaceIdiom == .pad

    private var deviceID: String {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: "homeDownloadDeviceID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "homeDownloadDeviceID")
        return id
    }

    init() {
        let defaults = UserDefaults.standard
        let legacyKey = "homeDownloadWiFi"
        if defaults.object(forKey: Self.receivingKey) == nil {
            defaults.set(defaults.string(forKey: legacyKey) != nil, forKey: Self.receivingKey)
        }
        isReceiving = defaults.bool(forKey: Self.receivingKey)
        defaults.removeObject(forKey: legacyKey)
    }

    func configure(isOnWiFi: () -> Bool) async -> Bool {
        guard isPhone, !isReceiving, !isConfiguring else { return false }
        isConfiguring = true
        defer { isConfiguring = false }
        message = nil
        do {
            guard isOnWiFi() else { throw HomeDownloadError.wrongNetwork }
            try await cloud.registerPhone(deviceID)
            UserDefaults.standard.set(true, forKey: Self.receivingKey)
            isReceiving = true
            pendingCount = nil
            UIApplication.shared.registerForRemoteNotifications()
            MiniAppDelegate.scheduleHomeRefresh()
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func stopReceiving() async {
        guard !isConfiguring else { return }
        isConfiguring = true
        defer { isConfiguring = false }
        work?.cancel()
        _ = await work?.value
        do {
            try await cloud.stopReceiving(deviceID)
            UserDefaults.standard.set(false, forKey: Self.receivingKey)
            isReceiving = false
            pendingCount = nil
            songErrors = [:]
            message = nil
            MiniAppDelegate.cancelHomeRefresh()
        } catch {
            message = error.localizedDescription
        }
    }

    func send(_ song: RemoteSong) async throws {
        guard isPad else { return }
        try await cloud.send(song)
    }

    func checkRunningNetwork(isOnWiFi: () -> Bool) {
        if !isOnWiFi() { work?.cancel() }
    }

    func reserve(_ songID: Int64) -> Bool {
        reservedSongs.insert(songID).inserted
    }

    func release(_ songID: Int64) {
        reservedSongs.remove(songID)
    }

    func sync(
        with service: BridgeService,
        store: DownloadStore,
        downloads: URL,
        excluding sources: [String],
        isOnWiFi: @escaping () -> Bool
    ) async -> Bool {
        guard isPhone, isReceiving, !isConfiguring, isOnWiFi(), !Task.isCancelled else { return false }
        if let work {
            if work.isCancelled {
                let saved = await work.value
                let resumed = await sync(with: service, store: store, downloads: downloads,
                                         excluding: sources, isOnWiFi: isOnWiFi)
                return saved || resumed
            }
            refreshRequested = true
            return await work.value
        }
        let task = Task { @MainActor in
            defer { work = nil }
            var downloaded = false
            repeat {
                refreshRequested = false
                if await receive(with: service, store: store, downloads: downloads, excluding: sources, isOnWiFi: isOnWiFi) {
                    downloaded = true
                }
            } while refreshRequested && !Task.isCancelled
            return downloaded
        }
        work = task
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "Home music downloads") {
            task.cancel()
            if background != .invalid {
                UIApplication.shared.endBackgroundTask(background)
                background = .invalid
            }
        }
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        return await task.value
    }

    func cancel() {
        work?.cancel()
    }

    private func receive(
        with service: BridgeService,
        store: DownloadStore,
        downloads: URL,
        excluding sources: [String],
        isOnWiFi: () -> Bool
    ) async -> Bool {
        isSyncing = true
        defer {
            isSyncing = false
            currentSong = nil
        }
        var downloaded = false
        do {
            try verifyNetwork(isOnWiFi: isOnWiFi)
            let incoming = try await cloud.requests(for: deviceID)
            pendingCount = incoming.count
            let incomingIDs = Set(incoming.map { $0.song.id })
            songErrors = songErrors.filter { incomingIDs.contains($0.key) }
            message = nil
            for request in incoming {
                try verifyNetwork(isOnWiFi: isOnWiFi)
                let song = request.song
                guard reserve(song.id) else { continue }
                defer { release(song.id) }
                currentSong = song.name
                do {
                    let existing = try await service.downloadTasks().first { $0.id == song.id }
                    var hasAudio = false
                    if let local = existing.flatMap(store.localURL) {
                        hasAudio = await HomeDownloadFiles.isCompleteAudio(local, songDuration: song.durationSeconds)
                    }
                    if !hasAudio, let local = files.existingURL(for: song, in: downloads) {
                        hasAudio = await HomeDownloadFiles.isCompleteAudio(local, songDuration: song.durationSeconds)
                    }
                    if !hasAudio {
                        if let existing, existing.isActive, existing.error == nil { continue }
                        let candidates = try await service.resolveDownloadCandidates(song: song, excluding: sources)
                        try await files.download(song, candidates: candidates, in: downloads) {
                            try self.verifyNetwork(isOnWiFi: isOnWiFi)
                        }
                        downloaded = true
                    }
                    try verifyNetwork(isOnWiFi: isOnWiFi)
                    try await cloud.acknowledge(request)
                    pendingCount = (pendingCount ?? 1) - 1
                    songErrors.removeValue(forKey: song.id)
                } catch {
                    try verifyNetwork(isOnWiFi: isOnWiFi)
                    songErrors[song.id] = "\(song.name) · \(error.localizedDescription)"
                }
            }
        } catch is CancellationError {
            // The CloudKit request remains available for the next sync.
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
        return downloaded
    }

    private func verifyNetwork(isOnWiFi: () -> Bool) throws {
        try Task.checkCancellation()
        guard isReceiving, isOnWiFi() else { throw HomeDownloadError.wrongNetwork }
    }
}
