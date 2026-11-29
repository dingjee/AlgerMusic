import AlgerKit
import Foundation
import XCTest

/// 动态音源 / 最佳候选解析的 Swift 解码夹具回归。
///
/// 不发起任何 FFI 调用；形状与 `crates/alger-bridge` dispatch 的
/// serde 输出（camelCase）逐字段对齐。覆盖：
/// - `src.customSources.list` 总览（CustomSourcesOverview / CustomSourceEntry）
/// - 敏感请求头只回名称、不回值（headers 数组形态）
/// - `src.customSources.verify` 实测结果（CustomSourceVerification）
/// - `src.customSources.search` 命中（CustomSourceSearchHit）
/// - `src.resolve` + `bestAvailable` 结果与候选清单（ResolvedBestAudio），
///   含稳定 `source` id（netease / 内置音源 / 动态音源）供 excludeSources 回传
final class SourceBridgeTests: XCTestCase {
    // MARK: - src.customSources.list

    func test_overview_parses_sources_and_masks_header_values() {
        let payload: [String: Any] = [
            "version": 1,
            "updatedAt": 1_794_807_000_000,
            "rollbackAvailable": true,
            "loadIssue": NSNull(),
            "sources": [
                [
                    "id": "my-meting",
                    "name": "My Meting",
                    "enabled": true,
                    "protocol": "meting",
                    "baseUrl": "https://meting.example.com/",
                    "server": "netease",
                    "capabilities": ["search": true, "resolve": true, "download": true],
                    "headers": ["Authorization"],
                ],
                [
                    "id": "my-generic",
                    "name": "My Generic",
                    "enabled": false,
                    "protocol": "generic",
                    "baseUrl": "https://generic.example.com/resolve",
                    "responseUrlPath": "data.url",
                    "capabilities": ["search": false, "resolve": true, "download": false],
                    "headers": [],
                ],
            ],
        ]
        let overview = CustomSourcesOverview.parse(payload)
        XCTAssertEqual(overview.version, 1)
        XCTAssertNotNil(overview.updatedAt)
        XCTAssertTrue(overview.rollbackAvailable)
        XCTAssertNil(overview.loadIssue)
        XCTAssertEqual(overview.sources.count, 2)

        let meting = overview.sources[0]
        XCTAssertEqual(meting.id, "my-meting")
        XCTAssertTrue(meting.enabled)
        XCTAssertEqual(meting.proto, "meting")
        XCTAssertEqual(meting.baseUrl, "https://meting.example.com/")
        XCTAssertEqual(meting.server, "netease")
        XCTAssertTrue(meting.capabilities.search)
        XCTAssertTrue(meting.capabilities.download)
        XCTAssertEqual(meting.headerNames, ["Authorization"])

        let generic = overview.sources[1]
        XCTAssertFalse(generic.enabled)
        XCTAssertEqual(generic.proto, "generic")
        XCTAssertEqual(generic.responseUrlPath, "data.url")
        XCTAssertFalse(generic.capabilities.search)
        XCTAssertFalse(generic.capabilities.download)
    }

    func test_entry_requires_non_empty_id() {
        XCTAssertNil(CustomSourceEntry.parse([:]))
        XCTAssertNil(CustomSourceEntry.parse(["name": "no id"]))
        XCTAssertNotNil(CustomSourceEntry.parse(["id": "x", "baseUrl": "https://a.example.com/"]))
    }

    // MARK: - 能力默认：播放可用 / 下载受限

    func test_capabilities_default_allow_playback_but_restrict_download() {
        // 默认：可解析（可流播）、**不可下载**、不搜索。
        let caps = CustomSourceCapabilities()
        XCTAssertTrue(caps.resolve, "默认可流播")
        XCTAssertFalse(caps.download, "默认不得允许下载")
        XCTAssertFalse(caps.search)

        // 未显式声明 download 的来源 → 下载受限（播放照常）。
        guard let unknown = CustomSourceEntry.parse([
            "id": "unknown",
            "baseUrl": "https://u.example.com/",
            "capabilities": ["resolve": true],
        ]) else {
            return XCTFail("必须解析成功")
        }
        XCTAssertTrue(unknown.allowsPlayback)
        XCTAssertFalse(unknown.allowsDownload, "未知来源默认不可下载")

        // 显式声明 download:true 的现有来源继续有效（不回归）。
        guard let allowed = CustomSourceEntry.parse([
            "id": "allowed",
            "baseUrl": "https://a.example.com/",
            "capabilities": ["resolve": true, "download": true],
        ]) else {
            return XCTFail("必须解析成功")
        }
        XCTAssertTrue(allowed.allowsDownload)
        XCTAssertTrue(allowed.allowsPlayback)
    }

