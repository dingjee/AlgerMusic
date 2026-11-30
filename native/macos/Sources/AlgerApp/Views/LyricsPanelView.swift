import AlgerKit
import SwiftUI

/// 播放条歌词面板：播放条按钮独立挂载的 popover，**不进导航**（避开
/// `AppModel.selection` 导航流）。复用播放器现有状态：当前曲目、
/// `currentTime`、`seek(to:)`；加载走 `BridgeService.playbackLyric`。
struct LyricsPanelView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var player: PlayerController
    /// 歌词加载器（懒创建；生产 provider 走 `net.lyric`）。
    @State private var lyricLoader: PlaybackLyricLoader?

    var body: some View {
        VStack(spacing: 10) {
            trackHeading
            Divider()
            if let lyricLoader {
                content(loader: lyricLoader)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        // 歌词随曲目走：切曲即重载（旧异步请求在 loader 内作废）；
        // 网络曲目本地优先命中后 `currentLocalPath` 出现 → 同名 lrc 生效。
        .task(id: lyricKey) {
            let loader = ensureLyricLoader()
            guard let target = lyricTarget else {
                loader.reset()
                return
            }
            loader.load(target: target)
        }
    }

    /// 懒创建歌词加载器（生产 provider 走 `net.lyric`）。
    private func ensureLyricLoader() -> PlaybackLyricLoader {
        if let lyricLoader { return lyricLoader }
        let loader = PlaybackLyricLoader { [weak model] id in
            guard let model else {
                throw PlaybackLyricLoader.FetchError.serviceUnavailable
            }
            return try await model.environment.bridge.playbackLyric(id: id)
        }
        lyricLoader = loader
        return loader
    }

    // MARK: - 歌词目标（真实接入：不猜来源）

    /// 当前队列项对应的歌词目标（不在播放为 nil）。
    ///
    /// - 网络曲目：songID = 网易 id；本地优先命中本地文件时
    ///   `currentLocalPath` 就是**正在播的那个文件**（resolver 只按
    ///   明确来源 id 关联，文件已确认属于当前曲目）→ 找同名 `.lrc`；
    /// - 本地曲目：曲库元信息里有来源 id 才用，缺失为 0（不猜）。
    private var lyricTarget: PlaybackLyricTarget? {
        guard let current = player.current else { return nil }
        let localPath: String?
        var songID: Int64 = 0
        switch current.origin {
        case .local(let path):
            localPath = path
            songID = model.environment.index.track(path: path)?.neteaseId ?? 0
        case .remote(let neteaseId):
            songID = neteaseId
            localPath = player.currentLocalPath
        }
        return PlaybackLyricTarget(
            songID: songID,
            title: current.title,
            localAudioURL: localPath.map { URL(fileURLWithPath: $0) }
        )
    }

    /// `.task(id:)` 的曲目身份：切曲 / 本地命中变化才重载歌词。
    private var lyricKey: String {
        lyricTarget?.identityKey ?? "idle"
    }

    // MARK: - 内容

    private var trackHeading: some View {
        VStack(spacing: 2) {
            Text(player.current?.title ?? "未在播放")
                .font(.headline)
                .lineLimit(1)
            if let current = player.current {
                Text(current.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func content(loader: PlaybackLyricLoader) -> some View {
        switch loader.state {
        case .idle:
            stateHint(title: "暂无歌词", detail: "开始播放后歌词会显示在这里。")
        case .loading:
            VStack(spacing: 10) {
                ProgressView()
                Text("正在获取歌词…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .loaded(let lyrics), .local(let lyrics):
            lyricList(lyrics, isLocal: isLocalSource)
        case .notFound:
            stateHint(title: "没有歌词", detail: "这首歌曲没有歌词，可以继续欣赏音乐。")
        case .offline:
            stateHint(title: "没有歌词", detail: "当前离线且没有本地歌词文件。")
        case .failed(let message):
            VStack(spacing: 10) {
                Text("歌词加载失败")
                    .font(.subheadline.weight(.medium))
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重试") { retry() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private var isLocalSource: Bool {
        guard let lyricLoader else { return false }
        if case .local = lyricLoader.state { return true }
        return false
    }

    /// 歌词正文：有时间轴 → 当前行高亮 + 自动滚动；纯文本 → 直接阅读。
    private func lyricList(_ lyrics: PlaybackLyrics, isLocal: Bool) -> some View {
        let currentIndex = lyrics.currentLineIndex(at: player.currentTime)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isLocal {
                        Label("本地歌词", systemImage: "internaldrive")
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
                                        .frame(minHeight: 32, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            } else {
                                lyricLine(line, isCurrent: isCurrent)
                            }
                        }
                        .id(index)
                    }
                }
                .padding(.vertical, 8)
            }
            .onChange(of: currentIndex) { index in
                guard let index, lyrics.isSynced else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .onAppear {
                guard let index = currentIndex else { return }
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }

    private func lyricLine(_ line: LyricLine, isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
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
    }

    private func retry() {
        guard let lyricLoader, let target = lyricTarget else { return }
        lyricLoader.load(target: target)
    }

    private func stateHint(title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "text.quote")
                .font(.system(size: 26))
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
