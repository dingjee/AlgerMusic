import Foundation

// MARK: - Spotify 曲目 ↔ 目录候选 匹配引擎（纯函数）
//
// 匹配信号：**曲名 + 艺人 + 专辑 + 时长**（可得时）。没有网络请求，
// 输入候选由调用方提供（本机曲库 / `BridgeService.searchSongs` 结果）。
//
// 铁律：候选的 `neteaseID` 只来自网易目录或本机曲库；**绝不把 Spotify
// ID 当网易 id 用**。歧义 / 不明作者的结果一律 `ambiguous`，由用户在
// 界面里手动确认后才播放或下载（不自动落地）。

/// 一个可匹配的目录候选（网易搜索结果或本机曲目）。
public struct SpotifyMatchCandidate: Equatable, Identifiable {
    public enum Source: Equatable {
        case netease
        case localLibrary
    }

    public var source: Source
    /// 网易数字 id（本机曲目带元数据时才有；否则 0）。
    public var neteaseID: Int64
    public var name: String
    /// 艺人展示串（`RemoteSong.artistText` / 本机曲目的艺人标签）。
    public var artistText: String
    public var albumName: String
    public var durationMs: Int64
    /// 本机候选的文件绝对路径（`localLibrary` 才有）。
    public var localPath: String?

    public var id: String {
        switch source {
        case .netease: return "netease:\(neteaseID)"
        case .localLibrary: return "local:\(localPath ?? "")"
        }
    }

    public init(
        source: Source,
        neteaseID: Int64,
        name: String,
        artistText: String,
        albumName: String,
        durationMs: Int64,
        localPath: String? = nil
    ) {
        self.source = source
        self.neteaseID = neteaseID
        self.name = name
        self.artistText = artistText
        self.albumName = albumName
        self.durationMs = durationMs
        self.localPath = localPath
    }

    /// 从网易搜索结果生成候选。
    public init(song: RemoteSong) {
        self.init(
            source: .netease,
            neteaseID: song.id,
            name: song.name,
            artistText: song.artistText,
            albumName: song.album.name,
            durationMs: song.durationMs
        )
    }

    /// 从本机曲库曲目生成候选。
    ///
    /// - 艺人 / 专辑用 **原始标签**（空 = 不明作者），**不用**展示占位
    ///   （占位会污染匹配打分）。
    public init(track: TrackRecord) {
        self.init(
            source: .localLibrary,
            neteaseID: track.neteaseId,
            name: track.displayTitle,
            artistText: track.artist,
            albumName: track.album,
            durationMs: Int64(track.durationMs),
            localPath: track.path
        )
    }
}

/// 匹配裁决：`confident`（曲名+艺人都精确命中，自动推荐）/
/// `ambiguous`（曲名命中但艺人不明 / 多义 / 疑似变体，需手动确认）/
/// `none`（没有像样的候选）。
public enum SpotifyMatchVerdict: Equatable {
    case confident([SpotifyMatchCandidate])
    case ambiguous([SpotifyMatchCandidate])
    case none
}

public enum SpotifyTrackMatcher {
    /// 时长匹配容差（毫秒）。
    public static let durationToleranceMs: Int64 = 3_000

    /// 给一个 Spotify 曲目裁决候选列表（按总分降序，原顺序稳定）。
    public static func verdict(
        for track: SpotifyImportedTrack,
        candidates: [SpotifyMatchCandidate]
    ) -> SpotifyMatchVerdict {
        let targetName = SpotifyTextKey.normalizedName(track.name)
        guard !targetName.isEmpty else { return .none }
        let targetAlbum = SpotifyTextKey.normalizedAlbum(track.albumName)

        struct Scored {
            var candidate: SpotifyMatchCandidate
            var nameScore: Int
            var artistScore: Int
            var total: Int
            var index: Int
        }

        var scored: [Scored] = []
        for candidate in candidates {
            let candidateName = SpotifyTextKey.normalizedName(candidate.name)
            guard !candidateName.isEmpty else { continue }
            let nameScore = nameScore(target: targetName, candidate: candidateName)
            guard nameScore > 0 else { continue }
            // 艺人拆分要在 **原始串** 上做（normalized 已把「/」剥掉，
            // 再拆分会把多艺人串当成一个整体）。
            let artistScore = Self.artistScore(target: track.artistName, candidate: candidate.artistText)
            let albumScore = targetAlbum.isEmpty ? 0
                : SpotifyTextKey.normalizedAlbum(candidate.albumName) == targetAlbum ? 1 : 0
            let durationScore = durationScore(track: track.durationMs, candidate: candidate.durationMs)
            scored.append(
                Scored(
                    candidate: candidate,
                    nameScore: nameScore,
                    artistScore: artistScore,
                    total: nameScore + artistScore + albumScore + durationScore,
                    index: scored.count
                )
            )
        }
        guard !scored.isEmpty else { return .none }

        // 总分降序；同分保持原顺序（Swift 排序不稳定，用原下标显式定序）。
        scored.sort { lhs, rhs in
            lhs.total != rhs.total ? lhs.total > rhs.total : lhs.index < rhs.index
        }

        // 曲名+艺人精确命中 → confident；其余可播候选一律 ambiguous（用户确认）。
        let exact = scored.filter { $0.nameScore == 2 && $0.artistScore == 2 }
        if exact.count == 1 {
            return .confident([exact[0].candidate])
        }
        if exact.count > 1 {
            // 多个「完全一致」的候选（不同发行版本等）→ 多义，交给用户。
            return .ambiguous(exact.map(\.candidate))
        }
        let fuzzy = scored.filter { $0.nameScore == 2 || ($0.nameScore == 1 && $0.artistScore == 2) }
        if !fuzzy.isEmpty {
            return .ambiguous(fuzzy.map(\.candidate))
        }
        return .none
    }

    // MARK: - 打分

    /// 曲名：完全一致 = 2；一边包含另一边（现场版 / 版本后缀）= 1；否则 0。
    public static func nameScore(target: String, candidate: String) -> Int {
        if target == candidate { return 2 }
        if target.count >= 4, candidate.contains(target) { return 1 }
        if candidate.count >= 4, target.contains(candidate) { return 1 }
        return 0
    }

    /// 艺人：任一艺人部分精确命中 = 2；任一边不明（空）= 0（不算冲突，
    /// 但也不给置信）；有值但不相交 = 0（视为冲突候选，需确认）。
    public static func artistScore(target: String, candidate: String) -> Int {
        guard !target.isEmpty, !candidate.isEmpty else { return 0 }
        let targetParts = Set(SpotifyTextKey.artistParts(target))
        let candidateParts = Set(SpotifyTextKey.artistParts(candidate))
        return targetParts.isDisjoint(with: candidateParts) ? 0 : 2
    }

    /// 时长：都可得且差值在容差内 = 1；任一边未知 = 0；超出 = 0。
    public static func durationScore(track: Int64, candidate: Int64) -> Int {
        guard track > 0, candidate > 0 else { return 0 }
        return abs(track - candidate) <= durationToleranceMs ? 1 : 0
    }
}
