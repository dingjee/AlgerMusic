import AlgerKit
import Combine
import MediaPlayer
import NowPlaying
import Observation
import UIKit

@MainActor
final class SystemNowPlaying {
    struct Snapshot: Equatable {
        let track: PlayerController.QueueItem
        let artwork: Data?
        let duration: Double
        let elapsed: Double
        let rate: Float
        let timestamp: Date

        var id: String { track.localID ?? "netease-\(track.song.id)" }
    }

    private let player: PlayerController
    private let publish: (Snapshot?) -> Void
    private var observers = Set<AnyCancellable>()
    private var previous: Snapshot?

    init(player: PlayerController, artwork: AnyPublisher<Data?, Never>) {
        self.player = player
        if #available(iOS 27, *) {
            let session = ModernNowPlaying(player: player)
            publish = { session.update($0) }
        } else {
            let session = LegacyNowPlaying(player: player)
            publish = { session.update($0) }
        }
        let states = Publishers.MergeMany(
            player.$currentTrack.map { _ in () }.eraseToAnyPublisher(),
            player.$hasStartedCurrentItem.map { _ in () }.eraseToAnyPublisher(),
            player.$systemPlaybackRate.map { _ in () }.eraseToAnyPublisher(),
            player.$duration.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            player.$elapsed.map { _ in () }.eraseToAnyPublisher()
        )
        states.combineLatest(artwork)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, artwork in self?.refresh(artwork: artwork) }
            .store(in: &observers)
    }

    private func refresh(artwork: Data?) {
        guard player.hasStartedCurrentItem, let track = player.currentTrack else {
            if previous != nil {
                previous = nil
                publish(nil)
            }
            return
        }
        let now = Date()
        let snapshot = Snapshot(track: track, artwork: artwork, duration: player.duration,
                                elapsed: player.elapsed, rate: player.systemPlaybackRate, timestamp: now)
        if let previous, previous.track == snapshot.track, previous.artwork == snapshot.artwork,
           previous.duration == snapshot.duration, previous.rate == snapshot.rate {
            let predicted = previous.elapsed + now.timeIntervalSince(previous.timestamp) * Double(previous.rate)
            if abs(snapshot.elapsed - predicted) < (snapshot.rate == 0 ? 0.2 : 0.85) { return }
        }
        previous = snapshot
        publish(snapshot)
    }
}

@available(iOS 27, *)
@Observable
@MainActor
private final class ModernNowPlaying: MediaSessionRepresentable {
    let id = "alger-mini"
    private weak var player: PlayerController?
    private var snapshot: SystemNowPlaying.Snapshot?
    @ObservationIgnored private var session: MediaSession<ModernNowPlaying>?
    @ObservationIgnored private var activation: Task<Void, Never>?

    init(player: PlayerController) { self.player = player }

    var content: (any MediaContentRepresentable)? {
        guard let snapshot else { return nil }
        let song = snapshot.track.song
        let artwork = snapshot.artwork.map { data in
            Artwork(id: snapshot.id) { _ in try ArtworkRepresentation(data: data) }
        }
        return MusicContent(
            id: snapshot.id, songTitle: song.name, artistName: song.artistText,
            albumName: song.album.name, type: .audio,
            duration: snapshot.duration > 0 ? .finite(snapshot.duration) : nil, artwork: artwork
        )
    }

    var playbackSnapshot: MediaPlaybackSnapshot? {
        guard let snapshot else { return nil }
        return MediaPlaybackSnapshot(
            state: snapshot.rate > 0 ? .playing(rate: snapshot.rate) : .paused,
            elapsedTime: snapshot.elapsed, timestamp: snapshot.timestamp
        )
    }

    var commands: [MediaCommand] {
        guard let snapshot else { return [] }
        var commands: [MediaCommand] = [
            .play { [weak self] in self?.player?.resume() },
            .pause { [weak self] in self?.player?.pause() },
            .previous { [weak self] in self?.player?.playPrevious() },
            .next { [weak self] in self?.player?.playNext() },
        ]
        if snapshot.duration > 0 {
            commands.append(.seekToPosition { [weak self] position in self?.player?.seek(to: position) })
        }
        return commands
    }

    func update(_ snapshot: SystemNowPlaying.Snapshot?) {
        self.snapshot = snapshot
        if snapshot == nil {
            activation?.cancel()
            activation = nil
            session = nil
        } else if session == nil {
            let session = MediaSession(self)
            self.session = session
            activation = Task { [weak self, weak session] in
                guard let session else { return }
                do { try await session.requestToBecomeApplicationPrimary() }
                catch {
                    guard let self, self.session === session, !Task.isCancelled else { return }
                    self.session = nil
                }
            }
        }
    }
}

@MainActor
private final class LegacyNowPlaying {
    private let commands = MPRemoteCommandCenter.shared()
    private var targets: [(MPRemoteCommand, Any)] = []

    init(player: PlayerController) {
        register(commands.playCommand) { [weak player] _ in player?.resume() }
        register(commands.pauseCommand) { [weak player] _ in player?.pause() }
        register(commands.togglePlayPauseCommand) { [weak player] _ in player?.togglePlayPause() }
        register(commands.previousTrackCommand) { [weak player] _ in player?.playPrevious() }
        register(commands.nextTrackCommand) { [weak player] _ in player?.playNext() }
        register(commands.changePlaybackPositionCommand) { [weak player] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent {
                player?.seek(to: event.positionTime)
            }
        }
        update(nil)
    }

    deinit {
        for (command, target) in targets { command.removeTarget(target) }
    }

    private func register(_ command: MPRemoteCommand, action: @escaping @MainActor (MPRemoteCommandEvent) -> Void) {
        let target = command.addTarget { event in
            Task { @MainActor in action(event) }
            return .success
        }
        targets.append((command, target))
    }

    func update(_ snapshot: SystemNowPlaying.Snapshot?) {
        for (command, _) in targets { command.isEnabled = snapshot != nil }
        commands.changePlaybackPositionCommand.isEnabled = (snapshot?.duration ?? 0) > 0
        let center = MPNowPlayingInfoCenter.default()
        guard let snapshot else {
            center.nowPlayingInfo = nil
            return
        }
        let song = snapshot.track.song
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.name, MPMediaItemPropertyArtist: song.artistText,
            MPMediaItemPropertyAlbumTitle: song.album.name,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.rate,
        ]
        if snapshot.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = snapshot.duration }
        if let data = snapshot.artwork, let image = UIImage(data: data) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        center.nowPlayingInfo = info
    }
}
