import Foundation

/// 歌词加载目标：从正在播放的队列项导出。
///
/// - 网络曲目按网易云歌曲 id 走 `net.lyric`；
/// - 本地曲目（下载文件）优先找 **同目录同名 `.lrc`**（离线也能显示）；
///   `songID` 对得上队列元数据时联网后仍可取网络歌词兜底。
public struct PlaybackLyricTarget: Equatable {
    /// 网易云歌曲 id（未知 / 本机无名文件为 0）。
    public let songID: Int64
    public let title: String
    /// 本地音频文件（有才找同名 `.lrc`）。
    public let localAudioURL: URL?

    public init(songID: Int64, title: String, localAudioURL: URL? = nil) {
        self.songID = songID
        self.title = title
        self.localAudioURL = localAudioURL
    }

    /// 曲目身份（歌词加载器用它判定「旧结果是否已过期」）。
    public var identityKey: String {
        let file = localAudioURL?.path ?? "-"
        return "\(songID)|\(title)|\(file)"
    }

    /// 从播放器当前队列项导出目标（不在播放时为 nil）。
    public static func from(_ entry: PlayerController.QueueItem?, sharedAudioURL: URL? = nil) -> PlaybackLyricTarget? {
        guard let entry else { return nil }
        switch entry {
        case .remote(let song):
            return PlaybackLyricTarget(songID: song.id, title: song.name, localAudioURL: nil)
        case .local(let song, let url):
            return PlaybackLyricTarget(songID: song.id, title: song.name, localAudioURL: url)
        case .shared(let song, _):
            return PlaybackLyricTarget(songID: song.id, title: song.name, localAudioURL: sharedAudioURL)
        }
    }
}

// MARK: - net.lyric（自有扩展：不动既有 BridgeService.swift）

public extension BridgeService {
    /// 歌词（`net.lyric`）：返回 LRC 正文（`lrc`）与翻译（`tlyric`）的解析
    /// 结果；上游确认无歌词时返回 nil。网络 / 桥接失败抛错。
    func playbackLyric(id: Int64) async throws -> PlaybackLyrics? {
        let response = try await callDictionary("net.lyric", params: ["id": id])
        return PlaybackLyrics.parse(netLyricResponse: response)
    }
}
