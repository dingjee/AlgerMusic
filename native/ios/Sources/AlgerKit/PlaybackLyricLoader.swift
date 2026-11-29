import Foundation

/// 歌词展示状态（**真实边界**：无歌词 / 离线 / 失败都如实呈现）。
public enum PlaybackLyricState: Equatable {
    /// 未开始（sheet 刚打开还没定位到曲目）。
    case idle
    /// 网络获取中。
    case loading
    /// 网络歌词（`net.lyric`，可带翻译）。
    case loaded(PlaybackLyrics)
    /// 本地同名 `.lrc`（离线也可用）。
    case local(PlaybackLyrics)
    /// 真实空态：服务确认无歌词（或本地曲目无法定位歌词）。
    case notFound
    /// 离线且本地也没有歌词（呈现与空态一致，附离线说明）。
    case offline
    /// 获取失败（桥接 / 网络错误，附原因）。
    case failed(String)
}

/// 歌词加载器（播放器内层）：
///
/// - **旧异步曲目取消**：切曲后旧请求即使返回也不落地（代际令牌 + 取消）；
/// - **离线优先本地**：同目录同名 `.lrc` 存在就直接显示，不打扰网络；
/// - **不造假**：服务确认无歌词 → 空态；失败 → 错误态（可重试）。
@MainActor
public final class PlaybackLyricLoader: ObservableObject {
    /// 歌词提供方（生产 = `BridgeService.playbackLyric`；测试注入夹具）。
    /// 在主线程调用（加载器本身在主线程驱动，闭包可安全读 AppModel）。
    public typealias LyricsProvider = @MainActor (Int64) async throws -> PlaybackLyrics?
    /// 联网状态检查（主线程同步调用）。
    public typealias OnlineCheck = @MainActor () -> Bool

    /// 无法发起网络歌词请求的原因。
    public enum FetchError: LocalizedError {
        case serviceUnavailable

        public var errorDescription: String? {
            switch self {
            case .serviceUnavailable: return "The music service is not connected, so lyrics are unavailable right now"
            }
        }
    }

    @Published public private(set) var state: PlaybackLyricState = .idle
    /// 当前状态对应的曲目身份（切曲后旧结果作废）。
    public private(set) var loadedKey: String?

    private let provider: LyricsProvider
    private let isOnline: OnlineCheck
    /// 当前加载任务（切曲时取消）。
    private var task: Task<Void, Never>?
    /// 被取代的旧任务（保留最后几个，供测试等待落地；结果已被丢弃）。
    private var supersededTasks: [Task<Void, Never>] = []
    /// 代际令牌：每次 load 递增；旧结果按令牌丢弃。
    private var generation = 0

    public init(
        provider: @escaping LyricsProvider,
        isOnline: @escaping OnlineCheck = { true }
    ) {
        self.provider = provider
        self.isOnline = isOnline
    }

    deinit {
        task?.cancel()
    }

    /// 为曲目加载歌词。重复调用安全：旧请求被取消，只有最新代际能落地。
    public func load(target: PlaybackLyricTarget) {
        task?.cancel()
        if let task { storeSuperseded(task) }
        task = nil
        generation += 1
        let currentGeneration = generation
        loadedKey = target.identityKey

        // 本地同名 .lrc 优先：离线也能用，在线也不必打扰网络。
        if let local = Self.loadLocalLyrics(for: target) {
            state = .local(local)
            return
        }

        guard target.songID > 0 else {
            // 无法定位歌词（本机无名文件 / id 为 0）：如实空态。
            state = isOnline() ? .notFound : .offline
            return
        }
        guard isOnline() else {
            state = .offline
            return
        }

        state = .loading
        let songID = target.songID
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let lyrics = try await self.provider(songID)
                guard self.accept(generation: currentGeneration) else { return }
                self.state = lyrics.map { .loaded($0) } ?? .notFound
            } catch {
                guard self.accept(generation: currentGeneration) else { return }
                if !self.isOnline() {
                    // 请求途中断网：按离线空态呈现，不误导为服务错误。
                    self.state = .offline
                } else {
                    self.state = .failed(DownloadStore.describe(error))
                }
            }
        }
    }

    /// 清空（没有曲目在播时调用）。
    public func reset() {
        task?.cancel()
        if let task { storeSuperseded(task) }
        task = nil
        generation += 1
        loadedKey = nil
        state = .idle
    }

    /// 等待在飞的加载全部落地（含被取代的旧任务；测试用）。
    public func waitForIdle() async {
        let all = supersededTasks + (task.map { [$0] } ?? [])
        for pending in all {
            await pending.value
        }
    }

    // MARK: - 本地歌词

    /// 音频文件同目录同名 `.lrc`（存在才返回）。
    public static func localLyricURL(for audioURL: URL) -> URL? {
        let candidate = audioURL.deletingPathExtension().appendingPathExtension("lrc")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// 读本地同名 `.lrc`（UTF-8；解析不出有效行视同没有）。
    public static func loadLocalLyrics(for target: PlaybackLyricTarget) -> PlaybackLyrics? {
        guard let audioURL = target.localAudioURL,
              let lrcURL = localLyricURL(for: audioURL),
              let data = try? Data(contentsOf: lrcURL),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let lyrics = PlaybackLyrics.parse(lrc: text)
        return lyrics.isEmpty ? nil : lyrics
    }

    // MARK: - 内部

    /// 该代际是否仍有效（切曲 / 重置后旧代际一律丢弃）。
    private func accept(generation expected: Int) -> Bool {
        !Task.isCancelled && generation == expected
    }

    private func storeSuperseded(_ finished: Task<Void, Never>) {
        supersededTasks.append(finished)
        if supersededTasks.count > 8 {
            supersededTasks.removeFirst(supersededTasks.count - 8)
        }
    }
}
