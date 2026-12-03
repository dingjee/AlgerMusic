import AlgerKit
import SwiftUI
import UIKit

struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.miniLayout) private var layout
    @Environment(\.dynamicTypeSize) private var textSize
    @ObservedObject private var player: PlayerController
    @State private var showsQueue = false
    @State private var showsLyrics = false
    @State private var tabletDetail: Detail?
    @State private var artwork: UIImage?

    private enum Detail: Hashable {
        case track, lyrics, queue

        var label: LocalizedStringKey {
            switch self {
            case .track: return "曲目"
            case .lyrics: return "歌词"
            case .queue: return "接下来"
            }
        }
    }

    init(player: PlayerController) {
        self.player = player
    }

    var body: some View {
        let tracks = player.upcomingEntries(limit: 9)
        let lyrics = model.playbackMedia?.lyrics.flatMap { $0.isEmpty ? nil : $0 }
        NavigationStack {
            Group {
                if layout == .phone {
                    phonePlayer(tracks: tracks, lyrics: lyrics)
                } else {
                    tabletPlayer(tracks: tracks, lyrics: lyrics)
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .navigationTitle("正在播放")
            .onAppear { updateArtwork(model.playbackMedia?.cover) }
            .onChange(of: model.playbackMedia?.cover) { updateArtwork($0) }
        }
    }

    private func phonePlayer(tracks: [PlayerController.UpcomingTrack], lyrics: PlaybackLyrics?) -> some View {
        let queueVisible = !tracks.isEmpty && showsQueue
        return Group {
            if queueVisible {
                List {
                    Section("接下来") { queueRows(tracks) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                VStack(spacing: 14) {
                    trackDetails
                    if showsLyrics, let lyrics {
                        LyricsPanel(lyrics: lyrics, elapsed: player.elapsed)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }
        }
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
        .toolbar {
            if !tracks.isEmpty {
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
        .onChange(of: tracks.isEmpty) { empty in
            if empty { showsQueue = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { playbackControls }
    }

    @ViewBuilder
    private func tabletPlayer(tracks: [PlayerController.UpcomingTrack], lyrics: PlaybackLyrics?) -> some View {
        let compact = layout == .compact
        let details = availableDetails(tracks: tracks, lyrics: lyrics, includeTrack: compact)
        let selected = tabletDetail.flatMap { details.contains($0) ? $0 : nil } ?? details.first

        if layout == .wide && !textSize.isAccessibilitySize {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ScrollView { tabletTrack(coverSize: 280) }
                        .accessibilityIdentifier("mini-wide-track")
                        .frame(maxWidth: .infinity)
                        .safeAreaInset(edge: .bottom, spacing: 0) { playbackControls }
                    if let selected {
                        Divider()
                        tabletList(selected, tracks: tracks, lyrics: lyrics, showTrack: false)
                            .safeAreaInset(edge: .top, spacing: 0) {
                                detailBar(details, selected: selected)
                                    .padding(16)
                                    .background(.bar)
                            }
                            .frame(width: geometry.size.width * 0.42)
                    }
                }
            }
        } else {
            tabletList(selected, tracks: tracks, lyrics: lyrics, showTrack: !compact || selected == .track,
                       detailBarOptions: compact ? [] : details)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if compact, details.count > 1, let selected {
                        detailBar(details, selected: selected)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(.bar)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { playbackControls }
        }
    }

    private func availableDetails(
        tracks: [PlayerController.UpcomingTrack], lyrics: PlaybackLyrics?, includeTrack: Bool
    ) -> [Detail] {
        var details: [Detail] = includeTrack ? [.track] : []
        if lyrics != nil { details.append(.lyrics) }
        if !tracks.isEmpty { details.append(.queue) }
        return details
    }

    private func tabletList(
        _ selected: Detail?, tracks: [PlayerController.UpcomingTrack], lyrics: PlaybackLyrics?,
        showTrack: Bool, detailBarOptions: [Detail] = []
    ) -> some View {
        let active = selected == .lyrics ? lyrics?.currentLineIndex(at: player.elapsed) : nil
        return ScrollViewReader { reader in
            List {
                if showTrack {
                    tabletTrack(coverSize: layout == .compact ? 190 : 250)
                        .listRowSeparator(.hidden)
                }
                if !detailBarOptions.isEmpty, let selected {
                    detailBar(detailBarOptions, selected: selected)
                        .listRowSeparator(.hidden)
                }
                if selected == .queue {
                    queueRows(tracks)
                } else if selected == .lyrics, let lyrics {
                    ForEach(lyrics.lines.indices, id: \.self) { index in
                        LyricLine(lyrics: lyrics, index: index, active: active)
                            .padding(.vertical, 6)
                            .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .onAppear {
                if !showTrack, let active { reader.scrollTo(active, anchor: .center) }
            }
            .onChange(of: showTrack ? nil : active) { index in
                if let index { reader.scrollTo(index, anchor: .center) }
            }
        }
    }

    private func detailBar(_ details: [Detail], selected: Detail) -> some View {
        choiceBar(details, selected: selected, label: \.label) { tabletDetail = $0 }
            .accessibilityIdentifier("mini-playback-details")
    }

    private func tabletTrack(coverSize: CGFloat) -> some View {
        VStack(spacing: 16) {
            Group {
                if let artwork {
                    Image(uiImage: artwork).resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(.quaternary)
                        .overlay { Image(systemName: "music.note").font(.system(size: 52)).foregroundStyle(.secondary) }
                }
            }
            .frame(width: coverSize, height: coverSize)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)
            trackDetails
            if player.queue.isEmpty && player.temporaryCount == 0 {
                Button { model.selectedTab = .downloads } label: {
                    ElderUI.bigButton(title: "打开媒体库", systemImage: "music.note.list")
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 300)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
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
        if let playback = player.onlinePlayback, playback.isLoading { return playback.title }
        if let playing = player.nowPlaying { return playing.title }
        if player.temporaryCount > 0 { return "正在加载曲目…" }
        if let index = player.currentIndex, player.queue.indices.contains(index) { return player.queue[index].title }
        return "本地没有可播放曲目"
    }

    private var trackDetails: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(ElderUI.titleFont)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            if let song = player.currentTrack?.song {
                let artists = model.playbackMedia?.localArtist.map { [RemoteArtist(id: 0, name: $0)] } ?? song.artists
                TrackArtistLink(songID: song.id, artists: artists, font: ElderUI.rowTitleFont)
            }
            if let label = player.nowPlaying?.sourceLabel, !label.isEmpty {
                Text(label).font(ElderUI.captionFont).foregroundStyle(.secondary)
            }
            if let playback = player.onlinePlayback {
                switch playback.stage {
                case .finding: ProgressView("正在寻找音源…")
                case .buffering: ProgressView("正在缓冲…")
                case .playing, .paused: EmptyView()
                case .failed(let message):
                    Text("\(playback.title) · \(message)")
                        .font(ElderUI.captionFont).foregroundStyle(.secondary)
                    Button("重试播放") { model.retryOnlinePlayback() }
                        .disabled(!model.canUseNetwork)
                }
            }
            if player.temporaryCount > 0 {
                Text("临时曲目 \(player.temporaryCount) 首").font(ElderUI.captionFont).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func queueRows(_ tracks: [PlayerController.UpcomingTrack]) -> some View {
        ForEach(tracks) { track in
            Group {
                if let id = track.item.localID {
                    Button {
                        if let index = player.queue.firstIndex(where: { $0.localID == id }) {
                            player.play(at: index)
                        }
                    } label: { queueRow(track.item, icon: "music.note") }
                    .buttonStyle(.plain)
                } else {
                    queueRow(track.item, icon: "play.circle")
                }
            }
            .miniRemoveAction("从播放列表移除", enabled: track.id.canRemove) { player.removeUpcoming(track.id) }
            .listRowBackground(Color.clear)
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

    @ViewBuilder private var playbackOrder: some View {
        if layout == .phone {
            Picker("本地播放顺序", selection: Binding(get: { player.order }, set: model.setPlaybackOrder)) {
                Text("顺序播放").tag(PlayerController.PlaybackOrder.sequential)
                Text("随机播放").tag(PlayerController.PlaybackOrder.shuffled)
            }
            .pickerStyle(.segmented)
        } else {
            choiceBar(PlayerController.PlaybackOrder.allCases, selected: player.order, label: { order in
                order == .sequential ? "顺序播放" : "随机播放"
            }, select: model.setPlaybackOrder)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("本地播放顺序")
        }
    }

    private var playbackControls: some View {
        VStack(spacing: 8) {
            if layout == .phone { playbackOrder }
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
                        .frame(width: layout == .phone ? 52 : 56, height: 64)
                }
                .accessibilityLabel("上一首")
                Button { player.togglePlayPause() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: layout == .phone ? 64 : 72))
                        .frame(width: layout == .phone ? 64 : 72, height: layout == .phone ? 64 : 72)
                }
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
                Button { player.playNext() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 34))
                        .frame(width: layout == .phone ? 52 : 56, height: 64)
                }
                .accessibilityLabel("下一首")
            }
            .buttonStyle(.plain)
            .disabled(player.queue.isEmpty && player.temporaryCount == 0)
            if layout != .phone { playbackOrder }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: layout == .phone ? .infinity : 560)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func choiceBar<Value: Hashable>(
        _ values: [Value], selected: Value, label: @escaping (Value) -> LocalizedStringKey, select: @escaping (Value) -> Void
    ) -> some View {
        HStack(spacing: 4) {
            ForEach(values, id: \.self) { value in
                let isSelected = selected == value
                Button {
                    select(value)
                } label: {
                    Text(label(value))
                        .font(.body.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 4)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                        .background(isSelected ? Color.primary : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 11))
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
                        LyricLine(lyrics: lyrics, index: index, active: active).id(index)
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

private struct LyricLine: View {
    let lyrics: PlaybackLyrics
    let index: Int
    let active: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(lyrics.lines[index].text)
                .font(ElderUI.rowTitleFont.weight(index == active ? .bold : .regular))
            if let translation = lyrics.lines[index].translation {
                Text(translation).font(ElderUI.captionFont)
            }
        }
        .foregroundStyle(index == active || !lyrics.isSynced ? .primary : .secondary)
        .accessibilityAddTraits(index == active ? .isSelected : [])
    }
}
