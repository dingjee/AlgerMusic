import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// 解码后的封面位图。
///
/// 用 `CGImage`（而不是 `UIImage` / `NSImage`）：AlgerKit 同时被 iOS App
/// 与 macOS 宿主测试编译，CoreGraphics 两侧都可用，不必分平台别名。
public typealias ArtworkImage = CGImage

/// 封面加载器：**共用缓存 + 异步尺寸解码 + 取消 / 防串图**。
///
/// - **远程**：URLSession 拉图 → ImageIO 按目标尺寸 **缩略解码**
///   （不解整张大图，列表滚动不卡）；
/// - **本机文件**：先 **AVFoundation** 读内嵌封面；读不到再走注入的
///   `tags.artwork` 兜底（桥接）。**全程不依赖网络**，
///   文件照常可播 —— 封面只是增强，不是播放的前提；
/// - **缓存键**：远程按 **URL**；本机按 **路径 + 大小 + mtime**
///   （文件换了内容会重新读，不会拿旧图）；
/// - **取消 / 防串图**：加载跑在 `Task` 里，取消即中断；
///   视图侧再按「身份键」挡住过期结果（旧图不会串到新条目上）。
public final class ArtworkLoader: @unchecked Sendable {
    /// 共用实例（整个 App 一份缓存）。
    public static let shared = ArtworkLoader()

    /// 远程封面下载上限（8 MiB；真实封面远小于此）。
    public static let maxRemoteBytes = 8 * 1024 * 1024
    /// 远程封面超时（秒）。
    public static let remoteTimeout: TimeInterval = 20
    /// 解码缩放倍数（@2x；列表缩略图足够清晰）。
    public static let decodeScale: CGFloat = 2

    private let cache = NSCache<NSString, ArtworkBox>()
    private let session: URLSession
    private let lock = NSLock()
    private var localArtworkProvider: ((URL) async throws -> Data)?

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.remoteTimeout
            config.requestCachePolicy = .returnCacheDataElseLoad
            self.session = URLSession(configuration: config)
        }
        cache.countLimit = 256
    }

    // MARK: - 本机文件的兜底读取（tags.artwork）

    /// 注入「本机文件内嵌封面」的兜底读取器（生产 = 桥接 `tags.artwork`）。
    ///
    /// AVFoundation 读不到时才会用到（例如 MP3 的 ID3 APIC 帧）。
    public func setLocalArtworkProvider(_ provider: @escaping (URL) async throws -> Data) {
        lock.lock()
        localArtworkProvider = provider
        lock.unlock()
    }

    /// 清掉注入的兜底读取器（测试 / 登出用）。
    public func clearLocalArtworkProvider() {
        lock.lock()
        localArtworkProvider = nil
        lock.unlock()
    }

    private func currentLocalArtworkProvider() -> ((URL) async throws -> Data)? {
        lock.lock()
        defer { lock.unlock() }
        return localArtworkProvider
    }

    // MARK: - 加载

    /// 远程封面（URL → 解码后的位图；没有 / 失败返回 nil）。
    public func image(forRemote url: URL, size: CGFloat) async -> ArtworkImage? {
        let pixels = Self.pixelSize(for: size)
        let key = "r:\(url.absoluteString)@\(pixels)" as NSString
        if let cached = cache.object(forKey: key)?.image { return cached }
        guard let data = await download(url), !Task.isCancelled else { return nil }
        guard let image = Self.decode(data, maxPixelSize: pixels) else { return nil }
        cache.setObject(ArtworkBox(image: image), forKey: key)
        return image
    }

    /// 本机文件的 **内嵌封面**（异步读文件；不依赖网络）。
    public func image(forLocalFile url: URL, size: CGFloat) async -> ArtworkImage? {
        let pixels = Self.pixelSize(for: size)
        guard let identity = Self.localIdentity(for: url) else { return nil }
        let key = "f:\(identity)@\(pixels)" as NSString
        if let cached = cache.object(forKey: key)?.image { return cached }
        var bytes: Data?
        if let avBytes = await Self.avFoundationArtwork(for: url) {
            bytes = avBytes
        } else if let provider = currentLocalArtworkProvider(),
                  let data = try? await provider(url) {
            bytes = data
        }
        guard let bytes, !Task.isCancelled else { return nil }
        guard let image = Self.decode(bytes, maxPixelSize: pixels) else { return nil }
        cache.setObject(ArtworkBox(image: image), forKey: key)
        return image
    }

    /// 清空缓存（内存吃紧 / 账号切换时可调）。
    public func clearCache() {
        cache.removeAllObjects()
    }

    // MARK: - 工具

    /// 解码目标像素尺寸（按 @2x 起步；至少 16px）。
    public static func pixelSize(for size: CGFloat) -> Int {
        let scaled = max(1, size * decodeScale)
        return max(16, Int(scaled.rounded(.up)))
    }

    /// 本机文件的身份：**路径 + 大小 + 修改时间**。
    ///
    /// 文件换了内容 → 身份变了 → 缓存失效、视图重新加载。
    ///
    /// 用 `FileManager` 直读属性（**不缓存**）：`URL.resourceValues`
    /// 会把结果缓存在 URL 上，同一个 URL 拿不到变化后的值。
    public static func localIdentity(for url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(String(format: "%.3f", modified))"
    }

    /// 按目标尺寸 **缩略解码**（不解整张大图）。
    public static func decode(_ data: Data, maxPixelSize: Int) -> ArtworkImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: - 私有

    private func download(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.remoteTimeout
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard !data.isEmpty, data.count <= Self.maxRemoteBytes else { return nil }
            return data
        } catch {
            // 取消 / 网络失败 → 没有图（占位顶上），不影响其它功能。
            return nil
        }
    }

    /// AVFoundation 读内嵌封面（**优先**；读不到再走桥接兜底）。
    private static func avFoundationArtwork(for url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        for item in metadata where item.commonKey == .commonKeyArtwork {
            if let data = item.value as? Data, !data.isEmpty { return data }
        }
        return nil
    }
}

/// 缓存盒（`NSCache` 的值必须是对象）。
final class ArtworkBox: NSObject, @unchecked Sendable {
    let image: ArtworkImage

    init(image: ArtworkImage) {
        self.image = image
    }
}
