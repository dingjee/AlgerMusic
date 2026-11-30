import Foundation

// MARK: - 已匹配队列（按 **原始行号** 定位）
//
// 把导入歌单里 **已确认匹配** 的条目组装成现有的播放队列：
// - **原曲序**：队列顺序 = Spotify 导出的顺序；
// - **按原始行号定位**：同一首歌在歌单里 **重复出现** 时 **各自占一个位置**，
//   点第 N 行就从队列里的第 N 个位置开始（**不跳回第一条**）；
// - **本机文件消失的条目跳过**：不留悬空队列项。

public enum SpotifyMatchedQueue {
    /// 队列组装结果。
    public struct Result {
        /// 队列项（可播放）。
        public var items: [PlaybackItem] = []
        /// 每个 **原始行号**（歌单里的 0 基下标）在队列里的位置。
        public var entries: [(trackIndex: Int, queueIndex: Int)] = []

        public init() {}

        /// 某个原始行号对应的队列位置（没有匹配 / 不可播放 → nil）。
        public func queueIndex(forTrackIndex index: Int) -> Int? {
            entries.first { $0.trackIndex == index }?.queueIndex
        }
    }

    /// 组装队列。
    ///
    /// - Parameters:
    ///   - playlist: 导入歌单（提供原始顺序与曲目）。
    ///   - matches: 已确认匹配（键 = `SpotifyImportedTrack.matchKey`）。
    ///   - localTrack: 本机路径 → 曲目记录的解析器。
    ///     **文件已经不在时要返回 nil**（调用方负责判存在）——
    ///     返回 nil 的条目会被跳过，不会留下悬空队列项。
    public static func build(
        playlist: SpotifyImportedPlaylist,
        matches: [String: SpotifyConfirmedMatch],
        localTrack: (String) -> TrackRecord?
    ) -> Result {
        var result = Result()
        for (index, track) in playlist.tracks.enumerated() {
            guard let match = matches[track.matchKey] else { continue }
            if match.isNetease {
                result.items.append(.remote(match.song.remoteSong))
            } else if let path = match.localPath, let local = localTrack(path) {
                result.items.append(.local(local))
            } else {
                // 本机文件已消失（或匹配数据不完整）→ 跳过这条。
                continue
            }
            result.entries.append((trackIndex: index, queueIndex: result.items.count - 1))
        }
        return result
    }
}
