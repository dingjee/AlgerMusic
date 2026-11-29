import Foundation

/// 稳定的队列条目（界面 ForEach / 歌词定位用）。
///
/// `id` 含出现序号：队列里有重复曲目时也能稳定区分，不串行动画。
public struct PlaybackQueueEntry: Identifiable, Equatable {
    public let id: String
    /// 在播放队列里的真实下标（切曲 / 整理后取最新值）。
    public let index: Int
    public let item: PlayerController.QueueItem

    public var title: String { item.title }
    public var artist: String { item.artist }
    /// 网易云歌曲 id（本地无名文件为 0）。
    public var songID: Int64 {
        switch item {
        case .remote(let song): return song.id
        case .local(let song, _), .shared(let song, _): return song.id
        }
    }
    public var isLocal: Bool {
        switch item {
        case .remote: return false
        case .local, .shared: return true
        }
    }
}

/// 队列整理的**纯计算**：排序 / 移除 / 清空「稍后播放」。
///
/// 不变量（由 `PlayerController` 落实到 AVPlayer）：
/// - 整理 **不动当前播放**（音源归属保持，正在解析的曲目不回退）；
/// - 当前下标随变换平移（按 **当前项身份** 跟踪，不按下标猜）；
/// - 当前项被移除时给出 `fallbackIndex`（接替它的新位置），没有接替
///   则 `removedCurrentWithoutFallback`。
enum PlaybackQueuePlan {
    struct Outcome {
        let items: [PlayerController.QueueItem]
        /// 变换后当前项的下标（当前项被移除时为 nil）。
        let currentIndex: Int?
        /// 当前项被移除时，接替其位置的下标（队列空则 nil）。
        let fallbackIndex: Int?
        let removedCurrent: Bool

        var removedCurrentWithoutFallback: Bool { removedCurrent && fallbackIndex == nil }
    }

    /// SwiftUI `onMove` 语义的全队列排序。
    static func move(
        items: [PlayerController.QueueItem],
        currentIndex: Int?,
        fromOffsets: IndexSet,
        toOffset: Int
    ) -> Outcome {
        var tagged = tag(items)
        let currentTag = currentIndex.flatMap { tag(at: $0, in: tagged) }
        tagged = applyMove(tagged, fromOffsets: fromOffsets, toOffset: toOffset)
        return outcome(tagged: tagged, currentTag: currentTag, fallbackSlot: currentIndex)
    }

    /// 全队列移除（`IndexSet` 为全队列下标）。
    static func remove(
        items: [PlayerController.QueueItem],
        currentIndex: Int?,
        offsets: IndexSet
    ) -> Outcome {
        var tagged = tag(items)
        let currentTag = currentIndex.flatMap { tag(at: $0, in: tagged) }
        for offset in offsets.sorted(by: >) where tagged.indices.contains(offset) {
            tagged.remove(at: offset)
        }
        return outcome(tagged: tagged, currentTag: currentTag, fallbackSlot: currentIndex)
    }

    /// 清空「稍后播放」：保留到当前曲目为止；没有当前曲目则清空整队。
    static func clearUpcoming(
        items: [PlayerController.QueueItem],
        currentIndex: Int?
    ) -> [PlayerController.QueueItem] {
        guard let index = currentIndex, items.indices.contains(index) else { return [] }
        return Array(items[...index])
    }

    // MARK: - 内部（身份跟踪）

    private struct TaggedItem {
        let tag: UUID
        let item: PlayerController.QueueItem
    }

    private static func tag(_ items: [PlayerController.QueueItem]) -> [TaggedItem] {
        items.map { TaggedItem(tag: UUID(), item: $0) }
    }

    private static func tag(at index: Int, in tagged: [TaggedItem]) -> UUID? {
        tagged.indices.contains(index) ? tagged[index].tag : nil
    }

    /// 汇总变换结果：按身份找当前项新位置；找不到（被移除）时给出接替位。
    private static func outcome(
        tagged: [TaggedItem],
        currentTag: UUID?,
        fallbackSlot: Int?
    ) -> Outcome {
        let items = tagged.map(\.item)
        if let currentTag, let newIndex = tagged.firstIndex(where: { $0.tag == currentTag }) {
            return Outcome(items: items, currentIndex: newIndex, fallbackIndex: nil, removedCurrent: false)
        }
        // 当前项被移除（或本来就没有当前项）。
        guard currentTag != nil else {
            return Outcome(items: items, currentIndex: nil, fallbackIndex: nil, removedCurrent: false)
        }
        let fallback = fallbackSlot.map { min(max(0, $0), items.count - 1) }
        return Outcome(
            items: items,
            currentIndex: nil,
            fallbackIndex: items.isEmpty ? nil : fallback,
            removedCurrent: true
        )
    }

    /// 与 SwiftUI `onMove` 一致的下标平移（不依赖 SwiftUI，便于宿主测试）：
    /// 先摘除选中项，再插到校正后的目标位（`toOffset` 按原数组计）。
    private static func applyMove(
        _ items: [TaggedItem],
        fromOffsets: IndexSet,
        toOffset: Int
    ) -> [TaggedItem] {
        let validOffsets = fromOffsets.filter { items.indices.contains($0) }
        guard !validOffsets.isEmpty else { return items }
        var moving: [TaggedItem] = []
        var remaining: [TaggedItem] = []
        for (index, element) in items.enumerated() {
            if validOffsets.contains(index) {
                moving.append(element)
            } else {
                remaining.append(element)
            }
        }
        var insertion = toOffset
        for offset in validOffsets where offset < toOffset {
            insertion -= 1
        }
        let clamped = min(max(0, insertion), remaining.count)
        var result = remaining
        result.insert(contentsOf: moving, at: clamped)
        return result
    }
}
