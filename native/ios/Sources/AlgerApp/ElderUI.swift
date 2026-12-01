import Foundation
import SwiftUI

/// 极简版大字号样式（长辈友好）。
enum ElderUI {
    /// 页面标题。
    static let titleFont = Font.title.bold()
    /// 大按钮文字。
    static let buttonFont = Font.title2.weight(.semibold)
    /// 列表主标题。
    static let rowTitleFont = Font.title3.weight(.medium)
    /// 次要信息。
    static let captionFont = Font.subheadline

    static func roundIcon(_ systemImage: String, isSelected: Bool = false) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
            .frame(width: 36, height: 36)
            .background(Color.primary.opacity(isSelected ? 1 : 0.12), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    /// 大号圆角按钮（最小点击区域 56pt）。
    static func bigButton(title: String, systemImage: String? = nil) -> some View {
        HStack(spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 22, weight: .semibold))
            }
            Text(title).font(buttonFont)
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 56)
        .padding(.horizontal, 16)
        .foregroundStyle(.primary)
        .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
    }
}

extension View {
    @ViewBuilder
    func miniRemoveAction(_ title: LocalizedStringKey, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        if enabled {
            contentShape(Rectangle())
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive, action: action) { Label(title, systemImage: "trash") }
                }
                .contextMenu {
                    Button(role: .destructive, action: action) { Label(title, systemImage: "trash") }
                }
        } else {
            self
        }
    }
}