    // MARK: - src.customSources.verify

    func test_verification_parses_ok_and_failure_shapes() {
        let ok = CustomSourceVerification.parse([
            "id": "my-meting",
            "ok": true,
            "br": 999_000,
            "size": 30_000_000,
            "format": "flac",
            "detail": "地址可用：https://x/y.flac",
        ])
        XCTAssertTrue(ok.ok)
        XCTAssertEqual(ok.br, 999_000)
        XCTAssertEqual(ok.format, "flac")

        let failed = CustomSourceVerification.parse([
            "id": "my-meting",
            "ok": false,
            "br": 0,
            "size": 0,
            "format": "",
            "detail": "地址不可用：HTTP 404",
        ])
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.detail, "地址不可用：HTTP 404")
    }

    // MARK: - src.customSources.search

    func test_search_hit_parses_meting_song_array_item() {
        let hits = ([
            [
                "id": "1295824647",
                "name": "彩虹下面",
                "artist": "赵雷",
                "album": "无法长大",
                "picUrl": "https://p.example.com/x.jpg",
                "url": "",
            ],
            ["name": ""], // 无名条目丢弃
        ] as [[String: Any]]).compactMap { CustomSourceSearchHit.parse($0) }
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].id, "1295824647")
        XCTAssertEqual(hits[0].name, "彩虹下面")
        XCTAssertEqual(hits[0].artist, "赵雷")
        XCTAssertEqual(hits[0].album, "无法长大")
        XCTAssertEqual(hits[0].picUrl, "https://p.example.com/x.jpg")
    }

    // MARK: - src.resolve + bestAvailable

    func test_best_resolve_picks_lossless_and_lists_verified_candidates() {
        let payload: [String: Any] = [
            "url": "https://cdn.example.com/2.flac",
            "br": 999_000,
            "size": 30_000_000,
            "format": "flac",
            "source": "fixture-flac",
            "sourceLabel": "fixture-flac",
            "thirdParty": true,
            "note": "最佳可用：2 个通过验证的候选，已选 fixture-flac（flac / 999kbps）",
            "candidates": [
                [
                    "url": "https://cdn.example.com/2.flac",
                    "br": 999_000,
                    "size": 30_000_000,
                    "format": "flac",
                    "source": "fixture-flac",
                    "sourceLabel": "fixture-flac",
                    "thirdParty": true,
                ],
                [
                    "url": "https://cdn.example.com/1.mp3",
                    "br": 320_000,
                    "size": 11_315_840,
                    "format": "mp3",
                    "source": "fixture-mp3",
                    "sourceLabel": "fixture-mp3",
                    "thirdParty": true,
                ],
            ],
        ]
        guard let resolved = ResolvedBestAudio.parse(payload) else {
            return XCTFail("必须解析成功")
        }
        XCTAssertEqual(resolved.format, "flac")
        XCTAssertEqual(resolved.source, "fixture-flac")
        XCTAssertEqual(resolved.candidates.count, 2)
        // 稳定 source id 可用于 excludeSources 回传。
        XCTAssertEqual(Set(resolved.candidates.map(\.source)), ["fixture-flac", "fixture-mp3"])
        XCTAssertEqual(resolved.candidates[1].source, "fixture-mp3")
        XCTAssertEqual(resolved.candidates[1].br, 320_000)
    }

    func test_best_resolve_official_shape_has_stable_netease_source() {
        let payload: [String: Any] = [
            "url": "https://music.163.com/x.mp3",
            "br": 320_000,
            "size": 11_315_840,
            "format": "mp3",
            "source": "netease",
            "sourceLabel": "网易云官方",
            "thirdParty": false,
            "note": NSNull(),
            "candidates": [],
        ]
        guard let resolved = ResolvedBestAudio.parse(payload) else {
            return XCTFail("必须解析成功")
        }
        XCTAssertEqual(resolved.source, "netease")
        XCTAssertFalse(resolved.thirdParty)
        XCTAssertNil(resolved.note)
    }

    func test_best_resolve_rejects_missing_url() {
        XCTAssertNil(ResolvedBestAudio.parse(["br": 320_000]))
        XCTAssertNil(ResolvedCandidate.parse(["br": 320_000]))
    }
}
