import CoreServices
import Dispatch
import Foundation
import Synchronization
import FinderPlusCore

// MARK: - FSEventsDirectoryWatcher

/// Coalesced `CoreServices` `FSEvents` directory watcher running on a dedicated serial `DispatchQueue`.
/// Tracks each `watch(directory:)` subscription by its own `UUID` so stopping or cancelling one
/// subscription never disrupts concurrent or newly opened subscriptions on the same directory.
public final class FSEventsDirectoryWatcher: DirectoryWatcherProtocol, Sendable {
    private final class CallbackContextBox {
        let subscriptionID: UUID
        let watchedDirectoryURL: URL
        let realWatchedPath: String
        let onBatch: (_ paths: [String], _ rawFlags: [FSEventStreamEventFlags]) -> Void

        init(
            subscriptionID: UUID,
            watchedDirectoryURL: URL,
            realWatchedPath: String,
            onBatch: @escaping (_ paths: [String], _ rawFlags: [FSEventStreamEventFlags]) -> Void
        ) {
            self.subscriptionID = subscriptionID
            self.watchedDirectoryURL = watchedDirectoryURL
            self.realWatchedPath = realWatchedPath
            self.onBatch = onBatch
        }
    }

    static let streamCreateFlags = FSEventStreamCreateFlags(
        kFSEventStreamCreateFlagFileEvents |
        kFSEventStreamCreateFlagUseCFTypes |
        kFSEventStreamCreateFlagNoDefer |
        kFSEventStreamCreateFlagWatchRoot
    )

    private struct ActiveSubscription: @unchecked Sendable {
        let id: UUID
        let watchedDirectoryURL: URL
        var realWatchedPath: String?
        var streamRef: FSEventStreamRef?
        let continuation: AsyncStream<DirectoryChangeEvent>.Continuation
    }

    private let latency: CFTimeInterval
    private let eventQueue: DispatchQueue
    private let subscriptions = Mutex<[UUID: ActiveSubscription]>([:])

    public init(latency: CFTimeInterval = 0.05) {
        self.latency = max(0.01, latency)
        self.eventQueue = DispatchQueue(label: "com.finderplus.engine.fsevents", qos: .utility)
    }

    deinit {
        let activeRecords = subscriptions.withLock { dict -> [ActiveSubscription] in
            let all = Array(dict.values)
            dict.removeAll()
            return all
        }
        if !activeRecords.isEmpty {
            let queue = eventQueue
            queue.async {
                for rec in activeRecords {
                    if let ref = rec.streamRef {
                        Self.teardownStream(ref)
                    }
                    rec.continuation.finish()
                }
            }
        }
    }

    public func watch(directory url: URL) -> AsyncStream<DirectoryChangeEvent> {
        let watchedURL = url.standardizedFileURL
        let subscriptionID = UUID()

        return AsyncStream { continuation in
            // Register pending subscription synchronously before dispatching setup so an immediate
            // `onTermination` or `stopWatching` before `eventQueue` runs cancels cleanly with zero leaks!
            // NOTE: `realpath` canonicalization is deferred onto `eventQueue` so callers (including
            // `@MainActor`) never perform synchronous filesystem syscalls when subscribing.
            let initial = ActiveSubscription(
                id: subscriptionID,
                watchedDirectoryURL: watchedURL,
                realWatchedPath: nil,
                streamRef: nil,
                continuation: continuation
            )
            subscriptions.withLock { $0[subscriptionID] = initial }

            eventQueue.async { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                self.startSubscriptionOnQueue(id: subscriptionID)
            }

            continuation.onTermination = { @Sendable [weak self] _ in
                guard let self else { return }
                let removed = self.subscriptions.withLock { $0.removeValue(forKey: subscriptionID) }
                if let removed, removed.streamRef != nil {
                    self.eventQueue.async {
                        if let ref = removed.streamRef {
                            Self.teardownStream(ref)
                        }
                    }
                }
            }
        }
    }

