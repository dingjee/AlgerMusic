import AlgerKit
import Foundation
import XCTest

/// 登录 Cookie 名值对采集测试。
///
/// 回归背景：登录页曾把 `MUSIC_U` 的 **裸值** 直接交给桥接，而桥接在
/// 联网校验前要求 Cookie 串包含 `MUSIC_U`，登录必然失败。这里用模拟
/// Cookie 固定住「交付 `MUSIC_U=值` 名值对 + 只收官方域合格 Cookie」
/// 的约定。
final class LoginCookieTests: XCTestCase {
    private func cookie(
        name: String,
        value: String,
        domain: String,
        expires: Date? = nil
    ) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: "/",
        ]
        if let expires { properties[.expires] = expires }
        guard let cookie = HTTPCookie(properties: properties) else {
            fatalError("测试 Cookie 构造失败：\(name)@\(domain)")
        }
        return cookie
    }

    /// 回归主用例：必须交付 `MUSIC_U=值` 名值对，而不是裸值。
    func testDeliversNameValuePairInsteadOfBareValue() {
        let pair = LoginCookie.pair(from: [
            cookie(name: "MUSIC_U", value: "tok123", domain: ".music.163.com"),
        ])
        XCTAssertEqual(pair, "MUSIC_U=tok123")
        XCTAssertNotEqual(pair, "tok123", "裸值会被桥接在联网前直接拒绝")
    }

    /// 值里的转义字符原样保留（对照 Rust 侧 cookie 解析用例）。
    func testPreservesEscapedValue() {
        let pair = LoginCookie.pair(from: [
            cookie(name: "MUSIC_U", value: "abc%2Fdef==", domain: "music.163.com"),
        ])
        XCTAssertEqual(pair, "MUSIC_U=abc%2Fdef==")
    }

    func testAcceptsOfficialHostAndSubdomain() {
        for domain in ["music.163.com", ".music.163.com", "sub.music.163.com", "Music.163.com"] {
            let pair = LoginCookie.pair(from: [
                cookie(name: "MUSIC_U", value: "v", domain: domain),
            ])
            XCTAssertEqual(pair, "MUSIC_U=v", "官方网易域 \(domain) 应接受")
        }
    }

    func testSkipsThirdPartySource() {
        for domain in [
            "example.com",
            "163.com", // 裸后缀不算官方域
            "music.163.com.evil.com", // 官方域前缀的仿冒域
            "evil-music.163.com",
            "xmusc.163.com",
        ] {
            let pair = LoginCookie.pair(from: [
                cookie(name: "MUSIC_U", value: "v", domain: domain),
            ])
            XCTAssertNil(pair, "第三方来源 \(domain) 必须跳过")
        }
    }

    func testSkipsEmptyValue() {
        XCTAssertNil(LoginCookie.pair(from: [
            cookie(name: "MUSIC_U", value: "", domain: ".music.163.com"),
        ]), "空值必须跳过")
        XCTAssertNil(LoginCookie.pair(from: [
            cookie(name: "MUSIC_U", value: "   ", domain: ".music.163.com"),
        ]), "纯空白值必须跳过")
    }

    func testSkipsExpiredCookieButKeepsSessionCookie() {
        let now = Date()
        let expired = cookie(
            name: "MUSIC_U",
            value: "stale",
            domain: ".music.163.com",
            expires: now.addingTimeInterval(-60)
        )
        XCTAssertNil(LoginCookie.pair(from: [expired], now: now), "已过期必须跳过")
        // 会话 Cookie（无过期时间）不受影响。
        let session = cookie(name: "MUSIC_U", value: "fresh", domain: ".music.163.com")
        XCTAssertEqual(LoginCookie.pair(from: [session], now: now), "MUSIC_U=fresh")
    }

    func testSkipsCaseMismatchedName() {
        XCTAssertNil(LoginCookie.pair(from: [
            cookie(name: "music_u", value: "v", domain: ".music.163.com"),
        ]), "Cookie 名区分大小写，桥接只认 MUSIC_U")
    }

    func testPicksMusicUAroundNoise() {
        let pair = LoginCookie.pair(from: [
            cookie(name: "__csrf", value: "csrf", domain: ".music.163.com"),
            cookie(name: "NMTID", value: "x", domain: ".music.163.com"),
            cookie(name: "MUSIC_A", value: "decoy", domain: ".music.163.com"),
            cookie(name: "MUSIC_U", value: "real", domain: ".music.163.com"),
        ])
        XCTAssertEqual(pair, "MUSIC_U=real")
    }
}
