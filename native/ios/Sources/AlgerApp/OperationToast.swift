import SwiftUI

/// 顶部操作提示（**一条**；随真实阶段原地更新）。
///
/// - **真实阶段**：解析音源 → 真正开始播放 / 等待联网 / 下载完成 /
///   下载失败 / 入单结果，全部来自真实回调（`onPlaybackStarted`、
///   下载队列事件、入单结果），**没有假进度**；
/// - **一条**：同一时刻只有一条提示；新的操作 **替换** 旧的（同一次操作
///   内原地更新文案，不刷屏）；
/// - **不吞触摸**：提示本身不接收触摸事件（`.allowsHitTesting(false)`），
///   不会挡住下面的内容；
/// - **自动消失**：成功 / 失败几秒后自动收起；失败的下载仍保留在下载中心
///   可重试。
struct OperationToast: Identifiable, Equatable {
    /// 提示类型。
    enum Kind: Equatable {
        /// 进行中（下一阶段会原地更新它）。
        case progress
        /// 中性说明（等待联网等；同样自动消失）。
        case info
        /// 成功。
        case success
        /// 失败（下载中心仍保留可重试入口）。
        case failure

        var systemImage: String {
            switch self {
            case .progress: return "arrow.triangle.2.circlepath"
            case .info: return "info.circle"
            case .success: return "checkmark.circle.fill"
            case .failure: return "exclamationmark.triangle.fill"
            }
        }

        var tint: Color {
            switch self {
            case .progress: return Color.secondary
            case .info: return Color.secondary
            case .success: return Color.green
            case .failure: return Color.orange
            }
        }
    }

    /// 提示 id（同一次操作内不变 → 原地更新，不新增一条）。
    let id: UUID
    /// 类型。
    var kind: Kind
    /// 主文案（一句话）。
    var message: String
    /// 补充说明（歌名 / 歌单名 / 失败原因）。
    var detail: String?

    init(id: UUID = UUID(), kind: Kind = .progress, message: String, detail: String? = nil) {
        self.id = id
        self.kind = kind
        self.message = message
        self.detail = detail
    }
}

/// 顶部操作提示视图（**EnvironmentObject `AppModel`**）。
///
/// 宿主用法（iPhone 壳由 A 挂到既有顶部 overlay）：
/// ```swift
/// .overlay(alignment: .top) { OperationToastView() }
/// ```
struct OperationToastView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let toast = model.operationToast {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: toast.kind.systemImage)
                    .foregroundStyle(toast.kind.tint)
                    .font(.system(size: 15, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(toast.message)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    if let detail = toast.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5)
            )
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            // **不吞触摸**：提示浮在内容上，但点击直接穿透到下面的界面。
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText(toast))
        }
    }

    /// 无障碍朗读（一条完整的话）。
    private func accessibilityText(_ toast: OperationToast) -> String {
        guard let detail = toast.detail, !detail.isEmpty else { return toast.message }
        return "\(toast.message). \(detail)"
    }
}
