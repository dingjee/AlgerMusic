import AlgerKit
import SwiftUI

/// 「正在播放」界面：iPhone 是原生 sheet，iPad 是右侧检查面板（同一套真实控件）。
///
/// - 顶部横杆可点按收起，也支持系统下拉手势（iPhone sheet 形态）；
/// - 收起后进入前的页签、页面与滚动位置原样保留（sheet 只是覆盖层）；
/// - 内层导航：**正在播放 / 歌词 / 播放队列**（播放状态属应用层，
///   歌词与队列属播放器内层导航，切换不丢播放）；
/// - **内层页由宿主持有**（`Binding<Page>`）：iPhone sheet 与 iPad 检查面板
///   共用同一份状态，两边来回切换保留内页；
/// - iPad 两种呈现共用曲目 / 歌词 / 队列切换与底部播放控制。
struct NowPlayingSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var player: PlayerController
    @Environment(\.dismiss) private var dismiss

    /// 播放器内层页。
    enum Page: String, Hashable, CaseIterable {
        case playing, lyrics, queue

        /// 分段切换与标题用文案。
        var title: String {
            switch self {
            case .playing: return "Now Playing"
            case .lyrics: return "Lyrics"
            case .queue: return "Queue"
            }
        }
    }

    /// 宿主持有的页状态（父级 `@State`）；nil 时回落到内部状态。
    private let hostedPage: Binding<Page>?
    /// 内部兜底页状态（宿主未提供 binding 时）。
    @State private var internalPage: Page = .playing

    /// iPad 右侧检查面板形态（窄栏 + 分段切换 + 关闭钮）。
    let isDocked: Bool
    let isTablet: Bool
    /// 关闭动作：iPad 检查面板由宿主收起；iPhone sheet 缺省走 `dismiss`。
    let onClose: (() -> Void)?

    @State private var isSeeking = false
    @State private var seekValue = 0.0
    /// 歌词加载器（播放器内层；切曲自动刷新，旧请求作废）。
    @State private var lyricLoader: PlaybackLyricLoader?

    /// 标准入口：内层页状态由宿主（父级 `@State`）持有。
    init(
        player: PlayerController,
        page: Binding<Page>,
        isDocked: Bool = false,
        isTablet: Bool = false,
        onClose: (() -> Void)? = nil
    ) {
        self.player = player
        self.hostedPage = page
        self.isDocked = isDocked
        self.isTablet = isTablet
        self.onClose = onClose
    }

    /// 便捷入口：内层页状态由本视图内部持有（宿主不关心内页时）。
    init(player: PlayerController) {
        self.player = player
        self.hostedPage = nil
        self.isDocked = false
        self.isTablet = false
        self.onClose = nil
    }

    /// 当前内层页（宿主状态优先）。
    private var page: Binding<Page> {
        hostedPage ?? $internalPage
    }
    private var usesTabletControls: Bool { isTablet || isDocked }

    var body: some View {
        VStack(spacing: 0) {
            if usesTabletControls {
                tabletHeader
            } else {
                grabber
            }
            Group {
                switch page.wrappedValue {
                case .playing:
                    if usesTabletControls {
                        tabletTrack
                    } else {
                        playingPage
                    }
                case .lyrics:
                    if let lyricLoader {
                        LyricsPage(
                            player: player,
                            loader: lyricLoader,
                            onGoPlaying: { page.wrappedValue = .playing },
                            onGoQueue: { page.wrappedValue = .queue },
                            usesTabletControls: usesTabletControls
                        )
                    } else {
                        ProgressView()
                    }
                case .queue:
                    QueuePage(
                        player: player,
                        onGoPlaying: { page.wrappedValue = .playing },
                        onClose: onClose,
                        usesTabletControls: usesTabletControls
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if usesTabletControls, player.nowPlaying != nil {
                tabletTransport
            }
        }
        .frame(maxWidth: .infinity)
        .presentationDragIndicator(isTablet ? .visible : .hidden)
        // 顶部操作提示（iPhone sheet 形态；iPad 检查面板由壳层负责，
        // 避免同一条提示出现两次）。
        .overlay(alignment: .top) {
            if !isDocked {
                OperationToastView()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.operationToast)
        // 歌词随曲目走：切曲即重载（旧异步请求在 loader 内作废）。
        .task(id: lyricKey) {
            let loader = ensureLyricLoader()
            guard let target = currentLyricTarget else {
                loader.reset()
                return
            }
            loader.load(target: target)
        }
        // 断网期间没拿到歌词 → 恢复联网自动补一次（loader 有代际去重）。
        .onChange(of: model.network.isOnline) { online in
            guard online, let loader = lyricLoader,
                  loader.state == .offline || isRetryableFailure(loader.state),
                  let target = currentLyricTarget
            else { return }
            loader.load(target: target)
        }
    }

    // MARK: - 顶部横杆（收起到原来的页签）

    private var grabber: some View {
        // 顶部横杆：原生按钮可点按收起（系统下拉手势同样可用）。
        Button {
            close()
        } label: {
            Capsule()
                .fill(.secondary.opacity(0.4))
                .frame(width: 40, height: 5)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Collapse Now Playing")
        .padding(.top, 6)
    }

    // MARK: - iPad 停靠播放器

    private var tabletHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Now Playing")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(.quaternary, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDocked ? "Close player panel" : "Collapse Now Playing")
                .keyboardShortcut(.cancelAction)
            }
            AdaptivePlayerSegmentBar(page: page)
        }
        .padding(.horizontal, 16)
        .padding(.top, isDocked ? 4 : 16)
        .padding(.bottom, 12)
    }

    private var tabletTrack: some View {
        GeometryReader { geo in
            ScrollView {
                tabletTrackDetails(artworkSize: min(isDocked ? 192 : 240, max(120, geo.size.width - 40)))
                    .frame(minHeight: geo.size.height)
            }
        }
    }

    private func tabletTrackDetails(artworkSize: CGFloat) -> some View {
        VStack(spacing: 16) {
            ArtworkThumbnail(
                remoteURL: player.nowPlaying?.artworkRemoteURL,
                localFileURL: player.nowPlaying?.artworkLocalFileURL,
                size: artworkSize
            )
            .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(player.nowPlaying?.title ?? "Nothing playing")
                    .font(.title3.bold())
                if let track = player.nowPlaying {
                    Text(track.artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !track.sourceLabel.isEmpty {
                        Text(track.sourceLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)

            if let currentRemoteSong {
                RemoteSongActionButtons(song: currentRemoteSong)
            }
            if let error = player.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private var tabletTransport: some View {
        VStack(spacing: 8) {
            Divider()
            seekControls
                .padding(.horizontal, 20)
            playbackControls
                .padding(.bottom, 8)
        }
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("adaptive-player-transport")
    }

    // MARK: - 正在播放

    private var playingPage: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 8)

            // 专辑封面（本机文件读内嵌封面；没有图就是占位符号）。
            ArtworkThumbnail(
                remoteURL: player.nowPlaying?.artworkRemoteURL,
                localFileURL: player.nowPlaying?.artworkLocalFileURL,
                size: 220
            )
            .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text(player.nowPlaying?.title ?? "Nothing playing")
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 24)
                Text(player.nowPlaying?.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let label = player.nowPlaying?.sourceLabel, !label.isEmpty {
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // **正在播放**也可逐首操作：下载 / 加入本地歌单（仅网络曲目）。
            if let currentRemoteSong {
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    RemoteSongActionButtons(song: currentRemoteSong)
                }
            }

            if let error = player.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            seekControls
                .padding(.horizontal, 28)

            playbackControls
                .padding(.bottom, 8)

            HStack(spacing: 12) {
                Button {
                    page.wrappedValue = .lyrics
                } label: {
                    Label("Lyrics", systemImage: "text.quote")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.4), in: Capsule())
                }
                .accessibilityLabel("View lyrics")

                Button {
                    page.wrappedValue = .queue
                } label: {
                    Label("Queue", systemImage: "list.bullet")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.4), in: Capsule())
                }
                .accessibilityLabel("View play queue")
            }
            .buttonStyle(.plain)
            .padding(.bottom, 24)
        }
    }

    private var seekControls: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { isSeeking ? seekValue : progress },
                    set: { fraction in
                        if isSeeking {
                            seekValue = fraction
                        } else {
                            player.seek(to: fraction * max(player.duration, 0))
                        }
                    }
                ),
                onEditingChanged: { editing in
                    if editing {
                        seekValue = progress
                    } else if isSeeking {
                        player.seek(to: seekValue * max(player.duration, 0))
                    }
                    isSeeking = editing
                }
            )
            .accessibilityLabel("Playback position")
            .disabled(player.duration <= 0)
            HStack {
                Text(format(isSeeking ? seekValue * player.duration : player.elapsed))
                Spacer()
                Text(format(player.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .onChange(of: player.currentEntry?.id) { _ in isSeeking = false }
    }

    private var playbackControls: some View {
        HStack(spacing: usesTabletControls ? 18 : 36) {
            Button {
                player.playPrevious()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: usesTabletControls ? 22 : 32))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled((player.currentIndex ?? 0) == 0)
            .accessibilityLabel("Previous")

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: usesTabletControls ? 44 : 68))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(player.nowPlaying == nil)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .accessibilityIdentifier("player-play-pause")

            Button {
                player.playNext()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: usesTabletControls ? 22 : 32))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!miniPlayerHasNext(player))
            .accessibilityLabel("Next")
        }
        .buttonStyle(.borderless)
    }

    // MARK: - 歌词驱动

    /// 当前队列项对应的歌词目标（不在播放为 nil）。
    private var currentLyricTarget: PlaybackLyricTarget? {
        PlaybackLyricTarget.from(player.currentQueueItem, sharedAudioURL: player.currentSharedFileURL)
    }

    /// 当前播放的 **网络曲目**（本机文件没有下载 / 入单需求）。
    private var currentRemoteSong: RemoteSong? {
        if case .remote(let song) = player.currentQueueItem { return song }
        return nil
    }

    /// `.task(id:)` 的曲目身份：切曲才重载歌词。
    private var lyricKey: String {
        currentLyricTarget?.identityKey ?? "idle"
    }

    private func isRetryableFailure(_ state: PlaybackLyricState) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// 懒创建歌词加载器（生产 provider 走 `net.lyric`；断网状态实时读取）。
    private func ensureLyricLoader() -> PlaybackLyricLoader {
        if let lyricLoader { return lyricLoader }
        let loader = PlaybackLyricLoader(
            provider: { [weak model] id in
                guard let model, let service = model.service else {
                    throw PlaybackLyricLoader.FetchError.serviceUnavailable
                }
                return try await service.playbackLyric(id: id)
            },
            isOnline: { [weak model] in model?.network.isOnline ?? false }
        )
        lyricLoader = loader
        return loader
    }

    // MARK: - 助手

    /// 关闭当前播放界面：优先走宿主的 `onClose`（iPad 检查面板），
    /// 否则 `dismiss`（iPhone sheet）。
    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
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

