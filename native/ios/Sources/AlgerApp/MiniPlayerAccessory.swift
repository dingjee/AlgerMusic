import AlgerKit
import SwiftUI

// MARK: - iOS 26 底部附属迷你播放器（Podcasts / Music 式展开 / 合并）

/// `tabViewBottomAccessory` 的内容：迷你播放器挂在 **系统页签栏上方**
/// （`.expanded`，默认完整态）或 **最小化后的页签行内**（`.inline`，与
/// 活动页签 / 搜索框同排的小播放器）。
///
/// 形态由系统 placement 驱动（`tabBarMinimizeBehavior(.onScrollDown)`
/// 下滑列表 → 页签栏最小化 → accessory 从 expanded 切到 inline），这里只
/// 按 placement 换控件与尺寸：
/// - **完整态**：进度线 + 图标 + 曲名/艺人双行 + 播放/下一首（同
///   `MiniPlayerBar` 完整态的内容，去掉自绘胶囊外壳）；
/// - **单栏态**：小图标 + 单行曲名 + 播放键（宽度与活动页签/搜索框共享，
///   只留最小控件；下一首只在完整态提供）。
///
/// **不画自绘胶囊 / 背景 / 额外 inset**：玻璃胶囊与安全区由系统 accessory
/// 提供；无播放内容时输出为空，系统自动隐藏整个附属区。
///
/// 触控 / VoiceOver / Reduce Motion：曲目区与播放键都是 ≥32pt 的独立
/// 按钮并带明确标签；placement 切换动画在「减弱动态效果」时禁用。
@available(iOS 26.0, *)
struct MiniPlayerAccessory: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var player: PlayerController
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(player: PlayerController) {
        self.player = player
    }

    var body: some View {
        if let playing = player.nowPlaying {
            Group {
                if placement == .inline {
                    inlineRow(playing)
                } else {
                    expandedRow(playing)
                }
            }
            // placement 切换（展开 ↔ 合并）平滑过渡；减弱动态效果时直接切换。
            .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.85), value: placement)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("mini-player-accessory")
        }
    }

    // MARK: 完整态（系统页签栏上方）

    private func expandedRow(_ playing: PlayerController.NowPlaying) -> some View {
        VStack(spacing: 0) {
            if player.duration > 0 {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .frame(height: 2.5)
            }
            HStack(spacing: 10) {
                MiniPlayerArtwork(
                    isLocal: playing.isLocal,
                    size: 34,
                    iconSize: 15,
                    cornerRadius: 8,
                    remoteURL: playing.artworkRemoteURL,
                    localFileURL: playing.artworkLocalFileURL
                )
                trackButton(playing, minHeight: 40) {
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
                MiniPlayerTransportControls(player: player, compact: false, hasNext: hasNext)
            }
            .padding(.leading, 12)
            .padding(.trailing, 2)
            .padding(.vertical, 6)
        }
    }

    // MARK: 单栏态（最小化页签行内：活动页签 / 迷你播放器 / 搜索同排）

    private func inlineRow(_ playing: PlayerController.NowPlaying) -> some View {
        HStack(spacing: 8) {
            MiniPlayerArtwork(
                isLocal: playing.isLocal,
                size: 24,
                iconSize: 11,
                cornerRadius: 6,
                remoteURL: playing.artworkRemoteURL,
                localFileURL: playing.artworkLocalFileURL
            )
            trackButton(playing, minHeight: 32) {
                Text(playing.title)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            // 行内只留播放/暂停（下一首在完整态；行内宽度与页签/搜索共享）。
            MiniPlayerTransportControls(player: player, compact: true, hasNext: false, showsNext: false)
        }
        .padding(.leading, 8)
        .padding(.vertical, 4)
    }

    // MARK: 共用件

    /// 曲目区按钮：打开「正在播放」sheet（与迷你条同一意图位）。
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
    }

    private var hasNext: Bool { miniPlayerHasNext(player) }

    private var progress: Double {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, player.elapsed / player.duration))
    }
}
