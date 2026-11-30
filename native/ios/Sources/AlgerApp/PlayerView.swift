import AlgerKit
import SwiftUI
import UIKit

struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var player: PlayerController
    @State private var showsQueue = false
    @State private var showsLyrics = false
    @State private var artwork: UIImage?

    init(player: PlayerController) {
        self.player = player
    }

    var body: some View {
        let tracks = player.upcomingTracks(limit: 9)
        let lyrics = model.playbackMedia?.lyrics.flatMap { $0.isEmpty ? nil : $0 }
        let hasQueue = !tracks.isEmpty
        let queueVisible = hasQueue && showsQueue
        NavigationStack {
            VStack(spacing: 14) {
                if queueVisible {
                    upcomingList(tracks)
                } else {
                    trackDetails
                    if showsLyrics, let lyrics {
                        LyricsPanel(lyrics: lyrics, elapsed: player.elapsed)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, lyrics != nil && (queueVisible || showsLyrics) ? 56 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background { coverBackground }
            .overlay(alignment: .bottomTrailing) {
                if lyrics != nil {
                    Button {
                        showsLyrics.toggle()
                        if showsLyrics { showsQueue = false }
                    } label: {
                        ElderUI.roundIcon("quote.bubble", isSelected: showsLyrics)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("歌词")
                    .accessibilityValue(showsLyrics ? "已开启" : "已关闭")
                    .padding(.trailing, 20)
                    .padding(.bottom, 12)
                }
            }
            .navigationTitle("正在播放")
            .toolbar {
                if hasQueue {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showsQueue.toggle()
                            if showsQueue { showsLyrics = false }
                        } label: {
                            ElderUI.roundIcon("list.bullet", isSelected: showsQueue)
                        }
                        .accessibilityLabel("播放列表")
                        .accessibilityValue(showsQueue ? "已开启" : "已关闭")
                    }
                }
            }
            .onAppear { updateArtwork(model.playbackMedia?.cover) }
            .onChange(of: model.playbackMedia?.cover) { updateArtwork($0) }
            .onChange(of: hasQueue) { available in
                if !available { showsQueue = false }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                playbackControls
            }
        }
    }

    private func updateArtwork(_ data: Data?) {
        artwork = data.flatMap { UIImage(data: $0) }
    }

    @ViewBuilder
    private var coverBackground: some View {
        if let artwork {
            GeometryReader { proxy in
                let background = Color(uiColor: .systemBackground)
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height * 0.7, alignment: .bottom)
                    .clipped()
                    .overlay {
                        LinearGradient(
                            colors: [background, background.opacity(showsQueue || showsLyrics ? 0.82 : 0.45)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
            .accessibilityHidden(true)
        }
    }

    private var title: String {
        if let playing = player.nowPlaying { return playing.title }
        if player.temporaryCount > 0 { return "正在加载曲目…" }
        if let index = player.currentIndex, player.queue.indices.contains(index) { return player.queue[index].title }
        return "本地没有可播放曲目"
    }

    private var trackDetails: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 28, weight: .bold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
            if let song = player.currentTrack?.song {
                let artists = model.playbackMedia?.localArtist.map { [RemoteArtist(id: 0, name: $0)] } ?? song.artists
                TrackArtistLink(songID: song.id, artists: artists, font: ElderUI.rowTitleFont)
            }
            if let label = player.nowPlaying?.sourceLabel, !label.isEmpty {
                Text(label).font(ElderUI.captionFont).foregroundStyle(.secondary)
            }
            if player.temporaryCount > 0 {
                Text("临时曲目 \(player.temporaryCount) 首").font(ElderUI.captionFont).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func upcomingList(_ tracks: [PlayerController.QueueItem]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text("接下来").font(.headline).padding(.bottom, 8)
                ForEach(tracks.indices, id: \.self) { index in
                    let track = tracks[index]
                    if let id = track.localID {
                        Button {
                            if let index = player.queue.firstIndex(where: { $0.localID == id }) {
                                player.play(at: index)
                            }
                        } label: {
                            queueRow(track, icon: "music.note")
                        }
                        .buttonStyle(.plain)
                    } else {
                        queueRow(track, icon: "play.circle")
                    }
                    Divider()
                }
            }
        }
    }

    private func queueRow(_ track: PlayerController.QueueItem, icon: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title).font(ElderUI.rowTitleFont).lineLimit(2)
                if !track.song.artistText.isEmpty {
                    Text(track.song.artistText).font(ElderUI.captionFont).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var playbackControls: some View {
        VStack(spacing: 8) {
            Picker("本地播放顺序", selection: Binding(
                get: { player.order }, set: model.setPlaybackOrder
            )) {
                Text("顺序播放").tag(PlayerController.PlaybackOrder.sequential)
                Text("随机播放").tag(PlayerController.PlaybackOrder.shuffled)
            }
            .pickerStyle(.segmented)

            ProgressView(value: progress)
            HStack {
                Text(format(player.elapsed))
                Spacer()
                Text(format(player.duration))
            }
            .font(ElderUI.captionFont)
            .monospacedDigit()
            .foregroundStyle(.secondary)

            HStack(spacing: 24) {
                Button { player.playPrevious() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 34))
                        .frame(width: 52, height: 64)
                }
                .accessibilityLabel("上一首")
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 64))
                        .frame(width: 64, height: 64)
                }
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
                Button { player.playNext() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 34))
                        .frame(width: 52, height: 64)
                }
                .accessibilityLabel("下一首")
            }
            .buttonStyle(.plain)
            .disabled(player.queue.isEmpty && player.temporaryCount == 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var progress: Double {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, player.elapsed / player.duration))
    }

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct LyricsPanel: View {
    let lyrics: PlaybackLyrics
    let elapsed: Double

    var body: some View {
        let active = lyrics.currentLineIndex(at: elapsed)
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(lyrics.lines.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(lyrics.lines[index].text)
                                .font(ElderUI.rowTitleFont.weight(index == active ? .bold : .regular))
                            if let translation = lyrics.lines[index].translation {
                                Text(translation).font(ElderUI.captionFont)
                            }
                        }
                        .foregroundStyle(index == active || !lyrics.isSynced ? .primary : .secondary)
                        .accessibilityAddTraits(index == active ? .isSelected : [])
                        .id(index)
                    }
                }
            }
            .onAppear { if let active { reader.scrollTo(active, anchor: .center) } }
            .onChange(of: active) { index in
                if let index { withAnimation { reader.scrollTo(index, anchor: .center) } }
            }
        }
    }
}
