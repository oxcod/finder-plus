import CoreServices
import Dispatch
import Foundation
import Synchronization
import FinderPlusCore

// MARK: - FSEventsDirectoryWatcher

/// Coalesced `CoreServices` `FSEvents` directory watcher running on a dedicated serial `DispatchQueue`.
public final class FSEventsDirectoryWatcher: DirectoryWatcherProtocol, Sendable {
    private static let defaultLatencySeconds: CFTimeInterval = 0.05

    private final class CallbackContextBox {
        let watchedDirectoryURL: URL
        let realWatchedPath: String
        let onBatch: (_ paths: [String], _ rawFlags: [FSEventStreamEventFlags]) -> Void

        init(
            watchedDirectoryURL: URL,
            realWatchedPath: String,
            onBatch: @escaping (_ paths: [String], _ rawFlags: [FSEventStreamEventFlags]) -> Void
        ) {
            self.watchedDirectoryURL = watchedDirectoryURL
            self.realWatchedPath = realWatchedPath
            self.onBatch = onBatch
        }
    }

    private struct StreamRecord: @unchecked Sendable {
        let watchedDirectoryURL: URL
        let realWatchedPath: String
        let streamRef: FSEventStreamRef
        var continuations: [UUID: AsyncStream<DirectoryChangeEvent>.Continuation]
    }

    private let latency: CFTimeInterval
    private let eventQueue: DispatchQueue
    // Accessed exclusively on `eventQueue`
    private let streamsBox = Mutex<[URL: StreamRecord]>([:])

    public init(latency: CFTimeInterval = 0.05) {
        self.latency = max(0.01, latency)
        self.eventQueue = DispatchQueue(label: "com.finderplus.engine.fsevents", qos: .utility)
    }

    deinit {
        let activeRecords = streamsBox.withLock { dict -> [StreamRecord] in
            let all = Array(dict.values)
            dict.removeAll()
            return all
        }
        if !activeRecords.isEmpty {
            let queue = eventQueue
            queue.async {
                for rec in activeRecords {
                    Self.teardownStream(rec.streamRef)
                    for cont in rec.continuations.values {
                        cont.finish()
                    }
                }
            }
        }
    }

    public func watch(directory url: URL) -> AsyncStream<DirectoryChangeEvent> {
        let watchedURL = url.standardizedFileURL
        let realURL = url.resolvingSymlinksInPath().standardizedFileURL
        let realPath = realURL.path
        let subscriberID = UUID()

        return AsyncStream { continuation in
            eventQueue.async { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                self.addSubscriberOnQueue(
                    id: subscriberID,
                    watchedURL: watchedURL,
                    realPath: realPath,
                    continuation: continuation
                )
            }

            continuation.onTermination = { @Sendable [weak self] _ in
                guard let self else { return }
                self.eventQueue.async {
                    self.removeSubscriberOnQueue(id: subscriberID, watchedURL: watchedURL)
                }
            }
        }
    }

