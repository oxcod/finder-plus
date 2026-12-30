import Darwin
import Dispatch
import Foundation
import Synchronization
import FinderPlusCore

// MARK: - Cooperative Walk Cancellation Token

private final class WalkCancellationToken: Sendable {
    private let cancelled = Mutex(false)

    var isCancelled: Bool {
        cancelled.withLock { $0 }
    }

    func cancel() {
        cancelled.withLock { $0 = true }
    }
}

// MARK: - Bounded Cancellation-Aware Async Concurrency Gate

/// Lightweight cancellation-aware actor semaphore capping concurrent recursive disk walks
/// with O(1) amortized head-indexed dequeue (no `removeFirst()` array shifts).
private actor WalkConcurrencyLimiter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var queue: [Waiter?] = []
    private var headIndex: Int = 0
    private var indexByID: [UUID: Int] = [:]

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let idx = queue.count
                queue.append(Waiter(id: waiterID, continuation: continuation))
                indexByID[waiterID] = idx
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = indexByID.removeValue(forKey: id) else { return }
        if let waiter = queue[idx] {
            queue[idx] = nil
            compactHeadIfNeeded()
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    func release() {
        while headIndex < queue.count {
            let maybeWaiter = queue[headIndex]
            queue[headIndex] = nil
            headIndex += 1
            if let waiter = maybeWaiter {
                indexByID.removeValue(forKey: waiter.id)
                compactHeadIfNeeded()
                waiter.continuation.resume()
                return
            }
        }
        compactHeadIfNeeded()
        activeCount = max(0, activeCount - 1)
    }

    private func compactHeadIfNeeded() {
        while headIndex < queue.count && queue[headIndex] == nil {
            headIndex += 1
        }
        if headIndex >= queue.count {
            queue.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 64 && headIndex * 2 >= queue.count {
            let remaining = Array(queue[headIndex...])
            queue = remaining
            headIndex = 0
            indexByID.removeAll(keepingCapacity: true)
            for (i, entry) in queue.enumerated() {
                if let entry {
                    indexByID[entry.id] = i
                }
            }
        }
    }
}

// MARK: - Internal Test Seam for Syscall Fault Injection & Concurrency Observation

struct FolderSizeWalkHooks: Sendable {
    var onOpenDirectory: (@Sendable (_ path: String, _ isRoot: Bool) -> Int32?)?
    var onBulkReadError: (@Sendable (_ path: String, _ isRoot: Bool, _ iteration: Int) -> Int32?)?
    var onWalkEntered: (@Sendable (_ rootPath: String) -> Void)?
    var onWalkExited: (@Sendable (_ rootPath: String) -> Void)?

    init(
        onOpenDirectory: (@Sendable (_ path: String, _ isRoot: Bool) -> Int32?)? = nil,
        onBulkReadError: (@Sendable (_ path: String, _ isRoot: Bool, _ iteration: Int) -> Int32?)? = nil,
        onWalkEntered: (@Sendable (_ rootPath: String) -> Void)? = nil,
        onWalkExited: (@Sendable (_ rootPath: String) -> Void)? = nil
    ) {
        self.onOpenDirectory = onOpenDirectory
        self.onBulkReadError = onBulkReadError
        self.onWalkEntered = onWalkEntered
        self.onWalkExited = onWalkExited
    }
}

// MARK: - DarwinFolderSizeService

/// Actor-backed recursive `getattrlistbulk` folder sizer with a 4,096-entry LRU cache,
/// per-subscriber reference-counted in-flight deduplication, subscriber-safe force-refresh migration,
/// bounded fixed-window streaming concurrency, FD-pinned `openat(..., O_DIRECTORY | O_NOFOLLOW)`
/// cycle/symlink-safe traversal, partial I/O tracking, and O(N) sibling proportion reconciliation.
public actor DarwinFolderSizeService: FolderSizeServiceProtocol {
    public static let defaultMaxCacheEntries = 4_096
    private static let progressReportFileInterval = 4_096
    private static let minProgressReportIntervalNs: UInt64 = 150_000_000 // 150ms wall-clock throttle
    private static let walkQueue = DispatchQueue(
        label: "com.finderplus.engine.folder-sizer",
        qos: .utility,
        attributes: .concurrent
    )

    private struct CacheEntry {
        var info: FolderSizeInfo
        var lastAccessTick: UInt64
    }

    private struct InvalidationStamp {
        let path: String
        let prefix: String
        let generation: UInt64
    }

    private struct InFlightJob {
        let id: UUID
        let startGeneration: UInt64
        let walkExclusions: Set<String>
        let cancelToken: WalkCancellationToken
        let task: Task<FolderSizeInfo, Error>
        var subscribers: Set<UUID>
        var progressListeners: [UUID: @Sendable (Int64, Int) -> Void]
        var lastPartialBytes: Int64 = 0
        var lastFileCount: Int = 0
    }

    private struct SupersededRedirect {
        let targetJobID: UUID
        let targetTask: Task<FolderSizeInfo, Error>
        var pendingWaiters: Int
    }

    private struct VisitedDirectoryID: Hashable, Sendable {
        let dev: Int32
        let ino: UInt64
    }

    private let maxCacheEntries: Int
    private let maxConcurrentWalks: Int
    private let limiter: WalkConcurrencyLimiter
    private let walkHooks: FolderSizeWalkHooks?
    private var cache: [URL: CacheEntry] = [:]
    private var accessCounter: UInt64 = 0
    private var inFlight: [URL: InFlightJob] = [:]
    private var supersededRedirects: [UUID: SupersededRedirect] = [:]
    private var excludedDirectoryNames: Set<String>

    private var currentGeneration: UInt64 = 0
    private var invalidationHistory: [InvalidationStamp] = []

    public init(
        maxCacheEntries: Int = DarwinFolderSizeService.defaultMaxCacheEntries,
        maxConcurrentWalks: Int = 6,
        excludedDirectoryNames: Set<String> = Set(AppSettings.defaultExcludedDirectoryNames)
    ) {
        let boundedConcurrency = max(1, maxConcurrentWalks)
        self.maxCacheEntries = max(16, maxCacheEntries)
        self.maxConcurrentWalks = boundedConcurrency
        self.limiter = WalkConcurrencyLimiter(maxConcurrent: boundedConcurrency)
        self.walkHooks = nil
        self.excludedDirectoryNames = Self.normalizeExcludedDirectoryNames(excludedDirectoryNames)
    }

    init(
        maxCacheEntries: Int = DarwinFolderSizeService.defaultMaxCacheEntries,
        maxConcurrentWalks: Int = 6,
        excludedDirectoryNames: Set<String> = Set(AppSettings.defaultExcludedDirectoryNames),
        walkHooks: FolderSizeWalkHooks?
    ) {
        let boundedConcurrency = max(1, maxConcurrentWalks)
        self.maxCacheEntries = max(16, maxCacheEntries)
        self.maxConcurrentWalks = boundedConcurrency
        self.limiter = WalkConcurrencyLimiter(maxConcurrent: boundedConcurrency)
        self.walkHooks = walkHooks
        self.excludedDirectoryNames = Self.normalizeExcludedDirectoryNames(excludedDirectoryNames)
    }

    private static func normalizeExcludedDirectoryNames(_ names: Set<String>) -> Set<String> {
        AppSettings.normalizeExcludedDirectorySet(names)
    }

    public func setExcludedDirectories(_ names: Set<String>) async {
        let normalized = Self.normalizeExcludedDirectoryNames(names)
        guard normalized != excludedDirectoryNames else { return }
        excludedDirectoryNames = normalized

        currentGeneration &+= 1
        invalidationHistory.append(InvalidationStamp(
            path: "/",
            prefix: "/",
            generation: currentGeneration
        ))
        if invalidationHistory.count > 2_048 {
            invalidationHistory.removeFirst(invalidationHistory.count - 1_024)
        }

        for (_, job) in inFlight {
            job.cancelToken.cancel()
            job.task.cancel()
        }
        inFlight.removeAll()
        cache.removeAll()
    }

    public func calculateFolderSize(at url: URL, forceRefresh: Bool) async throws -> FolderSizeInfo {
        let subscriberID = UUID()
        return try await calculateInternal(
            at: url,
            forceRefresh: forceRefresh,
            subscriberID: subscriberID,
            progressHandler: nil
        )
    }

    public func cachedSize(for url: URL) async -> FolderSizeState {
        let key = normalizeKey(url)
        guard var entry = cache[key] else {
            if let job = inFlight[key] {
                return .calculating(partialBytes: job.lastPartialBytes, fileCount: job.lastFileCount)
            }
            return .uncalculated
        }
        accessCounter &+= 1
        entry.lastAccessTick = accessCounter
        cache[key] = entry
        return .ready(from: entry.info, maxSiblingBytes: entry.info.logicalBytes)
    }

    public func invalidate(at url: URL) async {
        let key = normalizeKey(url)
        let keyPath = key.path
        let keyPrefix = keyPath.hasSuffix("/") ? keyPath : (keyPath + "/")

        currentGeneration &+= 1
        invalidationHistory.append(InvalidationStamp(
            path: keyPath,
            prefix: keyPrefix,
            generation: currentGeneration
        ))
        // Bound invalidation history ring while active jobs are bounded
        if invalidationHistory.count > 2_048 {
            invalidationHistory.removeFirst(invalidationHistory.count - 1_024)
        }

        // Cancel and remove any in-flight job on this URL or its ancestors/descendants
        let matchingFlightKeys = inFlight.keys.filter { flightURL in
            isRelatedPath(flightURL.path, targetPath: keyPath, targetPrefix: keyPrefix)
        }
        for flightKey in matchingFlightKeys {
            if let job = inFlight.removeValue(forKey: flightKey) {
                job.cancelToken.cancel()
                job.task.cancel()
            }
        }

        // Evict exact match, descendants, and ancestor directories whose totals changed
        let keysToRemove = cache.keys.filter { cachedURL in
            isRelatedPath(cachedURL.path, targetPath: keyPath, targetPrefix: keyPrefix)
        }
        for k in keysToRemove {
            cache.removeValue(forKey: k)
        }
    }

    public func cancelCalculations(for urls: [URL]) async {
        for url in urls {
            let key = normalizeKey(url)
            if let job = inFlight.removeValue(forKey: key) {
                job.cancelToken.cancel()
                job.task.cancel()
            }
        }
    }

    nonisolated public func streamFolderSizes(
        for directoryURLs: [URL],
        maxSiblingHint: Int64
    ) -> AsyncStream<(URL, FolderSizeState)> {
        let streamSubscriberID = UUID()
        return AsyncStream { continuation in
            let producerTask = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runStreamingBatch(
                    directoryURLs: directoryURLs,
                    maxSiblingHint: maxSiblingHint,
                    streamSubscriberID: streamSubscriberID,
                    continuation: continuation
                )
            }

            continuation.onTermination = { @Sendable [weak self] termination in
                producerTask.cancel()
                if case .cancelled = termination, let self {
                    Task {
                        await self.unsubscribeStreamSubscriber(
                            streamSubscriberID,
                            for: directoryURLs
                        )
                    }
                }
            }
        }
    }

    // MARK: - Internal Streaming Coordinator

    private func unsubscribeStreamSubscriber(_ subscriberID: UUID, for urls: [URL]) {
        for url in urls {
            let key = normalizeKey(url)
            guard var job = inFlight[key] else { continue }
            job.subscribers.remove(subscriberID)
            job.progressListeners.removeValue(forKey: subscriberID)
            if job.subscribers.isEmpty {
                job.cancelToken.cancel()
                job.task.cancel()
                inFlight.removeValue(forKey: key)
            } else {
                inFlight[key] = job
            }
        }
    }

    private func runStreamingBatch(
        directoryURLs: [URL],
        maxSiblingHint: Int64,
        streamSubscriberID: UUID,
        continuation: AsyncStream<(URL, FolderSizeState)>.Continuation
    ) async {
        if directoryURLs.isEmpty {
            continuation.finish()
            return
        }

        var runningMaxBytes = max(0, maxSiblingHint)
        var completedInfos: [(url: URL, info: FolderSizeInfo)] = []
        var emittedProportions: [URL: Double] = [:]
        var pendingURLs: [URL] = []

        var initialHits: [(URL, FolderSizeInfo)] = []
        for rawURL in directoryURLs {
            let key = normalizeKey(rawURL)
            if excludedDirectoryNames.contains(key.lastPathComponent) {
                // Skip spawning any recursive disk walk for excluded sibling folders (`0` disk I/O)
                continuation.yield((rawURL, .uncalculated))
                continue
            }
            if var entry = cache[key] {
                accessCounter &+= 1
                entry.lastAccessTick = accessCounter
                cache[key] = entry
                initialHits.append((rawURL, entry.info))
                if entry.info.logicalBytes > runningMaxBytes {
                    runningMaxBytes = entry.info.logicalBytes
                }
            } else {
                pendingURLs.append(rawURL)
            }
        }

        for (rawURL, info) in initialHits {
            let effectiveMax = max(runningMaxBytes, info.logicalBytes)
            let state = FolderSizeState.ready(from: info, maxSiblingBytes: effectiveMax)
            completedInfos.append((rawURL, info))
            if case .ready(_, _, _, _, let prop) = state {
                emittedProportions[rawURL] = prop
            }
            continuation.yield((rawURL, state))
        }

        for rawURL in pendingURLs {
            let key = normalizeKey(rawURL)
            if let existing = inFlight[key] {
                continuation.yield((
                    rawURL,
                    .calculating(partialBytes: existing.lastPartialBytes, fileCount: existing.lastFileCount)
                ))
            } else {
                continuation.yield((rawURL, .calculating(partialBytes: 0, fileCount: 0)))
            }
        }

        if pendingURLs.isEmpty {
            continuation.finish()
            return
        }

        enum BatchEvent: Sendable {
            case completed(URL, Result<FolderSizeInfo, Error>)
        }

        // Fixed-concurrency sliding window: keep at most `maxConcurrentWalks` child tasks active
        // in the TaskGroup instead of allocating N upfront tasks/continuations for huge directories.
        let windowSize = min(maxConcurrentWalks, pendingURLs.count)
        var nextPendingIndex = 0

        await withTaskGroup(of: BatchEvent.self) { group in
            func enqueueNextIfAvailable() {
                guard !Task.isCancelled, nextPendingIndex < pendingURLs.count else { return }
                let rawURL = pendingURLs[nextPendingIndex]
                nextPendingIndex += 1
                group.addTask {
                    do {
                        let info = try await self.calculateInternal(
                            at: rawURL,
                            forceRefresh: false,
                            subscriberID: streamSubscriberID,
                            progressHandler: { partialBytes, files in
                                continuation.yield((rawURL, .calculating(partialBytes: partialBytes, fileCount: files)))
                            }
                        )
                        return .completed(rawURL, .success(info))
                    } catch {
                        return .completed(rawURL, .failure(error))
                    }
                }
            }

            for _ in 0..<windowSize {
                enqueueNextIfAvailable()
            }

            for await event in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                switch event {
                case .completed(let rawURL, .success(let info)):
                    if info.logicalBytes > runningMaxBytes {
                        runningMaxBytes = info.logicalBytes
                    }
                    let effectiveMax = max(runningMaxBytes, info.logicalBytes)
                    let newState = FolderSizeState.ready(from: info, maxSiblingBytes: effectiveMax)
                    if case .ready(_, _, _, _, let prop) = newState {
                        emittedProportions[rawURL] = prop
                    }
                    continuation.yield((rawURL, newState))
                    completedInfos.append((rawURL, info))

                case .completed(let rawURL, .failure(let error)):
                    if error is CancellationError || (error as? FinderPlusError) == .operationCancelled {
                        // Do not surface cancellation as `.failed`
                    } else {
                        continuation.yield((rawURL, .failed(error.localizedDescription)))
                    }
                }

                enqueueNextIfAvailable()
            }
        }

        // Single O(N) final proportion reconciliation pass at batch completion (eliminates O(N^2) re-broadcast storm).
        if !Task.isCancelled && runningMaxBytes > 0 {
            for prior in completedInfos {
                let updated = FolderSizeState.ready(from: prior.info, maxSiblingBytes: runningMaxBytes)
                if case .ready(_, _, _, _, let newProp) = updated {
                    let oldProp = emittedProportions[prior.url] ?? -1.0
                    if abs(newProp - oldProp) > 1e-9 {
                        emittedProportions[prior.url] = newProp
                        continuation.yield((prior.url, updated))
                    }
                }
            }
        }

        continuation.finish()
    }

    // MARK: - Reference-Counted Deduplicated Calculation + Generation-Guarded LRU

    private func calculateInternal(
        at url: URL,
        forceRefresh: Bool,
        subscriberID: UUID,
        progressHandler: (@Sendable (Int64, Int) -> Void)?
    ) async throws -> FolderSizeInfo {
        let key = normalizeKey(url)
        let rootIsExcluded = AppSettings.isExcludedDirectoryName(key.lastPathComponent, in: excludedDirectoryNames)

        if !forceRefresh && rootIsExcluded {
            return FolderSizeInfo(
                logicalBytes: 0,
                allocatedBytes: 0,
                fileCount: 0,
                directoryCount: 0,
                isSkipped: true
            )
        }

        if !forceRefresh, var hit = cache[key] {
            accessCounter &+= 1
            hit.lastAccessTick = accessCounter
            cache[key] = hit
            return hit.info
        }

        // When `forceRefresh == true` AND the root URL itself is in `excludedDirectoryNames`
        // (explicit user Get Info on `node_modules`), walk that root without self-exclusion.
        let walkExclusions: Set<String> = (forceRefresh && rootIsExcluded) ? [] : excludedDirectoryNames
        let shouldCacheResult = !(forceRefresh && rootIsExcluded)

        // Reuse an active in-flight job whenever:
        // - `!forceRefresh`, OR
        // - `forceRefresh == true` and the active walk is ALREADY running for the current generation
        //   with identical exclusions (prevents cancelling other subscribers unnecessarily).
        if var existing = inFlight[key],
           (!forceRefresh || (existing.startGeneration == currentGeneration && existing.walkExclusions == walkExclusions)) {
            existing.subscribers.insert(subscriberID)
            if let progressHandler {
                existing.progressListeners[subscriberID] = progressHandler
            }
            let existingID = existing.id
            let existingTask = existing.task
            inFlight[key] = existing

            return try await awaitJobFollowingSupersedes(
                key: key,
                initialJobID: existingID,
                initialTask: existingTask,
                subscriberID: subscriberID,
                isOwner: false,
                startGeneration: existing.startGeneration,
                shouldCache: shouldCacheResult
            )
        }

        let supersededOldJob: InFlightJob? = forceRefresh ? inFlight.removeValue(forKey: key) : nil

        let jobID = UUID()
        let startGen = currentGeneration
        let cancelToken = WalkCancellationToken()
        var mergedSubscribers: Set<UUID> = supersededOldJob?.subscribers ?? []
        mergedSubscribers.insert(subscriberID)
        var listeners: [UUID: @Sendable (Int64, Int) -> Void] = supersededOldJob?.progressListeners ?? [:]
        if let progressHandler {
            listeners[subscriberID] = progressHandler
        }

        let limiter = self.limiter
        let hooks = self.walkHooks
        let task = Task<FolderSizeInfo, Error> { [weak self] in
            try await limiter.acquire()
            defer {
                Task { await limiter.release() }
            }
            if Task.isCancelled || cancelToken.isCancelled {
                throw FinderPlusError.operationCancelled
            }
            return try await withCheckedThrowingContinuation { continuation in
                Self.walkQueue.async { [weak self] in
                    if cancelToken.isCancelled {
                        continuation.resume(throwing: FinderPlusError.operationCancelled)
                        return
                    }
                    do {
                        let result = try Self.walkFolderSizeSync(
                            at: key,
                            excludedDirectoryNames: walkExclusions,
                            cancelToken: cancelToken,
                            hooks: hooks
                        ) { partialBytes, files in
                            guard let self else { return }
                            Task {
                                await self.broadcastProgress(
                                    key: key,
                                    jobID: jobID,
                                    partialBytes: partialBytes,
                                    fileCount: files
                                )
                            }
                        }
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        inFlight[key] = InFlightJob(
            id: jobID,
            startGeneration: startGen,
            walkExclusions: walkExclusions,
            cancelToken: cancelToken,
            task: task,
            subscribers: mergedSubscribers,
            progressListeners: listeners
        )

        // If `forceRefresh` superseded an older in-flight job, migrate its subscribers to the
        // replacement task before cancelling the stale walk so they never remain stuck in `.calculating`.
        if let oldJob = supersededOldJob {
            if !oldJob.subscribers.isEmpty {
                supersededRedirects[oldJob.id] = SupersededRedirect(
                    targetJobID: jobID,
                    targetTask: task,
                    pendingWaiters: oldJob.subscribers.count
                )
                if supersededRedirects.count > 256 {
                    let excess = supersededRedirects.count - 128
                    for staleID in supersededRedirects.keys.prefix(excess) {
                        supersededRedirects.removeValue(forKey: staleID)
                    }
                }
            }
            oldJob.cancelToken.cancel()
            oldJob.task.cancel()
        }

        return try await awaitJobFollowingSupersedes(
            key: key,
            initialJobID: jobID,
            initialTask: task,
            subscriberID: subscriberID,
            isOwner: true,
            startGeneration: startGen,
            shouldCache: shouldCacheResult
        )
    }

    private func awaitJobFollowingSupersedes(
        key: URL,
        initialJobID: UUID,
        initialTask: Task<FolderSizeInfo, Error>,
        subscriberID: UUID,
        isOwner initialIsOwner: Bool,
        startGeneration: UInt64,
        shouldCache: Bool
    ) async throws -> FolderSizeInfo {
        var currentJobID = initialJobID
        var currentTask = initialTask
        var isOwner = initialIsOwner

        while true {
            let observedJobID = currentJobID
            do {
                let info = try await withTaskCancellationHandler {
                    try await currentTask.value
                } onCancel: {
                    Task {
                        await self.handleSubscriberCancelled(
                            key: key,
                            jobID: observedJobID,
                            subscriberID: subscriberID
                        )
                    }
                }

                if isOwner {
                    finishJobSuccess(
                        key: key,
                        jobID: currentJobID,
                        startGeneration: startGeneration,
                        info: info,
                        shouldCache: shouldCache
                    )
                }
                // If this job was superseded just before it finished naturally, ensure this subscriber
                // is also detached from any replacement job and decrement any unused redirect slot.
                detachSubscriberOnCompletion(
                    key: key,
                    jobID: currentJobID,
                    subscriberID: subscriberID
                )
                _ = consumeSupersededRedirect(for: currentJobID)
                return info
            } catch {
                let isCancelError = (error is CancellationError)
                    || ((error as? FinderPlusError) == .operationCancelled)
                if !Task.isCancelled, isCancelError, let redirect = consumeSupersededRedirect(for: currentJobID) {
                    currentJobID = redirect.targetJobID
                    currentTask = redirect.targetTask
                    isOwner = false
                    continue
                }

                if isOwner {
                    finishJobFailure(key: key, jobID: currentJobID)
                } else {
                    detachSubscriberOnCompletion(
                        key: key,
                        jobID: currentJobID,
                        subscriberID: subscriberID
                    )
                }
                if error is CancellationError {
                    throw FinderPlusError.operationCancelled
                }
                throw error
            }
        }
    }

    private func consumeSupersededRedirect(for oldJobID: UUID) -> (targetJobID: UUID, targetTask: Task<FolderSizeInfo, Error>)? {
        guard var redirect = supersededRedirects[oldJobID] else { return nil }
        let result = (redirect.targetJobID, redirect.targetTask)
        redirect.pendingWaiters -= 1
        if redirect.pendingWaiters <= 0 {
            supersededRedirects.removeValue(forKey: oldJobID)
        } else {
            supersededRedirects[oldJobID] = redirect
        }
        return result
    }

    private func broadcastProgress(key: URL, jobID: UUID, partialBytes: Int64, fileCount: Int) {
        guard var job = inFlight[key], job.id == jobID else { return }
        guard partialBytes > job.lastPartialBytes || fileCount > job.lastFileCount else { return }
        job.lastPartialBytes = max(job.lastPartialBytes, partialBytes)
        job.lastFileCount = max(job.lastFileCount, fileCount)
        inFlight[key] = job
        for callback in job.progressListeners.values {
            callback(job.lastPartialBytes, job.lastFileCount)
        }
    }

    private func detachSubscriberOnCompletion(key: URL, jobID: UUID, subscriberID: UUID) {
        guard var job = inFlight[key], (job.id == jobID || job.subscribers.contains(subscriberID)) else { return }
        job.subscribers.remove(subscriberID)
        job.progressListeners.removeValue(forKey: subscriberID)
        inFlight[key] = job
    }

    private func handleSubscriberCancelled(key: URL, jobID: UUID, subscriberID: UUID) {
        guard var job = inFlight[key], (job.id == jobID || job.subscribers.contains(subscriberID)) else { return }
        job.subscribers.remove(subscriberID)
        job.progressListeners.removeValue(forKey: subscriberID)
        // Only cancel the underlying disk walk when the LAST active subscriber departs!
        if job.subscribers.isEmpty {
            job.cancelToken.cancel()
            job.task.cancel()
            inFlight.removeValue(forKey: key)
        } else {
            inFlight[key] = job
        }
    }

    private func finishJobSuccess(
        key: URL,
        jobID: UUID,
        startGeneration: UInt64,
        info: FolderSizeInfo,
        shouldCache: Bool = true
    ) {
        guard let job = inFlight[key], job.id == jobID else {
            // Job was removed/invalidated or superseded by `forceRefresh`; never repopulate stale cache!
            return
        }
        inFlight.removeValue(forKey: key)
        // NEVER store partial I/O-errored results into the permanent full LRU cache as complete!
        guard shouldCache, !info.isPartial else { return }

        // Verify no invalidation stamp after `startGeneration` affected `key`
        let keyPath = key.path
        let wasInvalidated = invalidationHistory.contains { stamp in
            stamp.generation > startGeneration
                && isRelatedPath(keyPath, targetPath: stamp.path, targetPrefix: stamp.prefix)
        }
        guard !wasInvalidated else { return }

        insertCache(key: key, info: info)
    }

    private func finishJobFailure(key: URL, jobID: UUID) {
        if let job = inFlight[key], job.id == jobID {
            inFlight.removeValue(forKey: key)
        }
    }

    private func insertCache(key: URL, info: FolderSizeInfo) {
        accessCounter &+= 1
        cache[key] = CacheEntry(info: info, lastAccessTick: accessCounter)
        if cache.count > maxCacheEntries {
            evictLRUEntries()
        }
    }

    private func evictLRUEntries() {
        let targetRemoval = max(1, cache.count - maxCacheEntries + min(64, maxCacheEntries / 16))
        let sortedOldest = cache
            .sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }
            .prefix(targetRemoval)
        for (oldKey, _) in sortedOldest {
            cache.removeValue(forKey: oldKey)
        }
    }

    private func normalizeKey(_ url: URL) -> URL {
        url.standardizedFileURL
    }

    private func isRelatedPath(_ candidatePath: String, targetPath: String, targetPrefix: String) -> Bool {
        if candidatePath == targetPath { return true }
        if candidatePath.hasPrefix(targetPrefix) { return true }
        let candidatePrefix = candidatePath.hasSuffix("/") ? candidatePath : (candidatePath + "/")
        return targetPath.hasPrefix(candidatePrefix)
    }

    // MARK: - Thread-Safe Child Mount-Point Boundary Discovery (`getfsstat`)

    /// Returns all currently mounted filesystem paths (plus `~/Library/CloudStorage`) that are
    /// strict descendants of `rootPath`, preventing recursive folder walks from crossing volume
    /// or FileProvider boundaries. CloudStorage is registered INDEPENDENTLY of `getfsstat` succeeding.
    static func childMountPointPaths(
        under rootPath: String,
        mountPathsProvider: (() -> [String]?)? = nil
    ) -> Set<String> {
        let normalizedRoot = normalizeMountPath(rootPath)
        let rootPrefix = normalizedRoot == "/" ? "/" : (normalizedRoot + "/")

        let canonicalRoot: String = {
            var resolved = [CChar](repeating: 0, count: Int(PATH_MAX) + 4)
            let ok = normalizedRoot.withCString { Darwin.realpath($0, &resolved) != nil }
            if ok {
                let bytes = resolved.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                return normalizeMountPath(String(decoding: bytes, as: UTF8.self))
            }
            return normalizedRoot
        }()
        let canonicalPrefix = canonicalRoot == "/" ? "/" : (canonicalRoot + "/")

        var excluded: Set<String> = []
        let registerDescendantBoundary: (String) -> Void = { rawBoundary in
            let boundary = normalizeMountPath(rawBoundary)
            if boundary != normalizedRoot && boundary.hasPrefix(rootPrefix) {
                excluded.insert(boundary)
            }
            if canonicalRoot != normalizedRoot,
               boundary != canonicalRoot,
               boundary.hasPrefix(canonicalPrefix) {
                let rel = String(boundary.dropFirst(canonicalPrefix.count))
                excluded.insert(rootPrefix + rel)
            }
        }

        // macOS FileProvider cloud drives under `~/Library/CloudStorage` are virtual domains that
        // do not appear as traditional `getfsstat` mount points, yet recursive `getattrlistbulk`
        // walks into disconnected providers can stall for 15s+ with `ETIMEDOUT`. Register this
        // boundary unconditionally BEFORE querying `getfsstat` so `getfsstat` failure never drops it.
        let cloudStoragePath = normalizeMountPath(NSHomeDirectory() + "/Library/CloudStorage")
        registerDescendantBoundary(cloudStoragePath)

        let rawMounts: [String]
        if let mountPathsProvider {
            rawMounts = mountPathsProvider() ?? []
        } else {
            rawMounts = Self.queryMountedFilesystemPaths()
        }

        for mntPath in rawMounts {
            registerDescendantBoundary(mntPath)
        }

        return excluded
    }

    private static func queryMountedFilesystemPaths() -> [String] {
        let count = Darwin.getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }

        let capacity = Int(count) + 8
        var stats = Array(repeating: statfs(), count: capacity)
        let byteSize = Int32(capacity * MemoryLayout<statfs>.stride)
        let fetched = stats.withUnsafeMutableBufferPointer { buf -> Int32 in
            Darwin.getfsstat(buf.baseAddress, byteSize, MNT_NOWAIT)
        }
        guard fetched > 0 else { return [] }

        var mounts: [String] = []
        mounts.reserveCapacity(Int(fetched))
        for idx in 0..<Int(fetched) {
            let mntPath: String = withUnsafePointer(to: stats[idx].f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                    String(cString: cStr)
                }
            }
            mounts.append(mntPath)
        }
        return mounts
    }

    private static func normalizeMountPath(_ raw: String) -> String {
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        var trimmed = raw
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    // MARK: - FD-Pinned `openat(..., O_DIRECTORY | O_NOFOLLOW)` + `getattrlistbulk` Tree Walker

    private struct DirectoryFrame {
        let fd: Int32
        let path: String
        var pendingChildNames: [String]
    }

    private static func walkFolderSizeSync(
        at rootURL: URL,
        excludedDirectoryNames: Set<String> = [],
        cancelToken: WalkCancellationToken,
        hooks: FolderSizeWalkHooks? = nil,
        onProgress: (Int64, Int) -> Void
    ) throws -> FolderSizeInfo {
        if cancelToken.isCancelled {
            throw FinderPlusError.operationCancelled
        }

        let rootPath = rootURL.path
        hooks?.onWalkEntered?(rootPath)
        defer {
            hooks?.onWalkExited?(rootPath)
        }

        // Strict `lstat` check on root URL: NEVER traverse root directory symlinks!
        var rootStat = Darwin.stat()
        let lstatRC = rootPath.withCString { Darwin.lstat($0, &rootStat) }
        if lstatRC != 0 {
            throw DarwinDirectoryScanner.mapErrno(Darwin.errno, for: rootURL)
        }
        let rootMode = rootStat.st_mode & S_IFMT
        if rootMode == S_IFLNK {
            return FolderSizeInfo(logicalBytes: 0, allocatedBytes: 0, fileCount: 0, directoryCount: 0)
        }
        if rootMode != S_IFDIR {
            return FolderSizeInfo(
                logicalBytes: Int64(rootStat.st_size),
                allocatedBytes: Int64(rootStat.st_blocks) * 512,
                fileCount: 1,
                directoryCount: 0
            )
        }

        // Open root FD with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` and verify via `fstat`
        if let injectedRootOpenErr = hooks?.onOpenDirectory?(rootPath, true) {
            throw DarwinDirectoryScanner.mapErrno(injectedRootOpenErr, for: rootURL)
        }
        var rootFD = rootPath.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        if rootFD < 0 {
            let err = Darwin.errno
            if err == ELOOP {
                return FolderSizeInfo(logicalBytes: 0, allocatedBytes: 0, fileCount: 0, directoryCount: 0)
            }
            throw DarwinDirectoryScanner.mapErrno(err, for: rootURL)
        }
        defer {
            if rootFD >= 0 {
                _ = Darwin.close(rootFD)
            }
        }

        var rootFstat = Darwin.stat()
        if Darwin.fstat(rootFD, &rootFstat) != 0 {
            throw DarwinDirectoryScanner.mapErrno(Darwin.errno, for: rootURL)
        }
        guard (rootFstat.st_mode & S_IFMT) == S_IFDIR else {
            return FolderSizeInfo(logicalBytes: 0, allocatedBytes: 0, fileCount: 0, directoryCount: 0)
        }

        var visitedDirectories: Set<VisitedDirectoryID> = []
        visitedDirectories.reserveCapacity(64)
        if rootFstat.st_ino != 0 {
            visitedDirectories.insert(VisitedDirectoryID(dev: rootFstat.st_dev, ino: rootFstat.st_ino))
        }

        let excludedMountPaths = childMountPointPaths(under: rootPath)

        var cmn: attrgroup_t = ATTR_CMN_RETURNED_ATTRS
        cmn |= attrgroup_t(ATTR_CMN_NAME)
        cmn |= attrgroup_t(ATTR_CMN_ERROR)
        cmn |= attrgroup_t(ATTR_CMN_OBJTYPE)

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = cmn
        attrList.fileattr = attrgroup_t(ATTR_FILE_TOTALSIZE) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        let pool = AlignedBufferPool.shared
        let buffer = pool.borrow()
        let bufferSize = pool.bufferSize
        defer {
            pool.recycle(buffer)
        }

        var totalLogicalBytes: Int64 = 0
        var totalAllocatedBytes: Int64 = 0
        var totalFiles = 0
        var totalDirectories = 0
        var skippedSubdirectoryCount = 0
        var nextProgressThreshold = progressReportFileInterval
        var lastProgressEmitNs: UInt64 = 0

        let throttledProgress: (Int64, Int) -> Void = { bytes, files in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastProgressEmitNs == 0 || nowNs &- lastProgressEmitNs >= minProgressReportIntervalNs {
                lastProgressEmitNs = nowNs
                onProgress(bytes, files)
            }
        }

        var frameStack: [DirectoryFrame] = []
        frameStack.reserveCapacity(32)
        defer {
            for frame in frameStack {
                _ = Darwin.close(frame.fd)
            }
        }

        // Scan root directory on its verified open FD first
        let rootChildNames = try scanSingleDirectoryForSizing(
            fd: rootFD,
            directoryPath: rootPath,
            isRoot: true,
            excludedDirectoryNames: excludedDirectoryNames,
            excludedMountPaths: excludedMountPaths,
            attrList: &attrList,
            buffer: buffer,
            bufferSize: bufferSize,
            cancelToken: cancelToken,
            hooks: hooks,
            totalLogicalBytes: &totalLogicalBytes,
            totalAllocatedBytes: &totalAllocatedBytes,
            totalFiles: &totalFiles,
            totalDirectories: &totalDirectories,
            skippedSubdirectoryCount: &skippedSubdirectoryCount,
            nextProgressThreshold: &nextProgressThreshold,
            onProgress: throttledProgress
        )

        if !rootChildNames.isEmpty {
            frameStack.append(DirectoryFrame(fd: rootFD, path: rootPath, pendingChildNames: rootChildNames))
            rootFD = -1 // Ownership transferred to `frameStack`
        }

        // Iterative DFS using verified parent directory FDs + `openat(..., O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`
        // + tail-call FD closing when a parent frame's last child is popped.
        while !frameStack.isEmpty {
            if cancelToken.isCancelled {
                throw FinderPlusError.operationCancelled
            }

            let topIdx = frameStack.count - 1
            let childName = frameStack[topIdx].pendingChildNames.removeLast()
            let parentFD = frameStack[topIdx].fd
            let parentPath = frameStack[topIdx].path
            let parentPrefix = parentPath.hasSuffix("/") ? parentPath : (parentPath + "/")
            let childPath = parentPrefix + childName

            let injectedOpenErr = hooks?.onOpenDirectory?(childPath, false)
            var childFD: Int32
            let openErr: Int32
            if let injectedOpenErr {
                childFD = -1
                openErr = injectedOpenErr
            } else {
                childFD = childName.withCString { cName in
                    Darwin.openat(parentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                openErr = childFD < 0 ? Darwin.errno : 0
            }

            // Close parent FD immediately once its final child has been opened (minimizes open FD count)
            if frameStack[topIdx].pendingChildNames.isEmpty {
                _ = Darwin.close(parentFD)
                frameStack.removeLast()
            }

            if childFD < 0 {
                if isSkippableSubdirectoryErrno(openErr) {
                    skippedSubdirectoryCount += 1
                    continue
                }
                throw DarwinDirectoryScanner.mapErrno(
                    openErr,
                    for: URL(fileURLWithPath: childPath, isDirectory: true)
                )
            }

            defer {
                if childFD >= 0 {
                    _ = Darwin.close(childFD)
                }
            }

            var childStat = Darwin.stat()
            if Darwin.fstat(childFD, &childStat) != 0 {
                let err = Darwin.errno
                if isSkippableSubdirectoryErrno(err) {
                    skippedSubdirectoryCount += 1
                    continue
                }
                throw DarwinDirectoryScanner.mapErrno(
                    err,
                    for: URL(fileURLWithPath: childPath, isDirectory: true)
                )
            }

            guard (childStat.st_mode & S_IFMT) == S_IFDIR else {
                skippedSubdirectoryCount += 1
                continue
            }

            if childStat.st_ino != 0 {
                let dirID = VisitedDirectoryID(dev: childStat.st_dev, ino: childStat.st_ino)
                if !visitedDirectories.insert(dirID).inserted {
                    // Already visited directory (cycle or bind/hardlink duplicate): skip safely
                    continue
                }
            }

            let grandChildNames = try scanSingleDirectoryForSizing(
                fd: childFD,
                directoryPath: childPath,
                isRoot: false,
                excludedDirectoryNames: excludedDirectoryNames,
                excludedMountPaths: excludedMountPaths,
                attrList: &attrList,
                buffer: buffer,
                bufferSize: bufferSize,
                cancelToken: cancelToken,
                hooks: hooks,
                totalLogicalBytes: &totalLogicalBytes,
                totalAllocatedBytes: &totalAllocatedBytes,
                totalFiles: &totalFiles,
                totalDirectories: &totalDirectories,
                skippedSubdirectoryCount: &skippedSubdirectoryCount,
                nextProgressThreshold: &nextProgressThreshold,
                onProgress: throttledProgress
            )

            if !grandChildNames.isEmpty {
                frameStack.append(DirectoryFrame(fd: childFD, path: childPath, pendingChildNames: grandChildNames))
                childFD = -1 // Ownership transferred to `frameStack`
            }
        }

        return FolderSizeInfo(
            logicalBytes: totalLogicalBytes,
            allocatedBytes: totalAllocatedBytes,
            fileCount: totalFiles,
            directoryCount: totalDirectories,
            isPartial: skippedSubdirectoryCount > 0,
            skippedSubdirectoryCount: skippedSubdirectoryCount
        )
    }

    static func isSkippableSubdirectoryErrno(_ err: Int32) -> Bool {
        switch err {
        case ENOENT, EACCES, EPERM, ENOTDIR, ELOOP, ETIMEDOUT, EIO, ENXIO, ENOTSUP, EOPNOTSUPP, ESTALE, ECANCELED, ENAMETOOLONG:
            return true
        default:
            return false
        }
    }

    /// Reads all packed `getattrlistbulk` records from an already-opened, verified directory FD,
    /// propagates root-level I/O failures while tolerating unreadable/disconnected descendant subdirectories
    /// (incrementing `skippedSubdirectoryCount`), and returns immediate child directory names.
    private static func scanSingleDirectoryForSizing(
        fd: Int32,
        directoryPath: String,
        isRoot: Bool,
        excludedDirectoryNames: Set<String>,
        excludedMountPaths: Set<String>,
        attrList: inout attrlist,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        cancelToken: WalkCancellationToken,
        hooks: FolderSizeWalkHooks?,
        totalLogicalBytes: inout Int64,
        totalAllocatedBytes: inout Int64,
        totalFiles: inout Int,
        totalDirectories: inout Int,
        skippedSubdirectoryCount: inout Int,
        nextProgressThreshold: inout Int,
        onProgress: (Int64, Int) -> Void
    ) throws -> [String] {
        let dirPrefix = directoryPath.hasSuffix("/") ? directoryPath : (directoryPath + "/")
        let options = UInt64(FSOPT_PACK_INVAL_ATTRS)
        var discoveredChildNames: [String] = []
        var iteration = 0

        while true {
            if cancelToken.isCancelled {
                throw FinderPlusError.operationCancelled
            }

            let count: Int32
            let bulkErr: Int32
            if let injectedBulkErr = hooks?.onBulkReadError?(directoryPath, isRoot, iteration) {
                count = -1
                bulkErr = injectedBulkErr
            } else {
                count = Darwin.getattrlistbulk(fd, &attrList, buffer, bufferSize, options)
                bulkErr = count < 0 ? Darwin.errno : 0
            }
            iteration += 1

            if count < 0 {
                if bulkErr == EINTR { continue }
                if !isRoot && isSkippableSubdirectoryErrno(bulkErr) {
                    // Record partial completeness so caller knows a descendant failed and LRU
                    // never caches this incomplete total as complete.
                    skippedSubdirectoryCount += 1
                    break
                }
                // Propagate root-level (or non-skippable) `getattrlistbulk < 0` errors;
                // URL is constructed lazily ONLY on this error branch.
                throw DarwinDirectoryScanner.mapErrno(
                    bulkErr,
                    for: URL(fileURLWithPath: directoryPath, isDirectory: true)
                )
            }
            if count == 0 {
                break
            }

            parseMinimalRecordsCore(
                buffer: UnsafeRawPointer(buffer),
                bufferByteLength: bufferSize,
                entryCount: Int(count),
                dirPrefix: dirPrefix,
                excludedDirectoryNames: excludedDirectoryNames,
                excludedMountPaths: excludedMountPaths,
                storeFullPath: false,
                discoveredSubdirs: &discoveredChildNames,
                totalLogicalBytes: &totalLogicalBytes,
                totalAllocatedBytes: &totalAllocatedBytes,
                totalFiles: &totalFiles,
                totalDirectories: &totalDirectories,
                nextProgressThreshold: &nextProgressThreshold,
                onProgress: onProgress
            )
        }

        return discoveredChildNames
    }

    // MARK: - Bounds-Hardened Minimal `getattrlistbulk` Record Parser

    static func parseMinimalRecordsFromBuffer(
        buffer: UnsafeRawPointer,
        bufferByteLength: Int,
        entryCount: Int,
        dirPrefix: String,
        excludedDirectoryNames: Set<String> = [],
        excludedMountPaths: Set<String> = [],
        discoveredSubdirs: inout [String],
        totalLogicalBytes: inout Int64,
        totalAllocatedBytes: inout Int64,
        totalFiles: inout Int,
        totalDirectories: inout Int,
        nextProgressThreshold: inout Int,
        onProgress: (Int64, Int) -> Void
    ) {
        parseMinimalRecordsCore(
            buffer: buffer,
            bufferByteLength: bufferByteLength,
            entryCount: entryCount,
            dirPrefix: dirPrefix,
            excludedDirectoryNames: excludedDirectoryNames,
            excludedMountPaths: excludedMountPaths,
            storeFullPath: true,
            discoveredSubdirs: &discoveredSubdirs,
            totalLogicalBytes: &totalLogicalBytes,
            totalAllocatedBytes: &totalAllocatedBytes,
            totalFiles: &totalFiles,
            totalDirectories: &totalDirectories,
            nextProgressThreshold: &nextProgressThreshold,
            onProgress: onProgress
        )
    }

    private static func parseMinimalRecordsCore(
        buffer: UnsafeRawPointer,
        bufferByteLength: Int,
        entryCount: Int,
        dirPrefix: String,
        excludedDirectoryNames: Set<String>,
        excludedMountPaths: Set<String>,
        storeFullPath: Bool,
        discoveredSubdirs: inout [String],
        totalLogicalBytes: inout Int64,
        totalAllocatedBytes: inout Int64,
        totalFiles: inout Int,
        totalDirectories: inout Int,
        nextProgressThreshold: inout Int,
        onProgress: (Int64, Int) -> Void
    ) {
        guard entryCount > 0, bufferByteLength >= 4 else { return }

        let returnedErrorBit = attrgroup_t(ATTR_CMN_ERROR)
        let returnedTotalBit = attrgroup_t(ATTR_FILE_TOTALSIZE)
        let returnedAllocBit = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        let attrSetSize = MemoryLayout<attribute_set_t>.size // 20B
        let attrRefSize = MemoryLayout<attrreference_t>.size // 8B

        var offset = 0
        for _ in 0..<entryCount {
            let remaining = bufferByteLength - offset
            guard remaining >= 4 else { break }

            let rawRecLen = buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            guard rawRecLen >= 4, Int(rawRecLen) <= remaining else { break }

            let recLen = Int(rawRecLen)
            let recEnd = offset + recLen
            defer { offset = recEnd }

            // Minimal layout: length(4) + returned(20) + error(4) + nameRef(8 @ +28) + objType(4 @ +36) = 40B
            var cursor = offset + 4
            guard cursor + attrSetSize <= recEnd else { continue }
            let returned = buffer.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
            cursor += attrSetSize

            guard cursor + 4 <= recEnd else { continue }
            let entryErr = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += 4

            if (returned.commonattr & returnedErrorBit) != 0 && entryErr != 0 {
                continue
            }

            guard cursor + attrRefSize <= recEnd else { continue }
            let nameRefOffset = cursor
            let nameRef = buffer.loadUnaligned(fromByteOffset: nameRefOffset, as: attrreference_t.self)
            cursor += attrRefSize

            let dataOffset = Int(nameRef.attr_dataoffset)
            let nameByteLimit = Int(nameRef.attr_length)
            guard dataOffset >= attrRefSize,
                  nameByteLimit >= 1,
                  dataOffset <= recEnd - nameRefOffset else {
                continue
            }
            let nameDataOffset = nameRefOffset + dataOffset
            guard nameDataOffset >= cursor + 4,
                  nameByteLimit <= recEnd - nameDataOffset else {
                continue
            }

            let nameBytesPtr = buffer.advanced(by: nameDataOffset).assumingMemoryBound(to: UInt8.self)
            guard let nulPos = UnsafeBufferPointer(start: nameBytesPtr, count: nameByteLimit).firstIndex(of: 0),
                  nulPos > 0 else {
                continue
            }

            if nameBytesPtr[0] == 0x2E {
                if nulPos == 1 || (nulPos == 2 && nameBytesPtr[1] == 0x2E) {
                    continue
                }
            }

            guard cursor + 4 <= recEnd else { continue }
            let objType = buffer.loadUnaligned(fromByteOffset: cursor, as: fsobj_type_t.self)
            cursor += 4

            if objType == VDIR.rawValue {
                let childName = String(
                    decoding: UnsafeBufferPointer(start: nameBytesPtr, count: nulPos),
                    as: UTF8.self
                )
                if !excludedDirectoryNames.isEmpty && excludedDirectoryNames.contains(childName) {
                    continue
                }
                if !excludedMountPaths.isEmpty {
                    let childPath = dirPrefix + childName
                    if excludedMountPaths.contains(childPath) {
                        continue
                    }
                    totalDirectories += 1
                    discoveredSubdirs.append(storeFullPath ? childPath : childName)
                } else {
                    totalDirectories += 1
                    discoveredSubdirs.append(storeFullPath ? (dirPrefix + childName) : childName)
                }
            } else if objType == VLNK.rawValue {
                // NEVER follow symlinks (`VLNK`) or include symlink target sizes!
                continue
            } else {
                var fileLogical: Int64 = 0
                var fileAlloc: Int64 = 0
                if cursor + 16 <= nameDataOffset && cursor + 16 <= recEnd {
                    if (returned.fileattr & returnedTotalBit) != 0 {
                        fileLogical = buffer.loadUnaligned(fromByteOffset: cursor, as: Int64.self)
                    }
                    if (returned.fileattr & returnedAllocBit) != 0 {
                        fileAlloc = buffer.loadUnaligned(fromByteOffset: cursor + 8, as: Int64.self)
                    } else {
                        fileAlloc = fileLogical
                    }
                }
                totalLogicalBytes += fileLogical
                totalAllocatedBytes += fileAlloc
                totalFiles += 1

                if totalFiles >= nextProgressThreshold {
                    nextProgressThreshold += progressReportFileInterval
                    onProgress(totalLogicalBytes, totalFiles)
                }
            }
        }
    }
}
