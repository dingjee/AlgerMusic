import Foundation

/// 从 WebView 取得桥接 API 所需的 `MUSIC_U=值` 名值对。
public enum LoginCookie {
    private static let name = "MUSIC_U"
    private static let officialDomain = "music.163.com"

    private static func isAcceptable(_ cookie: HTTPCookie, now: Date) -> Bool {
        guard cookie.name == name else { return false }
        let domain = cookie.domain.lowercased()
        guard domain == officialDomain || domain.hasSuffix(".\(officialDomain)") else {
            return false
        }
        guard !cookie.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if let expires = cookie.expiresDate, expires <= now {
            return false
        }
        return true
    }

    /// 从 Cookie 列表产出 `MUSIC_U=值` 名值对；没有合格 Cookie 时返回 nil。
    public static func pair(from cookies: [HTTPCookie], now: Date = Date()) -> String? {
        guard let cookie = cookies.first(where: { isAcceptable($0, now: now) }) else {
            return nil
        }
        return "\(name)=\(cookie.value)"
    }
}
