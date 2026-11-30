import Foundation

/// 一行歌词（LRC 时间轴，单位秒）。
///
/// - `time == nil` 表示**未同步行**（纯文本歌词没有时间轴），只展示不定位；
/// - `translation` 是同时间点的翻译行（`net.lyric` 的 `tlyric`，有才给）。
public struct LyricLine: Equatable {
    /// 行时间（秒）；未同步行为 nil。
    public let time: TimeInterval?
    public let text: String
    public let translation: String?

    public init(time: TimeInterval?, text: String, translation: String? = nil) {
        self.time = time
        self.text = text
        self.translation = translation
    }

    /// 是否可定位（有有效时间轴）。
    public var isSynced: Bool { time != nil }
}

/// 一首歌的歌词：LRC 正文（可带翻译）解析结果。
///
/// 解析是**纯函数**，便于夹具回归；空内容（`isEmpty`）代表「真实无歌词」，
/// 由上层决定空态呈现。
///
/// 与 iOS 完整版（`native/ios/Sources/AlgerKit/PlaybackLyrics.swift`）同一套
/// 解析行为的小范围移植：不改共享 SwiftPM / 打包结构，两端各自维护。
public struct PlaybackLyrics: Equatable {
    public let lines: [LyricLine]

    public init(lines: [LyricLine]) {
        self.lines = lines
    }

    /// 是否无有效内容（服务返回但歌词为空）。
    public var isEmpty: Bool { lines.isEmpty }
    /// 是否至少有一行带时间轴（决定界面能否高亮「当前行」）。
    public var isSynced: Bool { lines.contains { $0.isSynced } }

    // MARK: - 解析

    /// 解析 LRC 正文（`net.lyric` 的 `lrc` / `tlyric` 都是这一格式）。
    ///
    /// - 支持 `[mm:ss]`、`[mm:ss.xx]`、`[mm:ss.xxx]`（`:xx` 变体也算小数）；
    /// - 一行可以有多个时间标签（同一句在多个时间点出现）；
    /// - `[ti:…]` / `[ar:…]` / `[offset:…]` 等元数据标签跳过
    ///   （`offset` 上游基本不用，忽略并固化这一取舍）；
    /// - 没有任何时间标签的行按**未同步**纯文本保留（仍可阅读）。
    public static func parse(lrc: String, tlyric: String = "") -> PlaybackLyrics {
        let translations = parseLines(tlyric)
        // 同时间点的翻译行按时间匹配（半毫秒内视为同一时间）。
        var translationByTime: [Double: String] = [:]
        for line in translations where line.isSynced {
            if let time = line.time, !line.text.isEmpty {
                translationByTime[roundedKey(time)] = line.text
            }
        }

        var lines: [LyricLine] = []
        for line in parseLines(lrc) {
            if let time = line.time, let translation = translationByTime[roundedKey(time)] {
                lines.append(LyricLine(time: time, text: line.text, translation: translation))
            } else {
                lines.append(line)
            }
        }
        return PlaybackLyrics(lines: lines)
    }

    /// 解析 `net.lyric` 响应（Rust 侧 `Lyric`：camelCase `{lrc, tlyric, yrc}`）。
    ///
    /// 返回 nil 表示「确认无歌词」（`lrc` 缺失或没有有效行）；网络 / 桥接
    /// 失败不走这里（抛错 → 上层错误态）。
    public static func parse(netLyricResponse response: Any?) -> PlaybackLyrics? {
        let dict = JSONValue.dictionary(response)
        let lrc = JSONValue.string(dict["lrc"]) ?? ""
        let translation = JSONValue.string(dict["tlyric"]) ?? ""
        let lyrics = parse(lrc: lrc, tlyric: translation)
        return lyrics.isEmpty ? nil : lyrics
    }

    // MARK: - 当前行

    /// 播放到 `time`（秒）时的「当前行」下标。
    ///
    /// 边界：早于第一行 → nil（还没唱）；恰好等于某行时间 → 该行；
    /// 行间 → 前一行；晚于最后一行 → 最后一行；无同步行 / 空 → nil。
    public func currentLineIndex(at time: TimeInterval) -> Int? {
        guard time.isFinite else { return nil }
        var current: Int?
        for (index, line) in lines.enumerated() {
            guard let lineTime = line.time, lineTime <= time else { continue }
            current = index
        }
        return current
    }

    // MARK: - 内部

    /// 翻译匹配用的时间键（毫秒精度，避免浮点误差错配）。
    private static func roundedKey(_ time: TimeInterval) -> Double {
        (time * 1000).rounded() / 1000
    }

    /// 逐行解析 LRC 文本（`\n` / `\r\n` 都认）。
    private static func parseLines(_ text: String) -> [LyricLine] {
        guard !text.isEmpty else { return [] }
        var lines: [LyricLine] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let (times, content) = extractTags(trimmed)
            if times.isEmpty {
                // 无时间标签：元数据行丢弃；纯文本歌词保留为未同步行。
                if content.isEmpty { continue }
                lines.append(LyricLine(time: nil, text: content, translation: nil))
            } else {
                for time in times {
                    lines.append(LyricLine(time: time, text: content, translation: nil))
                }
            }
        }
        return lines
    }

    /// 从行首提取时间标签（可有多个）；返回（时间秒列表, 剩余文本）。
    private static func extractTags(_ line: String) -> (times: [TimeInterval], rest: String) {
        var times: [TimeInterval] = []
        var rest = Substring(line)
        while rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
            let tag = rest[rest.index(after: rest.startIndex)..<end]
            if let seconds = parseTimeTag(String(tag)) {
                times.append(seconds)
                rest = rest[rest.index(after: end)...]
            } else {
                // 元数据标签（[ti:…] 等）：跳过继续找时间标签。
                rest = rest[rest.index(after: end)...]
            }
        }
        let content = rest.trimmingCharacters(in: .whitespaces)
        return (times, content)
    }

    /// `[mm:ss]` / `[mm:ss.xx]` / `[mm:ss:xx]` → 秒；其余（`ti:` 等）返回 nil。
    private static func parseTimeTag(_ tag: String) -> TimeInterval? {
        let parts = tag.split(whereSeparator: { $0 == ":" || $0 == "." })
        guard parts.count >= 2,
              let minutes = Double(parts[0]),
              let seconds = Double(parts[1])
        else { return nil }
        var total = minutes * 60 + seconds
        if parts.count >= 3, let fraction = Double("0." + String(parts[2])) {
            total += fraction
        }
        guard total.isFinite, total >= 0 else { return nil }
        return total
    }
}