// MARK: - 歌词页

/// 歌词页：LRC 时间轴 + 当前行高亮 + 自动滚动；无歌词 / 离线 / 失败真实空态。
struct LyricsPage: View {
    @ObservedObject var player: PlayerController
    @ObservedObject var loader: PlaybackLyricLoader
    let onGoPlaying: () -> Void
    let onGoQueue: () -> Void
    /// 窄栏形态（iPad 右侧检查面板）：返回由顶部分段切换负责。
    var usesTabletControls = false

    var body: some View {
        VStack(spacing: usesTabletControls ? 8 : 12) {
            if !usesTabletControls { header }
            trackHeading
            content
            if !usesTabletControls { controls }
        }
        .padding(.horizontal, 20)
    }

    private var header: some View {
        HStack {
            Button {
                onGoPlaying()
            } label: {
                Label("Now Playing", systemImage: "chevron.left")
                    .font(.footnote.weight(.medium))
                    .labelStyle(.titleAndIcon)
            }
            .accessibilityLabel("Back to Now Playing")
            Spacer()
            Button {
                onGoQueue()
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 15, weight: .semibold))
            }
            .accessibilityLabel("View play queue")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }

    private var trackHeading: some View {
        VStack(spacing: 4) {
            Text(player.nowPlaying?.title ?? "Nothing playing")
                .font(.headline)
                .lineLimit(1)
            Text(player.nowPlaying?.artist ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        switch loader.state {
        case .idle:
            stateHint(title: "No lyrics yet", detail: "Lyrics appear here once playback starts.")
        case .loading:
            VStack(spacing: 10) {
                ProgressView()
                Text("Fetching lyrics…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .loaded(let lyrics), .local(let lyrics):
            lyricList(lyrics, isLocal: isLocalSource)
        case .notFound:
            stateHint(title: "No lyrics", detail: "This song has no lyrics. You can keep listening.")
        case .offline:
            stateHint(title: "No lyrics", detail: "You are offline and there is no local lyrics file.")
        case .failed(let message):
            VStack(spacing: 10) {
                Text("Couldn't load lyrics")
                    .font(.subheadline.weight(.medium))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Retry") { retry() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private var isLocalSource: Bool {
        if case .local = loader.state { return true }
        return false
    }

    /// 歌词正文：有时间轴 → 当前行高亮 + 自动滚动；纯文本 → 直接阅读。
    private func lyricList(_ lyrics: PlaybackLyrics, isLocal: Bool) -> some View {
        let currentIndex = lyrics.currentLineIndex(at: player.elapsed)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isLocal {
                        Label("Local lyrics", systemImage: "internaldrive")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(lyrics.lines.indices, id: \.self) { index in
                        let line = lyrics.lines[index]
                        let isCurrent = lyrics.isSynced && index == currentIndex
                        Group {
                            if let time = line.time, player.duration > 0, time <= player.duration {
                                Button {
                                    player.seek(to: time)
                                } label: {
                                    lyricLine(line, isCurrent: isCurrent)
                                        .frame(minHeight: 44, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Jumps to this line in the song")
                            } else {
                                lyricLine(line, isCurrent: isCurrent)
                            }
                        }
                        .id(index)
                    }
                }
                .padding(.vertical, 12)
            }
            .onChange(of: currentIndex) { line in
                guard let line, lyrics.isSynced else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(line, anchor: .center)
                }
            }
            .onAppear {
                guard let line = currentIndex else { return }
                proxy.scrollTo(line, anchor: .center)
            }
        }
    }

    private func lyricLine(_ line: LyricLine, isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(line.text)
                .font(isCurrent ? .body.weight(.semibold) : .body)
                .foregroundStyle(isCurrent ? .primary : .secondary)
            if let translation = line.translation, !translation.isEmpty {
                Text(translation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    private var controls: some View {
        HStack(spacing: 36) {
            Button {
                player.playPrevious()
            } label: {
                Image(systemName: "backward.fill").font(.system(size: 26))
            }
            .accessibilityLabel("Previous")

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 52))
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button {
                player.playNext()
            } label: {
                Image(systemName: "forward.fill").font(.system(size: 26))
            }
            .accessibilityLabel("Next")
        }
        .buttonStyle(.plain)
        .padding(.vertical, 10)
    }

    private func retry() {
        guard let target = PlaybackLyricTarget.from(
            player.currentQueueItem, sharedAudioURL: player.currentSharedFileURL
        ) else { return }
        loader.load(target: target)
    }

    private func stateHint(title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "text.quote")
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.subheadline.weight(.medium))
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

// MARK: - 队列页

/// 播放队列页：当前曲目 + 稍后播放（可切曲、排序、移除、清空）。
struct QueuePage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var player: PlayerController
    @Environment(\.dismiss) private var dismiss
    let onGoPlaying: () -> Void
    /// 关闭动作（iPad 检查面板由宿主提供；nil → `dismiss`）。
    var onClose: (() -> Void)?
    var usesTabletControls = false

    @State private var confirmClear = false
    @State private var editMode: EditMode = .inactive

    /// 「稍后播放」区在全队列里的起始下标（区内偏移 → 全队列偏移）。
    private var upcomingBase: Int { (player.currentIndex ?? -1) + 1 }

    var body: some View {
        VStack(spacing: 8) {
            header
            if player.queueEntries.isEmpty {
                emptyQueue
            } else {
                queueList
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var header: some View {
        if usesTabletControls {
            HStack(spacing: 8) {
                Text("Play Queue")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if editMode.isEditing || !player.upcomingEntries.isEmpty {
                    Button(editMode.isEditing ? "Done" : "Edit") {
                        withAnimation {
                            editMode = editMode.isEditing ? .inactive : .active
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("player-queue-edit")
                }
            }
            .padding(.horizontal, 16)
        } else {
            HStack {
                Button {
                    onGoPlaying()
                } label: {
                    Label("Now Playing", systemImage: "chevron.left")
                        .font(.footnote.weight(.medium))
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityLabel("Back to Now Playing")
                Spacer()
                Text("Play Queue")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                // 占位保持标题居中（与左侧返回钮等宽近似）。
                Color.clear.frame(width: 70, height: 20)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
        }
    }

    private var emptyQueue: some View {
        VStack(spacing: 8) {
            Image(systemName: "list.bullet")
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
            Text("The queue is empty")
                .font(.subheadline.weight(.medium))
            Text("Add songs from search results or a playlist.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Go to Search") {
                // 关掉当前播放界面（sheet 或检查面板）再切页签；
                // 原有页签 / 滚动位置不受影响。
                if let onClose {
                    onClose()
                } else {
                    dismiss()
                }
                model.selectedTab = .search
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, 16)
    }

    private var queueList: some View {
        List {
            if let current = player.currentEntry {
                Section("Now Playing") {
                    row(for: current, isCurrent: true)
                }
            }
            let upcoming = player.upcomingEntries
            if !upcoming.isEmpty {
                Section {
                    ForEach(upcoming) { entry in
                        row(for: entry, isCurrent: false)
                    }
                    .onMove { offsets, toOffset in
                        player.moveQueue(
                            fromOffsets: IndexSet(offsets.map { $0 + upcomingBase }),
                            toOffset: toOffset + upcomingBase
                        )
                    }
                    .onDelete { offsets in
                        player.removeQueueItems(at: IndexSet(offsets.map { $0 + upcomingBase }))
                    }
                } header: {
                    HStack {
                        Text("Up Next · \(AppStrings.trackCount(upcoming.count))")
                        Spacer()
                        if !editMode.isEditing {
                            Button("Clear", role: .destructive) { confirmClear = true }
                                .font(.footnote)
                                .buttonStyle(.borderless)
                                .foregroundStyle(Color.red)
                                .confirmationDialog("Clear Up Next?", isPresented: $confirmClear, titleVisibility: .visible) {
                                    Button("Clear", role: .destructive) { player.clearUpcoming() }
                                    Button("Cancel", role: .cancel) {}
                                } message: {
                                    Text("The current song keeps playing.")
                                }
                        }
                    }
                }
            } else {
                Section("Up Next · 0") {
                    Text("The queue only holds the current song.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .modifier(PlayerQueueListStyle(usesTabletControls: usesTabletControls, editMode: $editMode))
    }

    private func row(for entry: PlaybackQueueEntry, isCurrent: Bool) -> some View {
        HStack(spacing: 12) {
            if isCurrent || editMode.isEditing {
                trackLabel(for: entry, isCurrent: isCurrent)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(isCurrent ? AppStrings.nowPlayingLabel(entry.title) : entry.title)
            } else {
                Button {
                    player.play(at: entry.index)
                } label: {
                    trackLabel(for: entry, isCurrent: false)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppStrings.playLabel(entry.title))
            }

            if !editMode.isEditing, case .remote(let song) = entry.item {
                RemoteSongActionButtons(song: song)
            }
        }
    }

    private func trackLabel(for entry: PlaybackQueueEntry, isCurrent: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.isLocal ? "internaldrive.fill" : "music.note")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                .frame(width: 28, height: 28)
                .background(
                    isCurrent ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 6)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(entry.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isCurrent {
                Image(systemName: "waveform")
                    .font(.footnote)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

private struct PlayerQueueListStyle: ViewModifier {
    let usesTabletControls: Bool
    @Binding var editMode: EditMode

    func body(content: Content) -> some View {
        if usesTabletControls {
            content
                .listStyle(.plain)
                .environment(\.editMode, $editMode)
        } else {
            content.listStyle(.insetGrouped)
        }
    }
}
