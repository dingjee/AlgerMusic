import Foundation

/// 媒体根相对引用（**持久化口径**）。
///
/// **为什么**：iOS 沙盒容器路径会变（升级、恢复、迁移到新设备），**绝对路径
/// 不能持久化** —— 歌单映射与导入元信息会整片失效。所以持久化只存
/// 「相对媒体根（`Documents/Downloads/`）的路径」，运行期再拼回绝对路径。
///
/// **边界**（三条硬规矩）：
/// 1. 引用必须 **落在媒体根内**：根外的文件没有相对引用（返回 nil）；
/// 2. 反解时逐段拼接，越界（`../`）、绝对路径、空引用一律拒绝；
/// 3. 旧数据（绝对路径）在读盘时 **迁移** 成相对引用，迁移不了（根外）的条目丢弃。
public struct LocalMediaReference: Equatable {
    /// 媒体根（`Documents/Downloads/`）。
    public let root: URL
    /// 根的标准化路径（比较用）。
    public let rootPath: String

    public init(root: URL) {
        let standardized = root.standardizedFileURL
        self.root = standardized
        self.rootPath = Self.standardizedPath(standardized.path)
    }

    /// 绝对路径 → 相对引用；**不在根内 → nil**。
    ///
    /// 例：`/…/Documents/Downloads/叶惠美/晴天.mp3` → `叶惠美/晴天.mp3`。
    public func reference(for url: URL) -> String? {
        let target = Self.standardizedPath(url.standardizedFileURL.path)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard target.hasPrefix(prefix) else { return nil }
        let relative = String(target.dropFirst(prefix.count))
        return relative.isEmpty ? nil : relative
    }

    /// 相对引用 → 绝对 URL；**越界 / 非法 → nil**。
    public func url(for reference: String) -> URL? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        // 逐段拼（每段单独编码，文件名里的特殊字符不会被误解成路径分隔）。
        var candidate = root
        for part in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            candidate.appendPathComponent(String(part))
        }
        let standardized = candidate.standardizedFileURL
        // 必须仍在根内（拒绝 `../` 越界）。
        guard let relative = self.reference(for: standardized), relative == trimmed else { return nil }
        return standardized
    }

    /// 规范化一条 **持久化中的** 引用（读盘迁移用）。
    ///
    /// - Returns: 迁移后的相对引用；无法表示（根外 / 非法）→ nil（调用方应丢弃该条目）。
    public func normalizedStoredReference(_ stored: String) -> String? {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            // 旧数据：绝对路径 → 相对引用（根外的丢弃）。
            return reference(for: URL(fileURLWithPath: trimmed))
        }
        // 相对引用：校验边界后保留。
        return url(for: trimmed) == nil ? nil : trimmed
    }

    /// 路径标准化（比较口径统一）。
    static func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
