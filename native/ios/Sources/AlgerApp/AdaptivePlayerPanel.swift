import AlgerKit
import SwiftUI

/// 停靠时复用弹层的播放状态与页面，把播放控制固定在右栏底部。
struct AdaptivePlayerPanel: View {
    @ObservedObject var player: PlayerController
    @Binding var page: NowPlayingSheet.Page
    let onClose: () -> Void

    var body: some View {
        NowPlayingSheet(player: player, page: $page, isDocked: true, onClose: onClose)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// 播放面板的分段切换（正在播放 / 歌词 / 队列）。
///
/// 绑定宿主的页状态：切换不丢播放、不丢已加载的歌词。
struct AdaptivePlayerSegmentBar: View {
    @Binding var page: NowPlayingSheet.Page

    var body: some View {
        Picker("Player panel", selection: $page) {
            ForEach(NowPlayingSheet.Page.allCases, id: \.self) { item in
                Text(item == .playing ? "Track" : item.title).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel("Player panel")
    }
}
