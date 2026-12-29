import Darwin
import Foundation
import FinderPlusCore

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
/// in-flight task deduplication, cooperative cancellation, and proportional sibling streaming.
public actor DarwinFolderSizeService: FolderSizeServiceProtocol {
    public static let defaultMaxCacheEntries = 4_096
    private static let progressReportFileInterval = 4_096

    private struct CacheEntry {
        var info: FolderSizeInfo
        var lastAccessTick: UInt64
    }

    private struct InFlightJob {
        let id: UUID
        let task: Task<FolderSizeInfo, Error>
        var progressListeners: [UUID: @Sendable (Int64, Int) -> Void]
    }

    private let maxCacheEntries: Int
    private let limiter: WalkConcurrencyLimiter
    private var cache: [URL: CacheEntry] = [:]
    private var accessCounter: UInt64 = 0
    private var inFlight: [URL: InFlightJob] = [:]

    public init(
        maxCacheEntries: Int = DarwinFolderSizeService.defaultMaxCacheEntries,
        maxConcurrentWalks: Int = 6
    ) {
        self.maxCacheEntries = max(16, maxCacheEntries)
        self.limiter = WalkConcurrencyLimiter(maxConcurrent: maxConcurrentWalks)
    }

    public func calculateFolderSize(at url: URL, forceRefresh: Bool) async throws -> FolderSizeInfo {
        try await calculateInternal(at: url, forceRefresh: forceRefresh, progressHandler: nil)
    }

    public func cachedSize(for url: URL) async -> FolderSizeState {
        let key = normalizeKey(url)
        guard var entry = cache[key] else {
            if inFlight[key] != nil {
                return .calculating(partialBytes: 0, fileCount: 0)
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

        // Cancel any matching in-flight job on this URL or its ancestors/descendants
        for (flightURL, job) in inFlight {
            if isRelatedPath(flightURL.path, targetPath: keyPath, targetPrefix: keyPrefix) {
                job.task.cancel()
                inFlight.removeValue(forKey: flightURL)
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
                job.task.cancel()
            }
        }
    }

    nonisolated public func streamFolderSizes(
        for directoryURLs: [URL],
        maxSiblingHint: Int64
    ) -> AsyncStream<(URL, FolderSizeState)> {
        AsyncStream { continuation in
            let producerTask = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                await self.runStreamingBatch(
                    directoryURLs: directoryURLs,
                    maxSiblingHint: maxSiblingHint,
                    continuation: continuation
                )
            }

            continuation.onTermination = { @Sendable [weak self] termination in
                producerTask.cancel()
                if case .cancelled = termination, let self {
                    Task {
                        await self.cancelCalculations(for: directoryURLs)
                    }
                }
            }
        }
    }

    // MARK: - Internal Streaming Coordinator

    private func runStreamingBatch(
        directoryURLs: [URL],
        maxSiblingHint: Int64,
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

        // First pass: check cache for immediate hits so initial `runningMaxBytes` incorporates all cached siblings
        var initialHits: [(URL, FolderSizeInfo)] = []
        for rawURL in directoryURLs {
            let key = normalizeKey(rawURL)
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

        // Emit immediate cached `.ready` states and `.calculating` placeholders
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
            continuation.yield((rawURL, .calculating(partialBytes: 0, fileCount: 0)))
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

                    // Re-normalize previously emitted siblings whenever a larger sibling raises `runningMaxBytes`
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

    // MARK: - Deduplicated Calculation + LRU Management

    private func calculateInternal(
        at url: URL,
        forceRefresh: Bool,
        progressHandler: (@Sendable (Int64, Int) -> Void)?
    ) async throws -> FolderSizeInfo {
        let key = normalizeKey(url)

        if !forceRefresh, var hit = cache[key] {
            accessCounter &+= 1
            hit.lastAccessTick = accessCounter
            cache[key] = hit
            return hit.info
        }

        let listenerID = UUID()
        if !forceRefresh, var existing = inFlight[key] {
            if let progressHandler {
                existing.progressListeners[listenerID] = progressHandler
                inFlight[key] = existing
            }
            let existingID = existing.id
            let existingTask = existing.task
            defer {
                removeProgressListener(key: key, jobID: existingID, listenerID: listenerID)
            }
            return try await withTaskCancellationHandler {
                try await existingTask.value
            } onCancel: {
                Task { await self.handleCallerCancelled(key: key, jobID: existingID, listenerID: listenerID) }
            }
        }

        if forceRefresh, let oldJob = inFlight.removeValue(forKey: key) {
            oldJob.task.cancel()
        }

        let jobID = UUID()
        var listeners: [UUID: @Sendable (Int64, Int) -> Void] = [:]
        if let progressHandler {
            listeners[listenerID] = progressHandler
        }

        let limiter = self.limiter
        let task = Task.detached(priority: .utility) { [weak self] () throws -> FolderSizeInfo in
            await limiter.acquire()
            defer {
                Task { await limiter.release() }
            }
            return try Self.walkFolderSizeSync(at: key) { partialBytes, files in
                guard let self else { return }
                Task {
                    await self.broadcastProgress(key: key, jobID: jobID, partialBytes: partialBytes, fileCount: files)
                }
            }
        }

        inFlight[key] = InFlightJob(id: jobID, task: task, progressListeners: listeners)

        do {
            let info = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            finishJobSuccess(key: key, jobID: jobID, info: info)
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
        guard let job = inFlight[key], job.id == jobID else { return }
        for callback in job.progressListeners.values {
            callback(partialBytes, fileCount)
        }
    }

    private func removeProgressListener(key: URL, jobID: UUID, listenerID: UUID) {
        guard var job = inFlight[key], job.id == jobID else { return }
        job.progressListeners.removeValue(forKey: listenerID)
        inFlight[key] = job
    }

    private func handleCallerCancelled(key: URL, jobID: UUID, listenerID: UUID) {
        guard var job = inFlight[key], job.id == jobID else { return }
        job.progressListeners.removeValue(forKey: listenerID)
        if job.progressListeners.isEmpty {
            job.task.cancel()
            inFlight.removeValue(forKey: key)
        } else {
            inFlight[key] = job
        }
    }

    private func finishJobSuccess(key: URL, jobID: UUID, info: FolderSizeInfo) {
        if let job = inFlight[key], job.id == jobID {
            inFlight.removeValue(forKey: key)
        }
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

    // MARK: - Minimal `getattrlistbulk` Iterative Tree Walker (Max 1 FD Open at Any Instant!)

    private static func walkFolderSizeSync(
        at rootURL: URL,
        onProgress: (Int64, Int) -> Void
    ) throws -> FolderSizeInfo {
        if Task.isCancelled {
            throw FinderPlusError.operationCancelled
        }

        let rootPath = rootURL.path

        // Validate root directory upfront (and ensure root itself is a directory, not a symlink/file)
        var rootStat = Darwin.stat()
        let lstatRC = rootPath.withCString { Darwin.lstat($0, &rootStat) }
        if lstatRC != 0 {
            throw DarwinDirectoryScanner.mapErrno(Darwin.errno, for: rootURL)
        }
        let rootMode = rootStat.st_mode & S_IFMT
        if rootMode == S_IFLNK {
            // Never traverse symlinks; if root itself is a symlink to a dir, resolve only root or return 0
            var targetStat = Darwin.stat()
            let targetStatRC = rootPath.withCString { fstatat(AT_FDCWD, $0, &targetStat, 0) }
            if targetStatRC != 0 || (targetStat.st_mode & S_IFMT) != S_IFDIR {
                return FolderSizeInfo(logicalBytes: 0, allocatedBytes: 0, fileCount: 0, directoryCount: 0)
            }
        } else if rootMode != S_IFDIR {
            return FolderSizeInfo(
                logicalBytes: Int64(rootStat.st_size),
                allocatedBytes: Int64(rootStat.st_blocks) * 512,
                fileCount: 1,
                directoryCount: 0
            )
        }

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

        let options = UInt64(FSOPT_PACK_INVAL_ATTRS)
        let returnedErrorBit = attrgroup_t(ATTR_CMN_ERROR)
        let returnedTotalBit = attrgroup_t(ATTR_FILE_TOTALSIZE)
        let returnedAllocBit = attrgroup_t(ATTR_FILE_ALLOCSIZE)

        var totalLogicalBytes: Int64 = 0
        var totalAllocatedBytes: Int64 = 0
        var totalFiles = 0
        var totalDirectories = 0
        var nextProgressThreshold = progressReportFileInterval

        var stack: [String] = [rootPath]
        stack.reserveCapacity(64)
        var isRootIteration = true

        while let currentDir = stack.popLast() {
            if Task.isCancelled {
                throw FinderPlusError.operationCancelled
            }

            let fd = currentDir.withCString { cPath in
                Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            }
            if fd < 0 {
                let err = Darwin.errno
                if isRootIteration {
                    throw DarwinDirectoryScanner.mapErrno(err, for: rootURL)
                }
                // Skip unreadable nested subdirectories gracefully
                continue
            }
            isRootIteration = false

            let dirPrefix = currentDir.hasSuffix("/") ? currentDir : (currentDir + "/")
            var discoveredSubdirs: [String] = []

            // Read entire directory and close `fd` BEFORE pushing subdirectories so only 1 FD is open!
            while true {
                if Task.isCancelled {
                    _ = Darwin.close(fd)
                    throw FinderPlusError.operationCancelled
                }

                let count = Darwin.getattrlistbulk(fd, &attrList, buffer, bufferSize, options)
                if count < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if count == 0 {
                    break
                }

                var offset = 0
                for _ in 0..<Int(count) {
                    let recLen = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard recLen >= 40, offset + recLen <= bufferSize else {
                        break
                    }
                    let recEnd = offset + recLen
                    defer { offset = recEnd }

                    // Minimal record layout:
                    // length (4B) + returned (20B) + error (4B) + nameRef (8B @ +28) + objType (4B @ +36) = 40B
                    let returned = buffer.loadUnaligned(fromByteOffset: offset + 4, as: attribute_set_t.self)
                    let entryErr = buffer.loadUnaligned(fromByteOffset: offset + 24, as: UInt32.self)
                    if (returned.commonattr & returnedErrorBit) != 0 && entryErr != 0 {
                        continue
                    }

                    let nameRefOffset = offset + 28
                    let nameRef = buffer.loadUnaligned(fromByteOffset: nameRefOffset, as: attrreference_t.self)
                    let nameDataOffset = nameRefOffset + Int(nameRef.attr_dataoffset)
                    guard nameDataOffset >= offset + 40, nameDataOffset < recEnd else {
                        continue
                    }

                    let namePtr = buffer.advanced(by: nameDataOffset).assumingMemoryBound(to: CChar.self)
                    let c0 = UInt8(bitPattern: namePtr[0])
                    if c0 == 0 { continue }
                    if c0 == 0x2E {
                        let c1 = UInt8(bitPattern: namePtr[1])
                        if c1 == 0 || (c1 == 0x2E && namePtr[2] == 0) {
                            continue
                        }
                    }

                    let objType = buffer.loadUnaligned(fromByteOffset: offset + 36, as: fsobj_type_t.self)
                    if objType == VDIR.rawValue {
                        totalDirectories += 1
                        let childName = String(cString: namePtr)
                        discoveredSubdirs.append(dirPrefix + childName)
                    } else if objType == VLNK.rawValue {
                        // NEVER follow symlinks (`VLNK`) or include symlink target sizes!
                        continue
                    } else {
                        var fileLogical: Int64 = 0
                        var fileAlloc: Int64 = 0
                        if offset + 56 <= nameDataOffset {
                            if (returned.fileattr & returnedTotalBit) != 0 {
                                fileLogical = buffer.loadUnaligned(fromByteOffset: offset + 40, as: Int64.self)
                            }
                            if (returned.fileattr & returnedAllocBit) != 0 {
                                fileAlloc = buffer.loadUnaligned(fromByteOffset: offset + 48, as: Int64.self)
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

            _ = Darwin.close(fd)

            if !discoveredSubdirs.isEmpty {
                stack.append(contentsOf: discoveredSubdirs)
            }
        }

        return FolderSizeInfo(
            logicalBytes: totalLogicalBytes,
            allocatedBytes: totalAllocatedBytes,
            fileCount: totalFiles,
            directoryCount: totalDirectories
        )
    }
}
