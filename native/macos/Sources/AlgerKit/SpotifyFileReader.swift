import Foundation

// MARK: - Spotify 导出文件读取（原生文件选择器的配套）
//
// 约定：
// - **逐个文件读**：单个文件读失败 **不中断整批**（问题进 `issues`）；
// - **大小上限**：官方整年导出可能不小，25MB 足够容错，也挡住误选的超大文件；
// - **只读**：不修改用户选中的文件，读完即弃。

public enum SpotifyFileReader {
    /// 单个导出文件的大小上限（25MB）。
    public static let maxFileBytes = 25 * 1024 * 1024

    /// 上限的 MB 表示（界面提示用）。
    public static var maxFileMegabytes: Int { maxFileBytes / (1024 * 1024) }

    /// 一次读取的结果。
    public struct ReadResult {
        /// 成功读出的文件（名字 + 数据）。
        public var files: [(name: String, data: Data)] = []
        /// 逐个文件的问题（面向用户展示）。
        public var issues: [String] = []

        public init(files: [(name: String, data: Data)] = [], issues: [String] = []) {
            self.files = files
            self.issues = issues
        }
    }

    /// 逐文件读取（**不抛错**；问题进 `issues`）。
    public static func read(_ urls: [URL]) -> ReadResult {
        var result = ReadResult()
        let manager = FileManager.default
        for url in urls {
            let name = url.lastPathComponent
            guard manager.fileExists(atPath: url.path) else {
                result.issues.append("\(name) 已不存在。")
                continue
            }
            if let attributes = try? manager.attributesOfItem(atPath: url.path),
               let size = attributes[.size] as? Int64,
               size > maxFileBytes {
                result.issues.append("\(name) 超过 \(maxFileMegabytes)MB，已跳过。")
                continue
            }
            do {
                let data = try Data(contentsOf: url)
                result.files.append((name: name, data: data))
            } catch {
                result.issues.append("\(name) 读取失败：\(error.localizedDescription)")
            }
        }
        return result
    }
}
