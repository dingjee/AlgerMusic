import AlgerKit
import SwiftUI

// MARK: - 封面缩略图（稳定导出给 UI owner）

/// 封面缩略图：**远程 URL** 或 **本机文件内嵌封面**。
///
/// **稳定导出**（UI owner 直接调用，不需要再包一层）：
/// ```swift
/// ArtworkThumbnail(remoteURL: song.album.picUrl, size: 44)     // 在线曲目
/// ArtworkThumbnail(localFileURL: track.url, size: 44)           // 本机文件
/// ArtworkThumbnail(remoteURL: nil, localFileURL: nil, size: 44) // 无图占位
/// ```
///
/// - **渐进加载**：先显示占位符号，图到了再淡入（不跳布局）；
/// - **无图占位**：`fallback`（默认 `music.note`）——**不额外显示文案**；
/// - **尺寸固定**：按调用处给定的 `size` 固定方形，不引入额外占位文案；
/// - **取消 / 防串图**：加载挂在 `.task(id:)`（身份变了旧的自动取消），
///   且只在「身份与当前一致」时才显示结果（旧图不会串到新条目）。
/// - **本机文件不依赖网络**：内嵌封面从文件里读，文件照常可播。
struct ArtworkThumbnail: View {
    /// 远程封面地址（在线曲目 / 歌单封面）。
    let remoteURL: URL?
    /// 本机文件（读文件内嵌封面）。
    let localFileURL: URL?
    /// 边长（点）。
    let size: CGFloat
    /// 无图时的占位符号。
    let fallback: String

    @State private var image: CGImage?
    /// 已加载结果对应的身份（防串图：只显示与当前身份一致的图）。
    @State private var loadedIdentity: String?

    init(
        remoteURL: URL? = nil,
        localFileURL: URL? = nil,
        size: CGFloat,
        fallback: String = "music.note"
    ) {
        self.remoteURL = remoteURL
        self.localFileURL = localFileURL
        self.size = size
        self.fallback = fallback
    }

    var body: some View {
        ZStack {
            if let image, loadedIdentity == identity {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: fallback)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: size, height: size)
        .background(
            Color.accentColor.opacity(0.12),
            in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .animation(.easeInOut(duration: 0.2), value: loadedIdentity)
        .task(id: identity) { await load() }
    }

    /// 身份键：远程按 **URL**；本机按 **路径 + 大小 + mtime**
    /// （文件换了内容 → 重新读，不会拿旧图）。
    private var identity: String {
        if let remoteURL { return "r:\(remoteURL.absoluteString)" }
        if let localFileURL {
            let local = ArtworkLoader.localIdentity(for: localFileURL) ?? localFileURL.path
            return "f:\(local)"
        }
        return "none"
    }

    private func load() async {
        let key = identity
        let loaded: CGImage?
        if let remoteURL {
            loaded = await ArtworkLoader.shared.image(forRemote: remoteURL, size: size)
        } else if let localFileURL {
            loaded = await ArtworkLoader.shared.image(forLocalFile: localFileURL, size: size)
        } else {
            loaded = nil
        }
        guard !Task.isCancelled else { return }
        // 防串图：旧身份的结果一律丢弃。
        guard key == identity else { return }
        loadedIdentity = loaded == nil ? nil : key
        image = loaded
    }
}

// MARK: - 曲目封面小工具

extension RemoteSong {
    /// 专辑封面地址（空 / 非法 → nil）。
    var artworkURL: URL? {
        let raw = album.picUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return URL(string: raw)
    }
}

extension RemotePlaylist {
    /// 歌单封面地址（空 / 非法 → nil）。
    var artworkURL: URL? {
        let raw = coverImgUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return URL(string: raw)
    }
}
