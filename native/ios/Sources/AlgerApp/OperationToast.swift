import AlgerKit
import SwiftUI

@MainActor
final class ToastCenter: ObservableObject {
    enum Level: Equatable {
        case info, success, warning, error

        var icon: String {
            switch self {
            case .info: return "info.circle.fill"
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "exclamationmark.octagon.fill"
            }
        }

        var tint: Color {
            switch self {
            case .info: return .secondary
            case .success: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }

        var duration: UInt64 {
            switch self {
            case .info, .success: return 3_000_000_000
            case .warning, .error: return 5_000_000_000
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let message: String
        let level: Level
        let needsAttention: Bool
    }

    @Published private(set) var current: Entry?
    private var expiry: Task<Void, Never>?

    func show(_ message: String, level: Level = .info, needsAttention: Bool = false) {
        let line = message.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if let current {
            if current.message == line && current.level == level && current.needsAttention == needsAttention { return }
            if current.needsAttention && !needsAttention { return }
        }
        expiry?.cancel()
        let entry = Entry(message: line, level: level, needsAttention: needsAttention)
        current = entry
        if !needsAttention {
            expiry = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: level.duration)
                    self?.dismiss(id: entry.id)
                } catch {}
            }
        }
    }

    func show(_ error: Error, level: Level = .error, needsAttention: Bool = false) {
        if error is CancellationError { return }
        if let error = error as? URLError, error.code == .cancelled { return }
        if let error = error as? FFIClientError, case .closed = error { return }
        show(DownloadStore.describe(error), level: level, needsAttention: needsAttention)
    }

    func dismissOnFocusLoss(id: UUID? = nil) {
        guard let current, current.needsAttention, id == nil || id == current.id else { return }
        dismiss(id: current.id)
    }

    func dismiss(id: UUID) {
        guard current?.id == id else { return }
        expiry?.cancel()
        expiry = nil
        current = nil
    }
}

private struct TopToast: ViewModifier {
    @EnvironmentObject private var toasts: ToastCenter

    func body(content: Content) -> some View {
        let focusedID = toasts.current.flatMap { $0.needsAttention ? $0.id : nil }
        content
            .simultaneousGesture(TapGesture().onEnded {
                if let focusedID { toasts.dismissOnFocusLoss(id: focusedID) }
            }, including: focusedID == nil ? .subviews : .all)
            .overlay(alignment: .top) {
                if let toast = toasts.current {
                    HStack(spacing: 8) {
                        Image(systemName: toast.level.icon)
                            .foregroundStyle(toast.level.tint)
                            .accessibilityHidden(true)
                        Text(toast.message)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel(toast.message)
                        if toast.needsAttention {
                            Button { toasts.dismiss(id: toast.id) } label: {
                                Image(systemName: "xmark")
                                    .frame(width: 26, height: 26)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭提示")
                        }
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(toast.level.tint.opacity(0.35)))
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .allowsHitTesting(toast.needsAttention)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: toasts.current?.id)
    }
}

extension View {
    func topToast() -> some View { modifier(TopToast()) }
}
