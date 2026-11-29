import CoreGraphics
import Foundation

/// iPad 窗口按可用宽度选择导航与播放器的呈现方式。键盘和短窗口
/// 只改变高度，不会使正在播放的右栏突然变成模态弹层。
public struct AdaptiveLayoutPolicy: Equatable, Sendable {
    public var regularMinWidth: CGFloat = 640
    public var sidebarExitWidth: CGFloat = 616
    public var dockedMinWidth: CGFloat = 1080
    public var dockedExitWidth: CGFloat = 1056
    public var sidebarWidth: CGFloat = 216
    public var dockedPanelWidth: CGFloat = 320
    public var minContentWidth: CGFloat = 500

    public init() {}

    public enum NavigationMode: Equatable, Sendable {
        case compactTabs
        case sidebar
    }

    public enum PanelMode: Equatable, Sendable {
        case sheet
        case docked
    }

    public struct Decision: Equatable, Sendable {
        public let navigation: NavigationMode
        public let panel: PanelMode
        public let sidebarWidth: CGFloat
        public let panelWidth: CGFloat
    }

    /// 上次落定的形态决定退出阈值，拖动窗口边缘时不会来回切换。
    public func decide(width: CGFloat, previous: Decision?) -> Decision {
        let sidebarThreshold = previous?.navigation == .sidebar ? sidebarExitWidth : regularMinWidth
        guard width.isFinite, width >= sidebarThreshold else {
            return Decision(navigation: .compactTabs, panel: .sheet, sidebarWidth: 0, panelWidth: 0)
        }

        let dockedThreshold = previous?.panel == .docked ? dockedExitWidth : dockedMinWidth
        let canDock = width >= dockedThreshold
            && width - sidebarWidth - dockedPanelWidth >= minContentWidth
        return Decision(
            navigation: .sidebar,
            panel: canDock ? .docked : .sheet,
            sidebarWidth: sidebarWidth,
            panelWidth: canDock ? dockedPanelWidth : 0
        )
    }
}
