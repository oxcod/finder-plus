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

// MARK: - Bounded Async Concurrency Gate

/// Lightweight actor semaphore capping concurrent recursive disk walks so file descriptors are never exhausted.
private actor WalkConcurrencyLimiter {
    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}

// MARK: - DarwinFolderSizeService

/// Actor-backed recursive `getattrlistbulk` folder sizer with a 4,096-entry LRU cache,
/// per-subscriber reference-counted in-flight deduplication, invalidation generation tokens,
/// strict root & nested symlink non-traversal, and proportional sibling streaming.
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
        let cancelToken: WalkCancellationToken
        let task: Task<FolderSizeInfo, Error>
        var subscribers: Set<UUID>
        var progressListeners: [UUID: @Sendable (Int64, Int) -> Void]
        var lastPartialBytes: Int64 = 0
        var lastFileCount: Int = 0
    }

    private let maxCacheEntries: Int
    private let limiter: WalkConcurrencyLimiter
    private var cache: [URL: CacheEntry] = [:]
    private var accessCounter: UInt64 = 0
    private var inFlight: [URL: InFlightJob] = [:]
    private var excludedDirectoryNames: Set<String>

    private var currentGeneration: UInt64 = 0
    private var invalidationHistory: [InvalidationStamp] = []

    public init(
        maxCacheEntries: Int = DarwinFolderSizeService.defaultMaxCacheEntries,
        maxConcurrentWalks: Int = 6,
        excludedDirectoryNames: Set<String> = Set(AppSettings.defaultExcludedDirectoryNames)
    ) {
        self.maxCacheEntries = max(16, maxCacheEntries)
        self.limiter = WalkConcurrencyLimiter(maxConcurrent: maxConcurrentWalks)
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

        await withTaskGroup(of: BatchEvent.self) { group in
            for rawURL in pendingURLs {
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

            for await event in group {
                if Task.isCancelled { break }
                switch event {
                case .completed(let rawURL, .success(let info)):
                    let maxIncreased = info.logicalBytes > runningMaxBytes
                    if maxIncreased {
                        runningMaxBytes = info.logicalBytes
                    }
                    let effectiveMax = max(runningMaxBytes, info.logicalBytes)
                    let newState = FolderSizeState.ready(from: info, maxSiblingBytes: effectiveMax)
                    if case .ready(_, _, _, _, let prop) = newState {
                        emittedProportions[rawURL] = prop
                    }
                    continuation.yield((rawURL, newState))

                    if maxIncreased {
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
                    completedInfos.append((rawURL, info))

                case .completed(let rawURL, .failure(let error)):
                    if error is CancellationError || (error as? FinderPlusError) == .operationCancelled {
                        continue
                    }
                    continuation.yield((rawURL, .failed(error.localizedDescription)))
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

        if !forceRefresh, var existing = inFlight[key] {
            existing.subscribers.insert(subscriberID)
            if let progressHandler {
                existing.progressListeners[subscriberID] = progressHandler
            }
            let existingID = existing.id
            let existingTask = existing.task
            inFlight[key] = existing

            defer {
                detachSubscriberOnCompletion(key: key, jobID: existingID, subscriberID: subscriberID)
            }
            return try await withTaskCancellationHandler {
                try await existingTask.value
            } onCancel: {
                Task {
                    await self.handleSubscriberCancelled(
                        key: key,
                        jobID: existingID,
                        subscriberID: subscriberID
                    )
                }
            }
        }

        if forceRefresh, let oldJob = inFlight.removeValue(forKey: key) {
            oldJob.cancelToken.cancel()
            oldJob.task.cancel()
        }

        let jobID = UUID()
        let startGen = currentGeneration
        let cancelToken = WalkCancellationToken()
        // When `forceRefresh == true` AND the root URL itself is in `excludedDirectoryNames`
        // (explicit user Get Info on `node_modules`), walk that root without self-exclusion.
        let walkExclusions: Set<String> = (forceRefresh && rootIsExcluded) ? [] : excludedDirectoryNames
        let shouldCacheResult = !(forceRefresh && rootIsExcluded)
        var listeners: [UUID: @Sendable (Int64, Int) -> Void] = [:]
        if let progressHandler {
            listeners[subscriberID] = progressHandler
        }

        let limiter = self.limiter
        let task = Task<FolderSizeInfo, Error> { [weak self] in
            await limiter.acquire()
            defer {
                Task { await limiter.release() }
            }
            return try await withCheckedThrowingContinuation { continuation in
                Self.walkQueue.async { [weak self] in
                    do {
                        let result = try Self.walkFolderSizeSync(
                            at: key,
                            excludedDirectoryNames: walkExclusions,
                            cancelToken: cancelToken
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
            cancelToken: cancelToken,
            task: task,
            subscribers: [subscriberID],
            progressListeners: listeners
        )

        do {
            let info = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task {
                    await self.handleSubscriberCancelled(
                        key: key,
                        jobID: jobID,
                        subscriberID: subscriberID
                    )
                }
            }
            finishJobSuccess(
                key: key,
                jobID: jobID,
                startGeneration: startGen,
                info: info,
                shouldCache: shouldCacheResult
            )
            return info
        } catch {
            finishJobFailure(key: key, jobID: jobID)
            if error is CancellationError {
                throw FinderPlusError.operationCancelled
            }
            throw error
        }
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
        guard var job = inFlight[key], job.id == jobID else { return }
        job.subscribers.remove(subscriberID)
        job.progressListeners.removeValue(forKey: subscriberID)
        inFlight[key] = job
    }

    private func handleSubscriberCancelled(key: URL, jobID: UUID, subscriberID: UUID) {
        guard var job = inFlight[key], job.id == jobID else { return }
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
        guard shouldCache else { return }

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

    /// Returns all currently mounted filesystem paths that are strict descendants of `rootPath`,
    /// preventing recursive folder walks from crossing volume boundaries (such as `/System/Volumes/Data`,
    /// `/System/Volumes/VM`, `/Volumes/*`, `/dev`, or autofs/network mounts).
    static func childMountPointPaths(under rootPath: String) -> Set<String> {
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

        let count = Darwin.getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }

        let capacity = Int(count) + 8
        var stats = Array(repeating: statfs(), count: capacity)
        let byteSize = Int32(capacity * MemoryLayout<statfs>.stride)
        let fetched = stats.withUnsafeMutableBufferPointer { buf -> Int32 in
            Darwin.getfsstat(buf.baseAddress, byteSize, MNT_NOWAIT)
        }
        guard fetched > 0 else { return [] }

        var excluded: Set<String> = []
        for idx in 0..<Int(fetched) {
            let mntPath: String = withUnsafePointer(to: stats[idx].f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                    normalizeMountPath(String(cString: cStr))
                }
            }
            if mntPath != normalizedRoot && mntPath.hasPrefix(rootPrefix) {
                excluded.insert(mntPath)
            }
            if canonicalRoot != normalizedRoot,
               mntPath != canonicalRoot,
               mntPath.hasPrefix(canonicalPrefix) {
                let rel = String(mntPath.dropFirst(canonicalPrefix.count))
                excluded.insert(rootPrefix + rel)
            }
        }
        return excluded
    }

    private static func normalizeMountPath(_ raw: String) -> String {
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        var trimmed = raw
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    // MARK: - Minimal `getattrlistbulk` Iterative Tree Walker (Max 1 FD Open at Any Instant!)

    private static func walkFolderSizeSync(
        at rootURL: URL,
        excludedDirectoryNames: Set<String> = [],
        cancelToken: WalkCancellationToken,
        onProgress: (Int64, Int) -> Void
    ) throws -> FolderSizeInfo {
        if cancelToken.isCancelled {
            throw FinderPlusError.operationCancelled
        }

        let rootPath = rootURL.path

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
        var nextProgressThreshold = progressReportFileInterval
        var lastProgressEmitNs: UInt64 = 0

        let throttledProgress: (Int64, Int) -> Void = { bytes, files in
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastProgressEmitNs == 0 || nowNs &- lastProgressEmitNs >= minProgressReportIntervalNs {
                lastProgressEmitNs = nowNs
                onProgress(bytes, files)
            }
        }

        var stack: [String] = [rootPath]
        stack.reserveCapacity(64)
        var isRootIteration = true

        while let currentDir = stack.popLast() {
            if cancelToken.isCancelled {
                throw FinderPlusError.operationCancelled
            }

            let isRoot = isRootIteration
            isRootIteration = false

            // Scoped single-directory scan guarantees `defer { Darwin.close(fd) }` runs before descending!
            let subdirs = try scanSingleDirectoryForSizing(
                directoryPath: currentDir,
                isRoot: isRoot,
                excludedDirectoryNames: excludedDirectoryNames,
                excludedMountPaths: excludedMountPaths,
                attrList: &attrList,
                buffer: buffer,
                bufferSize: bufferSize,
                cancelToken: cancelToken,
                totalLogicalBytes: &totalLogicalBytes,
                totalAllocatedBytes: &totalAllocatedBytes,
                totalFiles: &totalFiles,
                totalDirectories: &totalDirectories,
                nextProgressThreshold: &nextProgressThreshold,
                onProgress: throttledProgress
            )

            if !subdirs.isEmpty {
                stack.append(contentsOf: subdirs)
            }
        }

        return FolderSizeInfo(
            logicalBytes: totalLogicalBytes,
            allocatedBytes: totalAllocatedBytes,
            fileCount: totalFiles,
            directoryCount: totalDirectories
        )
    }

    /// Opens a single directory FD with `defer { Darwin.close(fd) }`, reads all packed records,
    /// propagates any non-`EINTR` `getattrlistbulk < 0` I/O failure, and returns immediate child directories.
    private static func scanSingleDirectoryForSizing(
        directoryPath: String,
        isRoot: Bool,
        excludedDirectoryNames: Set<String>,
        excludedMountPaths: Set<String>,
        attrList: inout attrlist,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int,
        cancelToken: WalkCancellationToken,
        totalLogicalBytes: inout Int64,
        totalAllocatedBytes: inout Int64,
        totalFiles: inout Int,
        totalDirectories: inout Int,
        nextProgressThreshold: inout Int,
        onProgress: (Int64, Int) -> Void
    ) throws -> [String] {
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let fd = directoryPath.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        if fd < 0 {
            let err = Darwin.errno
            if isRoot {
                throw DarwinDirectoryScanner.mapErrno(err, for: dirURL)
            }
            // If a child directory vanished mid-scan (`ENOENT`), skip it; propagate real I/O errors
            if err == ENOENT || err == EACCES || err == EPERM {
                return []
            }
            throw DarwinDirectoryScanner.mapErrno(err, for: dirURL)
        }
        defer {
            _ = Darwin.close(fd)
        }

        let dirPrefix = directoryPath.hasSuffix("/") ? directoryPath : (directoryPath + "/")
        let options = UInt64(FSOPT_PACK_INVAL_ATTRS)
        var discoveredSubdirs: [String] = []

        while true {
            if cancelToken.isCancelled {
                throw FinderPlusError.operationCancelled
            }

            let count = Darwin.getattrlistbulk(fd, &attrList, buffer, bufferSize, options)
            if count < 0 {
                let err = Darwin.errno
                if err == EINTR { continue }
                // Propagate non-EINTR `getattrlistbulk < 0` errors so partial totals are NEVER cached as `.ready`!
                throw DarwinDirectoryScanner.mapErrno(err, for: dirURL)
            }
            if count == 0 {
                break
            }

            parseMinimalRecordsFromBuffer(
                buffer: UnsafeRawPointer(buffer),
                bufferByteLength: bufferSize,
                entryCount: Int(count),
                dirPrefix: dirPrefix,
                excludedDirectoryNames: excludedDirectoryNames,
                excludedMountPaths: excludedMountPaths,
                discoveredSubdirs: &discoveredSubdirs,
                totalLogicalBytes: &totalLogicalBytes,
                totalAllocatedBytes: &totalAllocatedBytes,
                totalFiles: &totalFiles,
                totalDirectories: &totalDirectories,
                nextProgressThreshold: &nextProgressThreshold,
                onProgress: onProgress
            )
        }

        return discoveredSubdirs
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
                let childPath = dirPrefix + childName
                if !excludedMountPaths.isEmpty && excludedMountPaths.contains(childPath) {
                    continue
                }
                totalDirectories += 1
                discoveredSubdirs.append(childPath)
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
