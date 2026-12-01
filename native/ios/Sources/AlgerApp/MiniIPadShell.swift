import AlgerKit
import SwiftUI

enum MiniLayout {
    case phone, compact, regular, wide

    init(tabletWidth: CGFloat) {
        if tabletWidth >= 1_080 {
            self = .wide
        } else if tabletWidth >= 640 {
            self = .regular
        } else {
            self = .compact
        }
    }
}

private struct MiniLayoutKey: EnvironmentKey {
    static let defaultValue = MiniLayout.phone
}

extension EnvironmentValues {
    var miniLayout: MiniLayout {
        get { self[MiniLayoutKey.self] }
        set { self[MiniLayoutKey.self] = newValue }
    }
}

struct MiniReadingColumn: ViewModifier {
    @Environment(\.miniLayout) private var layout

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: layout == .phone ? .infinity : 640)
            .frame(maxWidth: .infinity)
    }
}

struct MiniIPadShell: View {
    @Binding var selection: AppModel.Tab
    let player: PlayerController

    var body: some View {
        GeometryReader { geometry in
            let layout = MiniLayout(tabletWidth: geometry.size.width)
            HStack(spacing: 0) {
                if layout != .compact {
                    sidebar(width: layout == .wide ? 200 : 184)
                    Divider()
                }
                ZStack {
                    page(.explore) { SearchView() }
                    page(.play) { PlayerView(player: player) }
                    page(.downloads) { DownloadsView() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if layout == .compact {
                    HStack(spacing: 8) { destinations(sidebar: false) }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.bar)
                        .overlay(alignment: .top) { Divider() }
                }
            }
            .environment(\.miniLayout, layout)
        }
    }

    private func page<Content: View>(_ tab: AppModel.Tab, @ViewBuilder content: () -> Content) -> some View {
        content()
            .opacity(selection == tab ? 1 : 0)
            .allowsHitTesting(selection == tab)
            .accessibilityHidden(selection != tab)
    }

    private func sidebar(width: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 8) { destinations(sidebar: true) }
                .padding(12)
        }
        .frame(width: width)
        .background {
            Color(uiColor: .secondarySystemBackground).ignoresSafeArea(edges: .vertical)
        }
    }

    private func destinations(sidebar: Bool) -> some View {
        Group {
            destination(.explore, "探索", icon: "magnifyingglass", id: "explore", sidebar: sidebar)
            destination(.play, "播放", icon: "play.circle", id: "play", sidebar: sidebar)
            destination(.downloads, "媒体库", icon: "music.note.list", id: "library", sidebar: sidebar)
        }
    }

    private func destination(
        _ tab: AppModel.Tab, _ title: LocalizedStringKey, icon: String, id: String, sidebar: Bool
    ) -> some View {
        let selected = selection == tab
        return Button {
            selection = tab
        } label: {
            let layout = sidebar ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 4))
            layout {
                Image(systemName: icon).accessibilityHidden(true)
                Text(title)
            }
            .font((sidebar ? Font.title3 : .body).weight(selected ? .semibold : .regular))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: sidebar ? .leading : .center)
            .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .primary)
            .background(selected ? Color.primary : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("mini-\(sidebar ? "sidebar" : "tab")-\(id)")
    }
}
