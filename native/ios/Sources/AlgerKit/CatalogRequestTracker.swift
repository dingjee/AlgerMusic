import Foundation

/// 目录请求的「代数 + 账号」裁决（发现 / 收藏共用）。
///
/// 两条过期路径都要拦住，**过期响应绝不落地**：
/// 1. **代数**：更新的请求已发出（刷新 / 下拉 / 重连触发）→ 旧响应丢弃；
/// 2. **账号**：请求发出后换了账号（注销 / 登录另一个号）→ 旧账号的
///    响应不能出现在新账号界面上。
///
/// 匿名请求用 `accountUserId = nil` 表示（如歌单雷达）：
/// 匿名请求在途时若用户登录，同样视为过期（登录态变化触发重载）。
public struct CatalogRequestTicket: Equatable {
    /// 请求发起时的代数。
    public let generation: Int
    /// 请求归属的账号（nil = 匿名）。
    public let accountUserId: Int64?

    public init(generation: Int, accountUserId: Int64?) {
        self.generation = generation
        self.accountUserId = accountUserId
    }
}

/// 请求跟踪器：`begin` 发牌、`isCurrent` 裁决。
public final class CatalogRequestTracker {
    private var generation = 0

    public init() {}

    /// 开始一次新请求：返回的票根须原样带回 `isCurrent`；
    /// 同时使此前所有未完成的票根失效。
    public func begin(accountUserId: Int64?) -> CatalogRequestTicket {
        generation += 1
        return CatalogRequestTicket(generation: generation, accountUserId: accountUserId)
    }

    /// 响应落地前裁决：票根仍是最新、且账号未切换才采纳。
    public func isCurrent(_ ticket: CatalogRequestTicket, accountUserId: Int64?) -> Bool {
        ticket.generation == generation && ticket.accountUserId == accountUserId
    }
}
