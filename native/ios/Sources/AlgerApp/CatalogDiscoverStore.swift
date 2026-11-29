import AlgerKit
import Combine
import Foundation

/// 发现页目录状态（阶段 3）。
///
/// - **歌单雷达**（`net.topPlaylists`）：匿名可用，进页自动加载，
///   断网 / 未连接 / 失败都给可行动提示；
/// - **私人 FM**（`net.personalFm`）：登录后用户点按加载并整批入队播放；
/// - **每日推荐**（`dailyRecommendedSongs` 接缝）：登录后进二级页加载。
///
/// 所有响应落地前过 `CatalogRequestTracker` 裁决 —— 刷新竞争与
/// 换账号都不会把过期结果写进界面。
@MainActor
final class CatalogDiscoverStore: ObservableObject {
    /// 歌单雷达。
    @Published private(set) var radarState: CatalogLoadState = .idle
    @Published private(set) var radarPlaylists: [RemotePlaylist] = []
    /// 私人 FM（登录后可播）。
    @Published private(set) var fmState: CatalogLoadState = .idle
    @Published private(set) var fmSongs: [RemoteSong] = []
    /// 每日推荐（二级页加载，这里只保留状态便于首页提示）。
    @Published private(set) var dailyState: CatalogLoadState = .idle

    private var radarTracker = CatalogRequestTracker()
    private var fmTracker = CatalogRequestTracker()
    /// 已加载 FM 曲目归属的账号（切号 / 注销即失效，绝不跨账号复用）。
    private var fmOwner: Int64?

    /// 进页 / 联网恢复 / 登录态变化时刷新：雷达自动加载；
    /// 账号相关内容按 **归属账号** 失效 —— 注销置「需要登录」，
    /// 登录态仍为 true 的切号清掉旧 FM 曲目并回到待触发。
    func refresh(service: BridgeService?, accountUserId: Int64?, online: Bool) async {
        if fmOwner != accountUserId {
            fmSongs = []
            fmState = accountUserId == nil ? .needLogin : .idle
            dailyState = accountUserId == nil ? .needLogin : .idle
            fmOwner = accountUserId
        }
        await loadRadar(service: service, accountUserId: accountUserId, online: online)
    }

    /// 加载歌单雷达（匿名可用）。
    func loadRadar(service: BridgeService?, accountUserId: Int64?, online: Bool) async {
        guard let service else {
            radarState = .unavailable
            return
        }
        guard online else {
            radarState = .offline
            return
        }
        let ticket = radarTracker.begin(accountUserId: accountUserId)
        radarState = radarPlaylists.isEmpty ? .loading : radarState
        do {
            let playlists = try await service.topPlaylists(limit: 12)
            guard radarTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            radarPlaylists = playlists
            radarState = playlists.isEmpty ? .empty : .loaded
        } catch {
            guard radarTracker.isCurrent(ticket, accountUserId: accountUserId) else { return }
            radarState = .failed(DownloadStore.describe(error))
        }
    }

    /// 加载私人 FM 并返回曲目（调用方负责播放）；拿不到内容返回空数组。
    @discardableResult
    func startPersonalFM(service: BridgeService?, accountUserId: Int64?, online: Bool) async -> [RemoteSong] {
        guard let service else {
            fmState = .unavailable
            return []
        }
        guard online else {
            fmState = .offline
            return []
        }
        guard accountUserId != nil else {
            fmState = .needLogin
            return []
        }
        let ticket = fmTracker.begin(accountUserId: accountUserId)
        fmState = .loading
        do {
            let songs = try await service.personalFmSongs()
            guard fmTracker.isCurrent(ticket, accountUserId: accountUserId) else { return [] }
            fmSongs = songs
            fmState = songs.isEmpty ? .empty : .loaded
            return songs
        } catch {
            guard fmTracker.isCurrent(ticket, accountUserId: accountUserId) else { return [] }
            fmState = .failed(DownloadStore.describe(error))
            return []
        }
    }
}