    public func stopWatching(directory url: URL) async {
        let watchedURL = url.standardizedFileURL
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            eventQueue.async { [weak self] in
                defer { done.resume() }
                guard let self else { return }
                let removed = self.streamsBox.withLock { $0.removeValue(forKey: watchedURL) }
                if let removed {
                    Self.teardownStream(removed.streamRef)
                    for cont in removed.continuations.values {
                        cont.finish()
                    }
                }
            }
        }
    }

    public func stopAll() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            eventQueue.async { [weak self] in
                defer { done.resume() }
                guard let self else { return }
                let allRecords = self.streamsBox.withLock { dict -> [StreamRecord] in
                    let values = Array(dict.values)
                    dict.removeAll()
                    return values
                }
                for rec in allRecords {
                    Self.teardownStream(rec.streamRef)
                    for cont in rec.continuations.values {
                        cont.finish()
                    }
                }
            }
        }
    }

    // MARK: - Queue-Confined Stream Management

    private func addSubscriberOnQueue(
        id: UUID,
        watchedURL: URL,
        realPath: String,
        continuation: AsyncStream<DirectoryChangeEvent>.Continuation
    ) {
        let alreadyExists = streamsBox.withLock { dict -> Bool in
            if var existing = dict[watchedURL] {
                existing.continuations[id] = continuation
                dict[watchedURL] = existing
                return true
            }
            return false
        }
        if alreadyExists {
            return
        }

        let box = CallbackContextBox(
            watchedDirectoryURL: watchedURL,
            realWatchedPath: realPath
        ) { [weak self] paths, rawFlags in
            self?.handleCallbackOnQueue(
                watchedURL: watchedURL,
                realWatchedPath: realPath,
                paths: paths,
                rawFlags: rawFlags
            )
        }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: nil,
            release: { infoPtr in
                guard let infoPtr else { return }
                Unmanaged<CallbackContextBox>.fromOpaque(infoPtr).release()
            },
            copyDescription: nil
        )

        let pathsToWatch = [realPath as CFString] as CFArray
        let streamFlags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
            guard let clientCallBackInfo, numEvents > 0 else { return }
            let box = Unmanaged<CallbackContextBox>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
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
                box.onBatch(extractedPaths, extractedFlags)
            }
        }

        guard let streamRef = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            streamFlags
        ) else {
            continuation.finish()
            return
        }

        FSEventStreamSetDispatchQueue(streamRef, eventQueue)
        guard FSEventStreamStart(streamRef) else {
            FSEventStreamInvalidate(streamRef)
            FSEventStreamRelease(streamRef)
            continuation.finish()
            return
        }

        let record = StreamRecord(
            watchedDirectoryURL: watchedURL,
            realWatchedPath: realPath,
            streamRef: streamRef,
            continuations: [id: continuation]
        )
        streamsBox.withLock { $0[watchedURL] = record }
    }

    private func removeSubscriberOnQueue(id: UUID, watchedURL: URL) {
        let streamToStop = streamsBox.withLock { dict -> FSEventStreamRef? in
            guard var existing = dict[watchedURL] else { return nil }
            existing.continuations.removeValue(forKey: id)
            if existing.continuations.isEmpty {
                dict.removeValue(forKey: watchedURL)
                return existing.streamRef
            }
            dict[watchedURL] = existing
            return nil
        }
        if let streamToStop {
            Self.teardownStream(streamToStop)
        }
    }

    private func handleCallbackOnQueue(
        watchedURL: URL,
        realWatchedPath: String,
        paths: [String],
        rawFlags: [FSEventStreamEventFlags]
    ) {
        let activeContinuations = streamsBox.withLock { dict -> [AsyncStream<DirectoryChangeEvent>.Continuation] in
            guard let record = dict[watchedURL] else { return [] }
            return Array(record.continuations.values)
        }
        guard !activeContinuations.isEmpty else { return }

        var combinedFlags: DirectoryChangeFlags = []
        var seenPaths = Set<String>()
        var affectedURLs: [URL] = []
        affectedURLs.reserveCapacity(paths.count)

        let realPrefix = realWatchedPath.hasSuffix("/") ? realWatchedPath : (realWatchedPath + "/")

        for idx in 0..<paths.count {
            let rawPath = paths[idx]
            let fFlag = rawFlags[idx]
            combinedFlags.formUnion(Self.translateFlags(fFlag))

            let mappedURL = Self.rebaseEventPath(
                rawPath,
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
        for cont in activeContinuations {
            cont.yield(event)
        }
    }

    // MARK: - Helpers

    private static func teardownStream(_ streamRef: FSEventStreamRef) {
        FSEventStreamStop(streamRef)
        FSEventStreamInvalidate(streamRef)
        FSEventStreamRelease(streamRef)
    }

    private static func rebaseEventPath(
        _ rawEventPath: String,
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
            return watchedURL.appendingPathComponent(relative).standardizedFileURL
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL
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
