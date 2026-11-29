import AlgerKit
import SwiftUI

/// 媒体库：本机曲库（歌曲 / 专辑 / 艺人 / 歌单，全部来自 `Documents/Downloads/`，
/// **不依赖下载队列，可完全离线**）+ 下载指示（标题栏图标 + 角标）+ 设置入口。
///
/// 下载入口 **只有标题栏这一个**（角标同步显示在页签图标上）；
/// 列表里不再有静态的「下载」行。
///
/// **设置入口在标题栏右上角**（齿轮图标，可访问标签「Settings」）——
/// 音频导入等设置项都收在设置页里，列表里不再重复一行「Settings」。
///
/// 阶段 3 追加：专辑 / 艺人派生浏览、本地歌单（新建 / 改名 / 删除 / 加歌 / 删歌）。
struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showingDownloads = false
    @State private var section: LibrarySection = .songs
    private let isTablet: Bool

    init(isTablet: Bool = false) {
        self.isTablet = isTablet
    }

    /// 媒体库的四个分区（页签内切换，导航状态各自保留）。
    ///
    /// `rawValue` 是**内部稳定标识**（不改），用户看到的是 `title`
    /// （English-first）。
    enum LibrarySection: String, CaseIterable, Identifiable {
        case songs = "歌曲"
        case albums = "专辑"
        case artists = "艺人"
        case playlists = "歌单"

        var id: String { rawValue }

        /// 界面文案（English-first）。
        var title: String {
            switch self {
            case .songs: return "Songs"
            case .albums: return "Albums"
            case .artists: return "Artists"
            case .playlists: return "Playlists"
            }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Category", selection: $section) {
                    ForEach(LibrarySection.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: isTablet ? 520 : .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                content
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isTablet {
                    ToolbarItem(placement: .topBarTrailing) {
                        downloadIndicator
                    }
                } else {
                    ToolbarItem(placement: .principal) {
                        downloadIndicator
                    }
                }
                // **设置入口**：标题栏右上角齿轮（导入等设置项都收在设置页）。
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showingDownloads) {
                DownloadsView()
                    .environmentObject(model)
            }
            .task {
                model.localLibrary.loadPlaylists()
            }
        }
    }

    private var downloadIndicator: some View {
        DownloadTitleIndicator(
            badgeCount: model.downloadCenter.badgeCount,
            showsBadge: model.downloadCenter.showsEntry,
            showsTitle: !isTablet
        ) {
            showingDownloads = true
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .songs:
            LibrarySongsView(store: model.localLibrary)
        case .albums:
            LibraryAlbumsView(store: model.localLibrary)
        case .artists:
            LibraryArtistsView(store: model.localLibrary)
        case .playlists:
            LibraryPlaylistsView(playlists: model.localLibrary.playlists)
        }
    }
}

/// iPad 将下载放在工具栏，与设置并列；iPhone 仍放在媒体库标题旁。
private struct DownloadTitleIndicator: View {
    let badgeCount: Int
    let showsBadge: Bool
    let showsTitle: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if showsTitle {
                Text("Library")
                    .font(.headline)
            }
            Button(action: action) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    if showsBadge, badgeCount > 0 {
                        Text("\(badgeCount)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(2)
                            .background(Circle().fill(Color.red))
                            .offset(x: 8, y: -7)
                    }
                }
                .frame(minWidth: showsTitle ? nil : 44, minHeight: showsTitle ? nil : 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                showsBadge && badgeCount > 0
                    ? "Downloads, \(badgeCount) in progress"
                    : "Downloads"
            )
        }
    }
}

/// 本机曲目行：点按即播（不依赖网络）。
///
/// 左侧是 **真实封面**（本机文件自带的封面图；没有封面时用音符占位）。
struct LocalTrackRow: View {
    let track: LocalTrack
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 12) {
                ArtworkThumbnail(localFileURL: track.url, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "play.circle")
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppStrings.playLabel(track.name))
    }

    private var caption: String {
        var parts = [track.artistText]
        if track.fileSize > 0 {
            let size = ByteCountFormatter.string(fromByteCount: track.fileSize, countStyle: .file)
            parts.append(size)
        }
        return parts.joined(separator: " · ")
    }
}
