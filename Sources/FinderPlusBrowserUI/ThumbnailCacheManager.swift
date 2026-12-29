import AppKit
import CoreGraphics
import Foundation
import QuickLookThumbnailing
import UniformTypeIdentifiers
import FinderPlusCore

/// Opaque cancellation token returned by `ThumbnailCacheManager` for recycled 120Hz table/grid cells.
public struct ThumbnailRequestToken: Hashable, Sendable {
    fileprivate let id: UUID

    fileprivate init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Value signature tracking `(url, modificationDate, logicalSize, pointSize)` so recycled cells automatically
/// refresh their thumbnails whenever a file is modified or resized in-place.
struct ThumbnailBindingSignature: Equatable, Sendable {
    let url: URL
    let modificationDate: Date
    let logicalSize: Int64
    let pointSize: CGFloat

    init(item: FileItem, pointSize: CGFloat) {
        self.url = item.url
        self.modificationDate = item.modificationDate
        self.logicalSize = item.logicalSize
        self.pointSize = pointSize
    }
}

/// Strict 16 MB bounded two-layer icon & QuickLook thumbnail pipeline (`ThemeTokens.thumbnailCacheMaxBytes`).
///
/// - **Layer 0 (Synchronous, 0 Disk I/O)**: O(1) lookup by `item.iconDescriptor.genericCacheKey` backed by
///   `NSWorkspace.shared.icon(for: UTType)`. Safe to call directly inside 120Hz `NSTableView` / `NSCollectionView` cell configuration.
/// - **Layer 1 (Asynchronous, Off-Main-Thread)**: Generates crisp previews via `QLThumbnailGenerator.shared`
///   (and real bundle icons for `.app` / package bundles) off the main thread, transferring `Sendable` `CGImage`
///   bitmaps into a byte-costed `NSCache` + deterministic LRU ring strictly capped at `16 MB`.
@MainActor
public final class ThumbnailCacheManager {
    public static let shared = ThumbnailCacheManager()

    private final class CachedImageBox: NSObject {
        let image: NSImage
        let byteCost: Int
        let key: String

        init(image: NSImage, byteCost: Int, key: String) {
            self.image = image
            self.byteCost = byteCost
            self.key = key
        }
    }

    private struct InFlightRequest {
        let generationID: UUID
        let cacheKey: String
        let qlRequest: QLThumbnailGenerator.Request?
        let bundleTask: Task<Void, Never>?
        var callbacks: [UUID: (NSImage) -> Void]
    }

    public let maxCacheBytes: Int

    /// Layer-0 UTType / generic folder / symlink icon cache (<256 entries, zero per-file disk I/O).
    private var genericIconCache: [String: NSImage] = [:]
    private let maxGenericEntries = 384

    /// Layer-1 byte-costed NSCache (`totalCostLimit = ThemeTokens.thumbnailCacheMaxBytes`)
    /// paired with a deterministic LRU byte accounting index so resident thumbnail memory never exceeds 16 MB.
    private let thumbnailCache = NSCache<NSString, CachedImageBox>()
    private var lruKeys: [String] = []
    private var trackedCosts: [String: Int] = [:]
    public private(set) var currentCachedBytes: Int = 0

    /// Deduplicated in-flight requests keyed by `cacheKey`, plus token -> `cacheKey` lookup for O(1) cell-reuse cancellation.
    private var inFlightByKey: [String: InFlightRequest] = [:]
    private var keyByToken: [UUID: String] = [:]

    private static let previewableExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "ico", "icns", "svg", "exr",
        "pdf", "mp4", "mov", "m4v", "webm", "mkv", "avi",
        "pages", "key", "numbers", "docx", "pptx", "xlsx", "rtf", "rtfd", "html",
        "usdz", "dae", "obj", "stl", "psd", "ai", "eps", "sketch"
    ]

    public init(maxBytes: Int = ThemeTokens.thumbnailCacheMaxBytes) {
        self.maxCacheBytes = maxBytes
        self.thumbnailCache.totalCostLimit = maxBytes
        self.thumbnailCache.countLimit = 2_048
    }

    // MARK: - Layer 0: Synchronous Generic Icon (Zero Disk I/O)

    /// Returns a crisp vector/system icon immediately with zero per-file disk I/O on the 120Hz scroll path.
    public func genericIcon(for item: FileItem) -> NSImage {
        let descriptor = item.iconDescriptor
        // Never use full-path `bundle:` keys inside `genericIconCache`; keep per-bundle rendered icons strictly in the 16 MB LRU.
        let key: String = if descriptor.customBundleURL != nil {
            "generic-pkg:\(descriptor.fileExtension == "app" ? "app" : "pkg"):\(descriptor.isSymlink ? "L" : "-")"
        } else {
            descriptor.genericCacheKey
        }

        if let cached = genericIconCache[key] {
            return cached
        }

        // Resolve strictly from in-memory LaunchServices UTType tables (never touches file path on disk).
        let utType: UTType = {
            if descriptor.isPackage {
                if descriptor.fileExtension == "app" {
                    return .applicationBundle
                }
                return .package
            }
            if descriptor.isDirectory {
                return .folder
            }
            if descriptor.isSymlink {
                return .symbolicLink
            }
            if let parsed = UTType(descriptor.contentTypeIdentifier) {
                return parsed
            }
            if !descriptor.fileExtension.isEmpty, let byExt = UTType(filenameExtension: descriptor.fileExtension) {
                return byExt
            }
            return .data
        }()

        let baseIcon = NSWorkspace.shared.icon(for: utType)
        if genericIconCache.count >= maxGenericEntries {
            genericIconCache.removeAll(keepingCapacity: true)
        }
        genericIconCache[key] = baseIcon
        return baseIcon
    }

