import AlgerKit
import Combine
import CoreLocation
import NetworkExtension
import UIKit

@MainActor
final class HomeDownloadSync: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var homeNetwork = UserDefaults.standard.string(forKey: "homeDownloadWiFi")
    @Published private(set) var isConfiguring = false
    @Published private(set) var isSyncing = false
    @Published private(set) var pendingCount: Int?
    @Published private(set) var message: String?

    private let location = CLLocationManager()
    private lazy var cloud = HomeDownloadCloud()
    let files = HomeDownloadFiles()
    private var authorization: CheckedContinuation<Void, Never>?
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

    override init() {
        super.init()
        location.delegate = self
    }

    func configure(isOnWiFi: () -> Bool) async -> Bool {
        guard isPhone, !isConfiguring else { return false }
        isConfiguring = true
        defer { isConfiguring = false }
        message = nil
        do {
            guard isOnWiFi() else { throw HomeDownloadError.wrongNetwork }
            if location.authorizationStatus == .notDetermined {
                await withCheckedContinuation {
                    authorization = $0
                    location.requestWhenInUseAuthorization()
                }
            }
            let network = try await currentNetwork(isOnWiFi: isOnWiFi)
            try await cloud.registerPhone(deviceID)
            work?.cancel()
            _ = await work?.value
            UserDefaults.standard.set(network, forKey: "homeDownloadWiFi")
            homeNetwork = network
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
        do {
            try await cloud.stopReceiving(deviceID)
            UserDefaults.standard.removeObject(forKey: "homeDownloadWiFi")
            homeNetwork = nil
            pendingCount = nil
            message = nil
            MiniAppDelegate.cancelHomeRefresh()
        } catch {
            message = error.localizedDescription
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_: CLLocationManager) {
        Task { @MainActor in
            guard location.authorizationStatus != .notDetermined else { return }
            authorization?.resume()
            authorization = nil
        }
    }

    func send(_ song: RemoteSong) async throws {
        guard isPad else { return }
        try await cloud.send(song)
    }

    func checkRunningNetwork(isOnWiFi: () -> Bool) async {
        guard let work else { return }
        do { try await verifyNetwork(isOnWiFi: isOnWiFi) }
        catch { work.cancel() }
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
        guard isPhone, homeNetwork != nil, !isConfiguring else { return false }
        if let work {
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
        defer { isSyncing = false }
        var downloaded = false
        do {
            try await verifyNetwork(isOnWiFi: isOnWiFi)
            let incoming = try await cloud.requests(for: deviceID)
            pendingCount = incoming.count
            message = nil
            for request in incoming {
                try await verifyNetwork(isOnWiFi: isOnWiFi)
                let song = request.song
                guard reserve(song.id) else { continue }
                defer { release(song.id) }
                let existing = try await service.downloadTasks().first { $0.id == song.id }
                let local = existing.flatMap(store.localURL)
                if local == nil, !files.contains(song, in: downloads) {
                    if let existing, existing.isActive, existing.error == nil { continue }
                    do {
                        let candidates = try await service.resolveDownloadCandidates(song: song, excluding: sources)
                        try await files.download(song, candidates: candidates, in: downloads) {
                            try await self.verifyNetwork(isOnWiFi: isOnWiFi)
                        }
                        downloaded = true
                    } catch {
                        try await verifyNetwork(isOnWiFi: isOnWiFi)
                        message = "\(song.name) · \(error.localizedDescription)"
                        continue
                    }
                }
                try await verifyNetwork(isOnWiFi: isOnWiFi)
                try await cloud.acknowledge(request)
                pendingCount = (pendingCount ?? 1) - 1
            }
        } catch is CancellationError {
            // The durable CloudKit request can be resumed at the next sync.
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
        return downloaded
    }

    private func currentNetwork(isOnWiFi: () -> Bool) async throws -> String {
        guard isOnWiFi() else { throw HomeDownloadError.wrongNetwork }
        guard [.authorizedAlways, .authorizedWhenInUse].contains(location.authorizationStatus),
              location.accuracyAuthorization == .fullAccuracy
        else { throw HomeDownloadError.wifiPermission }
        guard let network = await NEHotspotNetwork.fetchCurrent(), isOnWiFi() else {
            throw HomeDownloadError.wrongNetwork
        }
        return network.ssid
    }

    private func verifyNetwork(isOnWiFi: () -> Bool) async throws {
        try Task.checkCancellation()
        guard let homeNetwork, try await currentNetwork(isOnWiFi: isOnWiFi) == homeNetwork else {
            throw HomeDownloadError.wrongNetwork
        }
        try Task.checkCancellation()
    }
}
