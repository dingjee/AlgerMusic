import AlgerKit
import SwiftUI

/// 迷你播放条：应用级播放状态的最小展示，常驻页签栏上方，**原生胶囊样式**
/// （参考 Music / 播客的迷你条：悬浮圆角胶囊 + 顶缘进度线）。
/// iPad 使用固定高度，旧版 iPhone 壳可随滚动收合。播放 sheet 下保留
/// 无交互的等高占位；iPad 停靠时由壳移除整个迷你条。
struct MiniPlayerBar: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var player: PlayerController
    let isTablet: Bool

    init(player: PlayerController, isTablet: Bool = false) {
        self.player = player
        self.isTablet = isTablet
    }

    var body: some View {
        if let playing = player.nowPlaying {
            capsule(playing)
                .opacity(isPlaceholder ? 0 : 1)
                .allowsHitTesting(!isPlaceholder)
                .accessibilityHidden(isPlaceholder)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("mini-player-bar")
        }
    }

    // MARK: 胶囊外壳（完整态 / 单栏态共用；进度线只在完整态）

    private func capsule(_ playing: PlayerController.NowPlaying) -> some View {
        let shape = RoundedRectangle(cornerRadius: compacted ? 17 : 22, style: .continuous)
        return VStack(spacing: 0) {
            if !compacted, player.duration > 0 {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .frame(height: 2.5)
                    .transition(.opacity)
            }
            Group {
                if compacted {
                    compactRow(playing).transition(.opacity)
                } else {
                    expandedRow(playing).transition(.opacity)
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: compacted)
        .background(.regularMaterial, in: shape)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.14), radius: compacted ? 8 : 12, x: 0, y: compacted ? 3 : 5)
        .padding(.horizontal, 8)
        .padding(.bottom, compacted ? 5 : 8)
    }

    // MARK: 完整态行（双行文本）

    private func expandedRow(_ playing: PlayerController.NowPlaying) -> some View {
        HStack(spacing: 10) {
            trackButton(playing, minHeight: 44) {
                HStack(spacing: 10) {
                    artworkIcon(playing, size: 38, iconSize: 16, cornerRadius: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playing.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Text(playing.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            controls(compact: false)
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .padding(.vertical, 8)
    }

    // MARK: 单栏态行（收成一行：图标 + 曲名 + 播放控制）

    private func compactRow(_ playing: PlayerController.NowPlaying) -> some View {
        HStack(spacing: 8) {
            artworkIcon(playing, size: 24, iconSize: 11, cornerRadius: 6)
            trackButton(playing, minHeight: 32) {
                Text(playing.title)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            controls(compact: true)
        }
        .padding(.leading, 8)
        .padding(.trailing, 0)
        .padding(.vertical, 5)
    }

    // MARK: 共用件

    /// 曲目封面：有真实封面就用封面，没有就用占位符号
    /// （本机文件读内嵌封面，**不依赖网络**）。
    private func artworkIcon(
        _ playing: PlayerController.NowPlaying,
        size: CGFloat,
        iconSize: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        MiniPlayerArtwork(
            isLocal: playing.isLocal,
            size: size,
            iconSize: iconSize,
            cornerRadius: cornerRadius,
            remoteURL: playing.artworkRemoteURL,
            localFileURL: playing.artworkLocalFileURL
        )
    }

    /// 曲目区按钮：打开「正在播放」（iPhone sheet / iPad 检查面板共用开关）。
    private func trackButton(
        _ playing: PlayerController.NowPlaying,
        minHeight: CGFloat,
        @ViewBuilder label: () -> some View
    ) -> some View {
        Button {
            model.isNowPlayingPresented = true
        } label: {
            label()
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open Now Playing")
        .accessibilityValue(playing.title)
    }

    /// 播放控制：播放/暂停 + 下一首（没有下一首时「下一首」禁用）。
    @ViewBuilder
    private func controls(compact: Bool) -> some View {
        MiniPlayerTransportControls(player: player, compact: compact, hasNext: hasNext)
    }

    // MARK: 状态

    /// 单栏收纳（滚动驱动；切页签复位）。
    private var compacted: Bool { !isTablet && model.isMiniPlayerCompacted }

    /// 占位：展开「正在播放」时仍占等高位置，但不显示、不可点（iPhone sheet 行为）。
    private var isPlaceholder: Bool {
        model.isNowPlayingPresented
    }

    /// 队列里还有下一首。
    private var hasNext: Bool {
        guard let index = player.currentIndex else { return false }
        return index + 1 < player.queue.count
    }

    private var progress: Double {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, player.elapsed / player.duration))
    }
}

// MARK: - 迷你播放器共用件（迷你条 ↔ iOS 26 底部附属同用）

/// 曲目封面（迷你条 ↔ iOS 26 底部附属同用）。
///
/// - 有真实封面 → 显示封面（远程图 / 本机文件内嵌封面）；
/// - 没有封面 → 占位符号（本机文件用磁盘图标区分来源）。
struct MiniPlayerArtwork: View {
    let isLocal: Bool
    let size: CGFloat
    let iconSize: CGFloat
    let cornerRadius: CGFloat
    /// 远程封面地址（在线曲目）。
    var remoteURL: URL?
    /// 本机文件（读内嵌封面）。
    var localFileURL: URL?

    var body: some View {
        if remoteURL != nil || localFileURL != nil {
            ArtworkThumbnail(
                remoteURL: remoteURL,
                localFileURL: localFileURL,
                size: size,
                fallback: fallbackSymbol
            )
        } else {
            placeholder
        }
    }

    /// 无封面时的占位符号。
    private var fallbackSymbol: String {
        isLocal ? "internaldrive.fill" : "music.note"
    }

    private var placeholder: some View {
        Image(systemName: fallbackSymbol)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .frame(width: size, height: size)
            .background(
                Color.accentColor.opacity(0.12),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
    }
}

/// 播放控制（共用件）：播放/暂停 + 下一首（无下一首时「下一首」禁用）。
/// 尺寸两档：`compact`（单栏态 / inline 附属）与完整态；`showsNext` 为
/// false 时不渲染下一首（inline 附属宽度有限，只留播放/暂停）。
struct MiniPlayerTransportControls: View {
    @ObservedObject var player: PlayerController
    let compact: Bool
    let hasNext: Bool
    var showsNext: Bool = true

    var body: some View {
        Button {
            player.togglePlayPause()
        } label: {
            Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                .font(.system(size: compact ? 24 : 30))
                .frame(width: compact ? 34 : 44, height: compact ? 34 : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

        if showsNext {
            Button {
                player.playNext()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: compact ? 13 : 17, weight: .semibold))
                    .frame(width: compact ? 34 : 44, height: compact ? 34 : 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(hasNext ? .primary : .tertiary)
            .disabled(!hasNext)
            .accessibilityLabel("Next track")
        }
    }
}

/// 队列里是否还有下一首（迷你条 / 附属内容同用）。
func miniPlayerHasNext(_ player: PlayerController) -> Bool {
    guard let index = player.currentIndex else { return false }
    return index + 1 < player.queue.count
}