    /// Synchronous Layer-1 cache check (returns `nil` on cache miss without starting I/O).
    public func cachedThumbnail(for item: FileItem, pointSize: CGFloat, scale: CGFloat = 2.0) -> NSImage? {
        let key = thumbnailCacheKey(for: item, pointSize: pointSize, scale: scale)
        if let box = thumbnailCache.object(forKey: key as NSString) {
            touchLRUKey(key)
            return box.image
        }
        // Check if missing from NSCache due to system eviction and clean up accounting.
        if let removedCost = trackedCosts.removeValue(forKey: key) {
            currentCachedBytes = max(0, currentCachedBytes - removedCost)
            lruKeys.removeAll { $0 == key }
        }
        return nil
    }

    /// Returns whether an item benefits from Layer-1 async QuickLook or bundle icon loading.
    public func shouldLoadThumbnail(for item: FileItem, pointSize: CGFloat) -> Bool {
        if item.iconDescriptor.customBundleURL != nil {
            return true
        }
        if item.isDirectory {
            return false
        }
        guard item.logicalSize > 0 else {
            return false
        }
        let ext = item.ext.lowercased()
        if Self.previewableExtensions.contains(ext) {
            return true
        }
        // In large Grid / Inspector previews (>= 48pt), let QuickLook render document thumbnails too.
        if pointSize >= 48.0 {
            return true
        }
        return false
    }

    // MARK: - Layer 1: Off-Main-Thread Async Thumbnail Loader

