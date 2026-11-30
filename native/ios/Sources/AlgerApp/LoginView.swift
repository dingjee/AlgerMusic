import AlgerKit
import SwiftUI
import WebKit

/// 登录页（**WKWebView 仅用于登录**；主界面没有 WebView）。
///
/// 流程：打开网易云登录页 → 轮询 `WKHTTPCookieStore` → 出现官方网易域
/// 的合格 `MUSIC_U` → 交付 **名值对** `MUSIC_U=值` 交桥接校验并事务
/// 落盘 → 刷新会话确认 `loggedIn` 后才关闭本页。
///
/// - 登录页用 **非持久化** 数据存储（与 macOS 一致）：上次残留的旧
///   Cookie（可能已失效）不会被自动再次提交而阻断重新登录；
///   App 侧会话照旧由桥接落盘，互不影响。
/// - 校验失败后，新 Cookie 会自动提交，同一个 Cookie 可手动重试。
/// - 不注入脚本、不设置页面 UA、不打印 Cookie。
struct LoginView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// 官方登录地址（与 macOS 登录窗口一致，含尾斜杠）。
    private static let loginURL = URL(string: "https://music.163.com/#/login/")!
    /// 无 Cookie 提示前的最长等待。
    private static let waitHintSeconds: TimeInterval = 180

    @State private var webView: WKWebView?
    @State private var status = "请在下方完成登录"
    @State private var canRetry = false
    @State private var retryRequested = false
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Text(status)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if canRetry {
                        Button("重试") { retryRequested = true }
                            .buttonStyle(.bordered)
                    }
                }
                .font(ElderUI.captionFont)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                if let webView {
                    WebViewContainer(webView: webView)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("登录网易云音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .font(ElderUI.buttonFont)
                        .disabled(isSubmitting)
                }
            }
        }
        .topToast()
        .interactiveDismissDisabled(isSubmitting)
        .onChange(of: model.hasWiFi) { available in
            if !available { webView?.stopLoading(); dismiss() }
        }
        .onDisappear { webView?.stopLoading() }
        .task {
            // 非持久化存储：页面关闭后网页侧 Cookie 不残留，旧凭据不会
            // 在下次打开登录页时被自动提交。
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: .zero, configuration: configuration)
            webView = web
            web.load(URLRequest(url: Self.loginURL))
            await pollForCookie(web)
        }
    }

    private func pollForCookie(_ web: WKWebView) async {
        let waitDeadline = Date().addingTimeInterval(Self.waitHintSeconds)
        var attemptedCookie: String?
        while !Task.isCancelled {
            let cookie = await musicCookie(in: web)
            guard !Task.isCancelled else { return }
            if let cookie, cookie != attemptedCookie || retryRequested {
                attemptedCookie = cookie
                retryRequested = false
                canRetry = false
                isSubmitting = true
                status = "正在登录…"
                let isLoggedIn = await model.completeLogin(cookie: cookie)
                isSubmitting = false
                guard !Task.isCancelled else { return }
                if isLoggedIn {
                    model.toasts.dismissOnFocusLoss()
                    model.toasts.show("已登录", level: .success)
                    dismiss()
                    return
                }
                status = "请在下方完成登录"
                model.toasts.show("登录失败，请重试或重新登录。", level: .error, needsAttention: true)
                canRetry = true
            } else if cookie == nil {
                attemptedCookie = nil
                retryRequested = false
                canRetry = false
                status = Date() >= waitDeadline
                    ? "尚未检测到登录，请在下方完成登录。"
                    : "请在下方完成登录"
            }
            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                return
            }
        }
    }

    private func musicCookie(in web: WKWebView) async -> String? {
        // iOS 16 只有回调版本（async 的 allCookies() 是 iOS 17+）。
        let store = web.configuration.websiteDataStore.httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        return LoginCookie.pair(from: cookies)
    }
}

/// WKWebView 的 SwiftUI 包装（UIKit representable）。
struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
