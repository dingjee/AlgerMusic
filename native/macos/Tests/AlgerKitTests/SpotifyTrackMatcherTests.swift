import AlgerKit
import Foundation
import XCTest

/// 匹配引擎回归（iOS 夹具移植）：曲名 + 艺人 + 专辑/时长信号、
/// **歧义裁决**、归一化、排序。
final class SpotifyTrackMatcherTests: XCTestCase {
    private let track = SpotifyImportedTrack(
        uri: "spotify:track:1",
        name: "Sunny Road",
        artistName: "Luna Vale",
        albumName: "Midnight Tape",
        durationMs: 205_000
    )

    private func netease(
        id: Int64,
        name: String,
        artist: String,
        album: String = "Midnight Tape",
        durationMs: Int64 = 205_000
    ) -> SpotifyMatchCandidate {
        SpotifyMatchCandidate(
            source: .netease,
            neteaseID: id,
            name: name,
            artistText: artist,
            albumName: album,
            durationMs: durationMs
        )
    }

    // MARK: - confident

    func testExactNameAndArtistIsConfident() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 42, name: "Sunny Road", artist: "Luna Vale"),
            netease(id: 43, name: "Unrelated", artist: "Someone"),
        ])
        guard case .confident(let candidates) = verdict else {
            return XCTFail("曲名+艺人精确命中应为 confident，实际 \(verdict)")
        }
        XCTAssertEqual(candidates.map(\.neteaseID), [42], "网易数字 id 原样保留（不是 Spotify id 转的）")
    }

    func testAlbumMismatchButDurationWithinToleranceIsStillConfident() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 7, name: "Sunny Road", artist: "Luna Vale", album: "Deluxe Edition", durationMs: 206_500),
        ])
        guard case .confident(let candidates) = verdict else {
            return XCTFail("曲名+艺人命中且时长在容差内应为 confident")
        }
        XCTAssertEqual(candidates.first?.neteaseID, 7)
    }

    func testUnknownArtistOnBothSidesIsNotConfident() throws {
        let noArtist = SpotifyImportedTrack(uri: "spotify:track:2", name: "Sunny Road", artistName: "", albumName: "", durationMs: 0)
        let verdict = SpotifyTrackMatcher.verdict(for: noArtist, candidates: [
            netease(id: 9, name: "Sunny Road", artist: ""),
        ])
        guard case .ambiguous(let candidates) = verdict else {
            return XCTFail("不明作者必须交给用户确认（ambiguous），不得自动 confident")
        }
        XCTAssertEqual(candidates.first?.neteaseID, 9)
    }

    // MARK: - ambiguous

    func testNameMatchButDifferentArtistIsAmbiguous() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 5, name: "Sunny Road", artist: "Other Band"),
        ])
        guard case .ambiguous = verdict else {
            return XCTFail("同名不同艺人必须 ambiguous")
        }
    }

    func testMultipleExactCandidatesAreAmbiguous() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 1, name: "Sunny Road", artist: "Luna Vale", album: "Midnight Tape"),
            netease(id: 2, name: "Sunny Road", artist: "Luna Vale", album: "Live Version", durationMs: 240_000),
        ])
        guard case .ambiguous(let candidates) = verdict else {
            return XCTFail("多个完全一致的候选（不同发行）应为 ambiguous")
        }
        XCTAssertEqual(candidates.count, 2)
    }

    func testFuzzyNameWithExactArtistIsAmbiguous() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 11, name: "Sunny Road (Live)", artist: "Luna Vale"),
        ])
        guard case .ambiguous = verdict else {
            return XCTFail("疑似现场/版本变体应为 ambiguous，由用户确认")
        }
    }

    func testAmbiguousCandidatesAreSortedByScore() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            // 同名不同艺人：2+0+1(专辑)+1(时长) = 4。
            netease(id: 1, name: "Sunny Road", artist: "Someone Else", durationMs: 206_000),
            // 同名不同艺人、时长超容差：2+0+1(专辑)+0 = 3。
            netease(id: 2, name: "Sunny Road", artist: "Another Band", durationMs: 999_999),
        ])
        guard case .ambiguous(let candidates) = verdict else { return XCTFail("不同艺人的同名候选应为 ambiguous") }
        XCTAssertEqual(candidates.map(\.neteaseID), [1, 2], "总分高的候选排前面")
    }

    func testExactNameAndArtistWinsOverFuzzyDespiteDurationMismatch() throws {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 1, name: "Sunny Road", artist: "Someone Else", durationMs: 206_000),
            netease(id: 2, name: "Sunny Road", artist: "Luna Vale", durationMs: 999_999),
        ])
        guard case .confident(let candidates) = verdict else {
            return XCTFail("曲名+艺人精确命中即为 confident（时长不匹配只是不同发行）")
        }
        XCTAssertEqual(candidates.map(\.neteaseID), [2])
    }

    // MARK: - none

    func testIrrelevantCandidatesYieldNone() {
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [
            netease(id: 1, name: "Different Song", artist: "Different Artist"),
            netease(id: 2, name: "Road", artist: "Different Artist"),
        ])
        XCTAssertEqual(verdict, .none)
    }

    func testEmptyCandidateListYieldsNone() {
        XCTAssertEqual(SpotifyTrackMatcher.verdict(for: track, candidates: []), .none)
    }

    func testShortNameSubstringIsNotFuzzyMatch() {
        let short = SpotifyImportedTrack(uri: "s", name: "Up", artistName: "X", albumName: "", durationMs: 0)
        let verdict = SpotifyTrackMatcher.verdict(for: short, candidates: [
            netease(id: 3, name: "Startup", artist: "X"),
        ])
        XCTAssertEqual(verdict, .none, "过短的包含关系不算模糊命中")
    }

    // MARK: - 归一化

    func testCaseAndDiacriticsAndPunctuationInsensitiveName() throws {
        let fancy = SpotifyImportedTrack(uri: "s", name: "Beyoncé — Halo (Remaster)", artistName: "Beyoncé", albumName: "", durationMs: 0)
        let verdict = SpotifyTrackMatcher.verdict(for: fancy, candidates: [
            netease(id: 8, name: "beyonce halo remaster", artist: "beyonce"),
        ])
        guard case .confident(let candidates) = verdict else {
            return XCTFail("归一化后完全一致应为 confident，实际 \(verdict)")
        }
        XCTAssertEqual(candidates.first?.neteaseID, 8)
    }

    func testMultiArtistSlashSeparatedNamesIntersect() throws {
        let collab = SpotifyImportedTrack(uri: "s", name: "Together", artistName: "A-RA / B-RB", albumName: "", durationMs: 0)
        let verdict = SpotifyTrackMatcher.verdict(for: collab, candidates: [
            netease(id: 4, name: "Together", artist: "B-RB feat. Someone"),
        ])
        guard case .confident = verdict else {
            return XCTFail("艺人名任一部分命中（/ 与 feat. 拆分）应为 confident")
        }
    }

    func testLocalLibraryCandidateRoundTrip() throws {
        let candidate = SpotifyMatchCandidate(track: TrackRecord(
            path: "/tmp/a.mp3",
            neteaseId: 77,
            title: "Sunny Road",
            artist: "Luna Vale",
            album: "Midnight Tape",
            durationMs: 205_000
        ))
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [candidate])
        guard case .confident(let candidates) = verdict else { return XCTFail("本机候选也要能匹配") }
        XCTAssertEqual(candidates.first?.source, .localLibrary)
        XCTAssertEqual(candidates.first?.neteaseID, 77)
        XCTAssertEqual(candidates.first?.localPath, "/tmp/a.mp3")
    }

    func testLocalCandidateWithoutArtistIsAmbiguous() throws {
        // 本机曲库的艺人标签缺失 → 不得当成「精确命中」。
        let candidate = SpotifyMatchCandidate(track: TrackRecord(
            path: "/tmp/b.mp3",
            title: "Sunny Road"
        ))
        let verdict = SpotifyTrackMatcher.verdict(for: track, candidates: [candidate])
        guard case .ambiguous = verdict else {
            return XCTFail("本机条目缺艺人标签时必须交给用户确认")
        }
    }

    // MARK: - 打分细节

    func testDurationToleranceBoundary() {
        XCTAssertEqual(SpotifyTrackMatcher.durationScore(track: 200_000, candidate: 203_000), 1, "差 3s（含）内算命中")
        XCTAssertEqual(SpotifyTrackMatcher.durationScore(track: 200_000, candidate: 203_001), 0, "超过 3s 不算")
        XCTAssertEqual(SpotifyTrackMatcher.durationScore(track: 0, candidate: 200_000), 0, "任一边未知不计分")
    }

    func testArtistScoreUnknownDoesNotConflict() {
        XCTAssertEqual(SpotifyTrackMatcher.artistScore(target: "", candidate: "Someone"), 0)
        XCTAssertEqual(SpotifyTrackMatcher.artistScore(target: "Luna", candidate: ""), 0)
        XCTAssertEqual(SpotifyTrackMatcher.artistScore(target: "Luna Vale", candidate: "Other"), 0)
        XCTAssertEqual(SpotifyTrackMatcher.artistScore(target: "Luna Vale", candidate: "luna vale"), 2)
    }
}