    /// Requests an async Layer-1 thumbnail or custom bundle icon.
    /// If already cached, invokes `completion` immediately and returns `nil`.
    @discardableResult
    public func requestThumbnail(
        for item: FileItem,
        pointSize: CGFloat,
        scale: CGFloat = 2.0,
        completion: @escaping @MainActor (NSImage) -> Void
    ) -> ThumbnailRequestToken? {
        let clampedPoints = max(16.0, round(pointSize))
        let resolvedScale = max(1.0, scale)

        if let hit = cachedThumbnail(for: item, pointSize: clampedPoints, scale: resolvedScale) {
            completion(hit)
            return nil
        }

        guard shouldLoadThumbnail(for: item, pointSize: clampedPoints) else {
            return nil
        }

        let cacheKey = thumbnailCacheKey(for: item, pointSize: clampedPoints, scale: resolvedScale)
        let token = ThumbnailRequestToken()
        keyByToken[token.id] = cacheKey

        if var existing = inFlightByKey[cacheKey] {
            existing.callbacks[token.id] = completion
            inFlightByKey[cacheKey] = existing
            return token
        }

        let generationID = UUID()

        // Path A: `.app` or package bundle custom icon resolved off-main-thread and stored strictly in the 16 MB LRU.
        if let bundleURL = item.iconDescriptor.customBundleURL {
            let pixelDim = Int(ceil(clampedPoints * resolvedScale))
            let bundlePath = bundleURL.path
            let task = Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return }
                let cgImage: CGImage? = autoreleasepool {
                    let workspaceIcon = NSWorkspace.shared.icon(forFile: bundlePath)
                    var proposed = NSRect(x: 0, y: 0, width: pixelDim, height: pixelDim)
                    return workspaceIcon.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    ThumbnailCacheManager.shared.completeRequest(
                        cacheKey: cacheKey,
                        generationID: generationID,
                        cgImage: cgImage,
                        pointSize: clampedPoints,
                        pixelWidth: pixelDim,
                        pixelHeight: pixelDim
                    )
                }
            }
            inFlightByKey[cacheKey] = InFlightRequest(
                generationID: generationID,
                cacheKey: cacheKey,
                qlRequest: nil,
                bundleTask: task,
                callbacks: [token.id: completion]
            )
            return token
        }

        // Path B: Off-main-thread `QLThumbnailGenerator.shared` representation request.
        let targetSize = CGSize(width: clampedPoints, height: clampedPoints)
        let qlRequest = QLThumbnailGenerator.Request(
            fileAt: item.url,
            size: targetSize,
            scale: resolvedScale,
            representationTypes: .thumbnail
        )
        qlRequest.iconMode = true

        inFlightByKey[cacheKey] = InFlightRequest(
            generationID: generationID,
            cacheKey: cacheKey,
            qlRequest: qlRequest,
            bundleTask: nil,
            callbacks: [token.id: completion]
        )

        QLThumbnailGenerator.shared.generateBestRepresentation(for: qlRequest) { representation, _ in
            let cgImage = representation?.cgImage
            let pxW = cgImage?.width ?? Int(ceil(clampedPoints * resolvedScale))
            let pxH = cgImage?.height ?? Int(ceil(clampedPoints * resolvedScale))
            Task { @MainActor in
                ThumbnailCacheManager.shared.completeRequest(
                    cacheKey: cacheKey,
                    generationID: generationID,
                    cgImage: cgImage,
                    pointSize: clampedPoints,
                    pixelWidth: pxW,
                    pixelHeight: pxH
                )
            }
        }

        return token
    }

    /// Cancels a pending cell thumbnail request on cell reuse (`prepareForReuse`).
    public func cancelRequest(_ token: ThumbnailRequestToken?) {
        guard let token, let cacheKey = keyByToken.removeValue(forKey: token.id) else {
            return
        }
        guard var inFlight = inFlightByKey[cacheKey] else {
            return
        }
        inFlight.callbacks.removeValue(forKey: token.id)
        if inFlight.callbacks.isEmpty {
            if let qlReq = inFlight.qlRequest {
                QLThumbnailGenerator.shared.cancel(qlReq)
            }
            inFlight.bundleTask?.cancel()
            inFlightByKey.removeValue(forKey: cacheKey)
        } else {
            inFlightByKey[cacheKey] = inFlight
        }
    }

    public func purgeAll() {
        for (_, req) in inFlightByKey {
            if let ql = req.qlRequest {
                QLThumbnailGenerator.shared.cancel(ql)
            }
            req.bundleTask?.cancel()
        }
        inFlightByKey.removeAll()
        keyByToken.removeAll()
        thumbnailCache.removeAllObjects()
        genericIconCache.removeAll()
        lruKeys.removeAll()
        trackedCosts.removeAll()
        currentCachedBytes = 0
    }

    // MARK: - Private Completion & Strict 16 MB LRU Accounting

    private func completeRequest(
        cacheKey: String,
        generationID: UUID,
        cgImage: CGImage?,
        pointSize: CGFloat,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        // Ignore stale completions from cancelled requests so a newer request for the same key is never evicted.
        guard let current = inFlightByKey[cacheKey], current.generationID == generationID else {
            return
        }
        inFlightByKey.removeValue(forKey: cacheKey)
        for tokenID in current.callbacks.keys {
            keyByToken.removeValue(forKey: tokenID)
        }

        guard let cgImage else {
            return
        }

        // Compute aspect-preserving display size within `pointSize x pointSize`.
        let displaySize: NSSize = {
            guard pixelWidth > 0, pixelHeight > 0 else {
                return NSSize(width: pointSize, height: pointSize)
            }
            let aspect = CGFloat(pixelWidth) / CGFloat(pixelHeight)
            if aspect >= 1.0 {
                return NSSize(width: pointSize, height: max(1.0, round(pointSize / aspect)))
            } else {
                return NSSize(width: max(1.0, round(pointSize * aspect)), height: pointSize)
            }
        }()

        let image = NSImage(cgImage: cgImage, size: displaySize)
        let byteCost = max(1_024, cgImage.bytesPerRow * cgImage.height)

        storeInLRU(image: image, key: cacheKey, byteCost: byteCost)

        for callback in current.callbacks.values {
            callback(image)
        }
    }

    private func storeInLRU(image: NSImage, key: String, byteCost: Int) {
        guard byteCost <= maxCacheBytes else {
            return
        }

        if let oldCost = trackedCosts.removeValue(forKey: key) {
            currentCachedBytes = max(0, currentCachedBytes - oldCost)
            lruKeys.removeAll { $0 == key }
        }

        while (currentCachedBytes + byteCost) > maxCacheBytes, !lruKeys.isEmpty {
            let evictedKey = lruKeys.removeFirst()
            thumbnailCache.removeObject(forKey: evictedKey as NSString)
            if let evictedCost = trackedCosts.removeValue(forKey: evictedKey) {
                currentCachedBytes = max(0, currentCachedBytes - evictedCost)
            }
        }

        let box = CachedImageBox(image: image, byteCost: byteCost, key: key)
        thumbnailCache.setObject(box, forKey: key as NSString, cost: byteCost)
        lruKeys.append(key)
        trackedCosts[key] = byteCost
        currentCachedBytes += byteCost
    }

    private func touchLRUKey(_ key: String) {
        if lruKeys.last == key { return }
        if let idx = lruKeys.firstIndex(of: key) {
            lruKeys.remove(at: idx)
            lruKeys.append(key)
        }
    }

    private func thumbnailCacheKey(for item: FileItem, pointSize: CGFloat, scale: CGFloat) -> String {
        let modStamp = Int64(item.modificationDate.timeIntervalSince1970 * 1_000)
        return "\(item.url.path)|\(modStamp)|\(item.logicalSize)|\(Int(pointSize))x\(Int(scale))"
    }
}
