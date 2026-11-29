import AlgerKit
import SwiftUI

// MARK: - 发现页首屏的行组件
//
// 视觉口径统一：**左对齐**（图标 / 封面 + 标题 + 说明），右侧留给
// 独立控件（私人 FM 的圆形播放按钮、导航行的箭头）。
// 全宽居中的大按钮（prominent）不再用于首屏入口 —— 长英文与动态字体下
// 文字撑满整行很难看，也会把真正的动作按钮挤没。

/// 私人 FM 入口行：封面（或电台图标）+ 标题 / 说明 + **独立圆形播放按钮**。
///
/// - 封面：当前批次首曲的 `album.picUrl`（**有真实歌曲时**才用）；没有就
///   退回电台图标（占位，不假装有封面）；
/// - 播放按钮固定 44×44（动态字体下也不缩水），与文字区互不影响；
/// - 文字左对齐、可换行：长歌名 / 长说明不会把行撑成居中大标题。
struct PersonalFMEntryRow: View {
    /// 当前批次首曲封面（nil = 还没有真实歌曲 → 用图标占位）。
    let artworkURL: URL?
    /// 副标题（状态 / 曲目数 / 首曲名）。
    let subtitle: String
    /// 加载中（右侧换成进度指示，避免重复点击）。
    let isLoading: Bool
    /// 播放动作（加载批次 / 播放当前批次）。
    let playAction: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            artwork
            VStack(alignment: .leading, spacing: 3) {
                Text("Personal FM")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            playButton
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    /// 封面（真实封面 → 电台图标占位）。
    private var artwork: some View {
        ArtworkThumbnail(
            remoteURL: artworkURL,
            size: 52,
            fallback: "dot.radiowaves.left.and.right"
        )
    }

    @ViewBuilder
    private var playButton: some View {
        if isLoading {
            ProgressView()
                .frame(width: 44, height: 44)
                .accessibilityLabel("Loading Personal FM")
        } else {
            Button(action: playAction) {
                Image(systemName: "play.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play Personal FM")
        }
    }
}

/// 首屏功能入口行（每日推荐用）：图标块 + 标题 + 说明 + 系统箭头。
///
/// 与 `PersonalFMEntryRow` 同一视觉语言（左侧图形、左侧对齐文字），
/// 右侧留给导航箭头 —— 不做全宽居中的大按钮。
struct HomeFeatureRow: View {
    let systemImage: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 52, height: 52)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