    public func stopWatching(directory url: URL) async {
        let watchedURL = url.standardizedFileURL
        // Snapshot only subscriptions currently registered for `watchedURL` so any brand-new
        // subscription opened concurrently or afterwards is completely unaffected!
        let toStop = subscriptions.withLock { dict -> [ActiveSubscription] in
            let matchingIDs = dict.values
                .filter { $0.watchedDirectoryURL == watchedURL }
                .map(\.id)
            var removed: [ActiveSubscription] = []
            removed.reserveCapacity(matchingIDs.count)
            for id in matchingIDs {
                if let sub = dict.removeValue(forKey: id) {
                    removed.append(sub)
                }
            }
            return removed
        }

        guard !toStop.isEmpty else { return }

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            eventQueue.async {
                defer { done.resume() }
                for sub in toStop {
                    if let ref = sub.streamRef {
                        Self.teardownStream(ref)
                    }
                    sub.continuation.finish()
                }
            }
        }
    }

    public func stopAll() async {
        let toStop = subscriptions.withLock { dict -> [ActiveSubscription] in
            let values = Array(dict.values)
            dict.removeAll()
            return values
        }

        guard !toStop.isEmpty else { return }

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            eventQueue.async {
                defer { done.resume() }
                for sub in toStop {
                    if let ref = sub.streamRef {
                        Self.teardownStream(ref)
                    }
                    sub.continuation.finish()
                }
            }
        }
    }

    // MARK: - Queue-Confined Stream Creation & Event Delivery

    private func startSubscriptionOnQueue(id: UUID) {
        guard let pending = subscriptions.withLock({ $0[id] }) else {
            // Subscription was already cancelled before `eventQueue` ran
            return
        }

        let watchedURL = pending.watchedDirectoryURL
        let realPath = Self.canonicalKernelRealPath(for: watchedURL)

        // Bail out early if cancelled while `realpath` ran on `eventQueue`
        let stillRegistered = subscriptions.withLock { dict -> Bool in
            guard var current = dict[id] else { return false }
            current.realWatchedPath = realPath
            dict[id] = current
            return true
        }
        guard stillRegistered else { return }

        let box = CallbackContextBox(
            subscriptionID: id,
            watchedDirectoryURL: watchedURL,
            realWatchedPath: realPath
        ) { [weak self] paths, rawFlags in
            self?.handleCallbackOnQueue(
                subscriptionID: id,
                watchedURL: watchedURL,
                realWatchedPath: realPath,
                paths: paths,
                rawFlags: rawFlags
            )
        }

        // Use balanced `retain` + `release` callbacks with `passUnretained(box)` so if
        // `FSEventStreamCreate` returns `nil`, `box` is never leaked!
        let createdStream: FSEventStreamRef? = withExtendedLifetime(box) {
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { infoPtr in
                    guard let infoPtr else { return nil }
                    _ = Unmanaged<CallbackContextBox>.fromOpaque(infoPtr).retain()
                    return infoPtr
                },
                release: { infoPtr in
                    guard let infoPtr else { return }
                    Unmanaged<CallbackContextBox>.fromOpaque(infoPtr).release()
                },
                copyDescription: nil
            )

            let pathsToWatch = [realPath as CFString] as CFArray
            let streamFlags = Self.streamCreateFlags

            let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
                guard let clientCallBackInfo, numEvents > 0 else { return }
                let ctxBox = Unmanaged<CallbackContextBox>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
                let cfPaths = unsafeBitCast(eventPaths, to: NSArray.self)
                var extractedPaths: [String] = []
                extractedPaths.reserveCapacity(numEvents)
                var extractedFlags: [FSEventStreamEventFlags] = []
                extractedFlags.reserveCapacity(numEvents)

                for i in 0..<numEvents {
                    if let pathStr = cfPaths[i] as? String {
                        extractedPaths.append(pathStr)
                        extractedFlags.append(eventFlags[i])
                    }
                }
                if !extractedPaths.isEmpty {
                    ctxBox.onBatch(extractedPaths, extractedFlags)
                }
            }

            return FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                pathsToWatch,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency,
                streamFlags
            )
        }

        guard let streamRef = createdStream else {
            let removed = subscriptions.withLock { $0.removeValue(forKey: id) }
            removed?.continuation.finish()
            return
        }

        FSEventStreamSetDispatchQueue(streamRef, eventQueue)
        guard FSEventStreamStart(streamRef) else {
            FSEventStreamInvalidate(streamRef)
            FSEventStreamRelease(streamRef)
            let removed = subscriptions.withLock { $0.removeValue(forKey: id) }
            removed?.continuation.finish()
            return
        }

        // Attach `streamRef` if subscription is still active; if cancelled during startup, tear down immediately
        let stillActive = subscriptions.withLock { dict -> Bool in
            guard var current = dict[id] else { return false }
            current.streamRef = streamRef
            dict[id] = current
            return true
        }
        if !stillActive {
            Self.teardownStream(streamRef)
        }
    }

    private func handleCallbackOnQueue(
        subscriptionID: UUID,
        watchedURL: URL,
        realWatchedPath: String,
        paths: [String],
        rawFlags: [FSEventStreamEventFlags]
    ) {
        guard let continuation = subscriptions.withLock({ $0[subscriptionID]?.continuation }) else {
            return
        }

        var combinedFlags: DirectoryChangeFlags = []
        var seenPaths = Set<String>()
        var affectedURLs: [URL] = []
        affectedURLs.reserveCapacity(paths.count)

        let realPrefix = realWatchedPath.hasSuffix("/") ? realWatchedPath : (realWatchedPath + "/")

        for idx in 0..<paths.count {
            let rawPath = paths[idx]
            let fFlag = rawFlags[idx]
            combinedFlags.formUnion(Self.translateFlags(fFlag))
            let isDirEvent = (fFlag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0

            let mappedURL = Self.rebaseEventPath(
                rawPath,
                isDirectory: isDirEvent,
                realWatchedPath: realWatchedPath,
                realPrefix: realPrefix,
                watchedURL: watchedURL
            )
            if seenPaths.insert(mappedURL.path).inserted {
                affectedURLs.append(mappedURL)
            }
        }

        if combinedFlags.isEmpty {
            combinedFlags = [.modified]
        }

        let event = DirectoryChangeEvent(
            watchedDirectoryURL: watchedURL,
            affectedURLs: affectedURLs,
            flags: combinedFlags,
            timestamp: Date()
        )
        continuation.yield(event)
    }

    // MARK: - Helpers

    private static func teardownStream(_ streamRef: FSEventStreamRef) {
        FSEventStreamStop(streamRef)
        FSEventStreamInvalidate(streamRef)
        FSEventStreamRelease(streamRef)
    }

    private static func canonicalKernelRealPath(for url: URL) -> String {
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX) + 4)
        let ok = url.path.withCString { cPath in
            Darwin.realpath(cPath, &resolved) != nil
        }
        if ok {
            let utf8Bytes = resolved.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: utf8Bytes, as: UTF8.self)
        }
        return url.resolvingSymlinksInPath().path
    }

    private static func rebaseEventPath(
        _ rawEventPath: String,
        isDirectory: Bool,
        realWatchedPath: String,
        realPrefix: String,
        watchedURL: URL
    ) -> URL {
        let trimmed = rawEventPath.count > 1 && rawEventPath.hasSuffix("/")
            ? String(rawEventPath.dropLast())
            : rawEventPath

        if trimmed == realWatchedPath {
            return watchedURL
        }
        if trimmed.hasPrefix(realPrefix) {
            let relative = String(trimmed.dropFirst(realPrefix.count))
            let base = watchedURL.path
            let joined = base.hasSuffix("/") ? (base + relative) : (base + "/" + relative)
            return URL(fileURLWithPath: joined, isDirectory: isDirectory)
        }
        return URL(fileURLWithPath: trimmed, isDirectory: isDirectory)
    }

    private static func translateFlags(_ raw: FSEventStreamEventFlags) -> DirectoryChangeFlags {
        var out: DirectoryChangeFlags = []
        if (raw & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)) != 0 {
            out.insert(.created)
        }
        if (raw & FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)) != 0 {
            out.insert(.modified)
        }
        if (raw & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)) != 0 {
            out.insert(.removed)
        }
        if (raw & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)) != 0 {
            out.insert(.renamed)
        }
        let metaMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemInodeMetaMod |
            kFSEventStreamEventFlagItemXattrMod |
            kFSEventStreamEventFlagItemChangeOwner |
            kFSEventStreamEventFlagItemFinderInfoMod
        )
        if (raw & metaMask) != 0 {
            out.insert(.attributesChanged)
        }
        if (raw & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 {
            out.insert(.rootChanged)
        }
        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped
        )
        if (raw & rescanMask) != 0 {
            out.insert(.mustRescanSubdirectories)
        }
        if out.isEmpty {
            out.insert(.modified)
        }
        return out
    }
}
