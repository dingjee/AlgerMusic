import AlgerKit
import Foundation
import UIKit

/// App 自有文案（**English-first**）。
///
/// 口径：
/// - App 自带界面 **默认英语**，**不新增语言切换菜单**，也不为此改
///   Xcode / Rust 侧；
/// - **不翻译**的边界：系统文件选取器、网易云登录网页、歌名 / 艺人 /
///   文件路径 / 用户数据 / 后端协议；
/// - 只收拢「自有文案」与**动态标签**（计数、状态、设备适配路径），
///   避免各页面各写一份、彼此漂移。
enum AppStrings {
    // MARK: - 下载目录（用户找得到的路径）

    /// App 在「文件」App 里的容器名（= `CFBundleDisplayName`）。
    static let containerFolderName = "Alger Music"

    /// 设备档位对应的「文件」App 入口：
    /// iPhone → `On My iPhone`；iPad → `On My iPad`。
    static var filesDeviceEntry: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "On My iPad" : "On My iPhone"
    }

    /// **主信息**：用户找得到的下载目录路径。
    ///
    /// Files → On My iPhone / On My iPad → Alger Music → Downloads
    static var downloadsPath: String {
        "Files → \(filesDeviceEntry) → \(containerFolderName) → Downloads"
    }

    /// 只索引支持的音频（扩展名白名单，与 `LocalLibraryStore` 一致）。
    static let supportedAudioNote = """
    Only supported audio files are indexed: MP3, FLAC, M4A, AAC, WAV, OGG, OPUS, APE, WMA and AIFF.
    """

    /// 媒体库空态指引（与设置页同一条路径、同一条口径）。
    static var libraryEmptyGuidance: String {
        "Download tracks from Search, or place audio files in the app's Downloads folder in the Files app: \(downloadsPath)."
    }

    // MARK: - 动态标签（列表计数）

    static func songCount(_ count: Int) -> String {
        count == 1 ? "1 song" : "\(count) songs"
    }

    static func trackCount(_ count: Int) -> String {
        count == 1 ? "1 track" : "\(count) tracks"
    }

    static func entryCount(_ count: Int) -> String {
        count == 1 ? "1 entry" : "\(count) entries"
    }

    static func attemptCount(_ count: Int) -> String {
        count == 1 ? "1 attempt" : "\(count) attempts"
    }

    static func resultCount(_ count: Int) -> String {
        count == 1 ? "1 result" : "\(count) results"
    }

    // MARK: - 历史保留策略

    /// 保留策略的英文标签。
    ///
    /// `AlgerKit.HistoryRetention.displayName` 是中文且属于底层包（不在本次
    /// 改动范围），App 层自己出英文文案，落盘值不变。
    static func retentionLabel(_ retention: HistoryRetention) -> String {
        switch retention {
        case .never:
            return "Never auto-clear"
        case .days(let days):
            return days == 1 ? "1 day" : "\(days) days"
        }
    }

    // MARK: - Accessibility labels

    static func playLabel(_ name: String) -> String {
        "Play \(name)"
    }

    static func downloadLabel(_ name: String) -> String {
        "Download \(name)"
    }

    static func retryLabel(_ name: String) -> String {
        "Retry \(name)"
    }

    static func nowPlayingLabel(_ name: String) -> String {
        "Now playing: \(name)"
    }
}
