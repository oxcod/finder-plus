import Darwin
import Dispatch
import Foundation
import Synchronization
import FinderPlusCore

// MARK: - Cancellable Subprocess Handle

private final class SubprocessHandle: Sendable {
    private struct State: @unchecked Sendable {
        var process: Process?
        var isCancelled: Bool = false
    }

    private let state = Mutex(State())

    var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    func attach(_ process: Process) -> Bool {
        let alreadyCancelled = state.withLock { current -> Bool in
            if current.isCancelled {
                return true
            }
            current.process = process
            return false
        }
        if alreadyCancelled, process.isRunning {
            process.terminate()
        }
        return !alreadyCancelled
    }

    func cancel() {
        let proc = state.withLock { current -> Process? in
            current.isCancelled = true
            let p = current.process
            current.process = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

// MARK: - GitStatusService

/// Non-blocking Git repository status service with fast upward `.git` filesystem probing
/// (zero process spawns outside git repos), incremental bounded `--porcelain=v2 -b -z` parsing,
/// ancestor dirty-folder badge propagation, scoped generation-guarded LRU/TTL caching,
/// coalesced in-flight deduplication across retries, and zero cooperative-pool blocking.
public actor GitStatusService: GitStatusServiceProtocol {
    public static let defaultMaxCachedRepos = 64
    public static let defaultMaxOutputBytes = 16 * 1_024 * 1_024
    public static let defaultMaxFileStatusEntries = 50_000
    private static let maxSingleRecordBytes = 64 * 1_024

    private static let subprocessQueue = DispatchQueue(
        label: "com.finderplus.engine.git-subprocess",
        qos: .utility,
        attributes: .concurrent
    )

    private struct CacheEntry {
        let status: GitRepositoryStatus
        let fetchedAt: Date
        let generation: UInt64
        var lastAccessTick: UInt64
    }

    private struct InFlightEntry {
        let id: UUID
        let generation: UInt64
        let handle: SubprocessHandle
        let task: Task<GitRepositoryStatus?, Never>
    }

    public let gitExecutableURL: URL
    public let cacheTTLSeconds: TimeInterval
    public let maxCachedRepos: Int
    public let maxOutputBytes: Int
    public let maxFileStatusEntries: Int

    private var cache: [URL: CacheEntry] = [:]
    private var inFlight: [URL: InFlightEntry] = [:]
    private var repoGenerations: [URL: UInt64] = [:]
    private var accessCounter: UInt64 = 0

    // Internal instrumentation for deterministic concurrency & cache regression tests
    var subprocessLaunchCountForTesting: Int = 0
    var cachedRepoCountForTesting: Int { cache.count }

    public init(
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        cacheTTLSeconds: TimeInterval = 2.0,
        maxCachedRepos: Int = GitStatusService.defaultMaxCachedRepos,
        maxOutputBytes: Int = GitStatusService.defaultMaxOutputBytes,
        maxFileStatusEntries: Int = GitStatusService.defaultMaxFileStatusEntries
    ) {
        self.gitExecutableURL = gitExecutableURL
        self.cacheTTLSeconds = max(0, cacheTTLSeconds)
        self.maxCachedRepos = max(1, maxCachedRepos)
        self.maxOutputBytes = max(4_096, maxOutputBytes)
        self.maxFileStatusEntries = max(64, maxFileStatusEntries)
    }

    nonisolated public func repositoryRoot(for directory: URL) async -> URL? {
        Self.probeRepositoryRootSync(for: directory)
    }

    public func statusSummary(for directory: URL) async -> GitRepositoryStatus? {
        guard let rootURL = Self.probeRepositoryRootSync(for: directory) else {
            return nil
        }

        let canonicalKey = rootURL.resolvingSymlinksInPath().standardizedFileURL

        for _ in 0..<3 {
            if Task.isCancelled { return nil }

            let currentGen = effectiveGeneration(for: canonicalKey)
            let now = Date()

            if var cached = cache[canonicalKey],
               cached.generation == currentGen,
               now.timeIntervalSince(cached.fetchedAt) <= cacheTTLSeconds {
                accessCounter &+= 1
                cached.lastAccessTick = accessCounter
                cache[canonicalKey] = cached
                return Self.rebaseIfNeeded(cached.status, requestedRoot: rootURL)
            }

            if let existing = inFlight[canonicalKey], existing.generation == currentGen {
                let result = await existing.task.value
                if Task.isCancelled { return nil }
                if effectiveGeneration(for: canonicalKey) == existing.generation {
                    return result.map { Self.rebaseIfNeeded($0, requestedRoot: rootURL) }
                }
                // Generation changed while awaiting: re-enter loop so all woken waiters coalesce
                // onto a single fresh cache hit or a single new `inFlight` job.
                continue
            }

            let startGen = effectiveGeneration(for: canonicalKey)
            let jobID = UUID()
            let handle = SubprocessHandle()
            let gitURL = self.gitExecutableURL
            let outputByteLimit = self.maxOutputBytes
            let entryLimit = self.maxFileStatusEntries
            subprocessLaunchCountForTesting += 1

            let task = Task<GitRepositoryStatus?, Never> {
                await Self.runGitStatusOffCooperativePool(
                    gitExecutableURL: gitURL,
                    repoRootURL: rootURL,
                    maxOutputBytes: outputByteLimit,
                    maxFileStatusEntries: entryLimit,
                    handle: handle
                )
            }

            inFlight[canonicalKey] = InFlightEntry(
                id: jobID,
                generation: startGen,
                handle: handle,
                task: task
            )

            let computed = await task.value

            if let active = inFlight[canonicalKey], active.id == jobID {
                inFlight.removeValue(forKey: canonicalKey)
            }

            if Task.isCancelled { return nil }

            if effectiveGeneration(for: canonicalKey) != startGen {
                // Generation changed mid-flight; loop around to re-check cache/inFlight
                // and ensure any retry is properly registered in `inFlight`.
                continue
            }

            if let computed {
                storeCacheEntry(key: canonicalKey, status: computed, generation: startGen)
                return Self.rebaseIfNeeded(computed, requestedRoot: rootURL)
            }
            return nil
        }

        return nil
    }

    public func invalidate(for directory: URL) async {
        if let rootURL = Self.probeRepositoryRootSync(for: directory) {
            let canonicalKey = rootURL.resolvingSymlinksInPath().standardizedFileURL
            bumpGeneration(for: canonicalKey)
            cache.removeValue(forKey: canonicalKey)
            cache.removeValue(forKey: rootURL.standardizedFileURL)
            if let running = inFlight.removeValue(forKey: canonicalKey) {
                running.handle.cancel()
                running.task.cancel()
            }
            return
        }

        // Non-git path: scope invalidation strictly to overlapping repository paths so unrelated
        // repositories never lose their cache or have active status runs cancelled.
        let targetPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPrefix = targetPath.hasSuffix("/") ? targetPath : (targetPath + "/")

        var affectedKeys = Set<URL>()
        for key in cache.keys where Self.pathsOverlap(key.path, targetPath: targetPath, targetPrefix: targetPrefix) {
            affectedKeys.insert(key)
        }
        for key in inFlight.keys where Self.pathsOverlap(key.path, targetPath: targetPath, targetPrefix: targetPrefix) {
            affectedKeys.insert(key)
        }
        for key in repoGenerations.keys where Self.pathsOverlap(key.path, targetPath: targetPath, targetPrefix: targetPrefix) {
            affectedKeys.insert(key)
        }

        for key in affectedKeys {
            bumpGeneration(for: key)
            cache.removeValue(forKey: key)
            if let running = inFlight.removeValue(forKey: key) {
                running.handle.cancel()
                running.task.cancel()
            }
        }
    }

    func generationForTesting(for repoRoot: URL) -> UInt64 {
        effectiveGeneration(for: repoRoot.resolvingSymlinksInPath().standardizedFileURL)
    }

    private func effectiveGeneration(for canonicalKey: URL) -> UInt64 {
        repoGenerations[canonicalKey] ?? 0
    }

    private func bumpGeneration(for canonicalKey: URL) {
        repoGenerations[canonicalKey] = (repoGenerations[canonicalKey] ?? 0) &+ 1
    }

    private func storeCacheEntry(key: URL, status: GitRepositoryStatus, generation: UInt64) {
        let now = Date()
        if cacheTTLSeconds > 0 {
            let expiredKeys = cache.compactMap { entryKey, entry in
                now.timeIntervalSince(entry.fetchedAt) > cacheTTLSeconds ? entryKey : nil
            }
            for expired in expiredKeys {
                cache.removeValue(forKey: expired)
            }
        }

        accessCounter &+= 1
        cache[key] = CacheEntry(
            status: status,
            fetchedAt: now,
            generation: generation,
            lastAccessTick: accessCounter
        )

        if cache.count > maxCachedRepos {
            let excess = cache.count - maxCachedRepos
            let oldestKeys = cache
                .sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }
                .prefix(excess)
                .map(\.key)
            for oldKey in oldestKeys {
                cache.removeValue(forKey: oldKey)
            }
        }

        let maxGenEntries = max(256, maxCachedRepos * 4)
        if repoGenerations.count > maxGenEntries {
            let staleGenKeys = repoGenerations.keys.filter {
                cache[$0] == nil && inFlight[$0] == nil
            }
            for staleKey in staleGenKeys {
                repoGenerations.removeValue(forKey: staleKey)
            }
        }
    }

    private static func pathsOverlap(_ keyPath: String, targetPath: String, targetPrefix: String) -> Bool {
        if keyPath == targetPath || keyPath.hasPrefix(targetPrefix) {
            return true
        }
        let kPrefix = keyPath.hasSuffix("/") ? keyPath : (keyPath + "/")
        return targetPath.hasPrefix(kPrefix)
    }

    // MARK: - Hardened Arguments & Sanitized Environment (Blocks `.git/config` `core.fsmonitor` / Hooks RCE!)

    static func buildHardenedGitArguments(repoRootPath: String) -> [String] {
        [
            "--no-optional-locks",
            "-c", "core.fsmonitor=false",
            "-c", "core.hooksPath=/dev/null",
            "-c", "protocol.file.allow=never",
            "-C", repoRootPath,
            "status",
            "--porcelain=v2",
            "-b",
            "-z",
            "--untracked-files=all"
        ]
    }

    static func buildSanitizedGitEnvironment() -> [String: String] {
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_CONFIG_NOSYSTEM": "1",
            "LC_ALL": "C.UTF-8"
        ]
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            env["HOME"] = home
        }
        return env
    }

    // MARK: - Fast Upward `.git` Filesystem Probe (Zero Process Spawn!)

    static func probeRepositoryRootSync(for url: URL) -> URL? {
        var current = url.standardizedFileURL
        var st = Darwin.stat()
        let exists = current.path.withCString { fstatat(AT_FDCWD, $0, &st, 0) == 0 }
        if exists && (st.st_mode & S_IFMT) != S_IFDIR {
            current = current.deletingLastPathComponent().standardizedFileURL
        }

        while true {
            let currentPath = current.path
            let gitMarkerPath = currentPath == "/" ? "/.git" : (currentPath + "/.git")
            var gitStat = Darwin.stat()
            let hasGit = gitMarkerPath.withCString { Darwin.lstat($0, &gitStat) == 0 }
            if hasGit {
                let mode = gitStat.st_mode & S_IFMT
                if mode == S_IFDIR || mode == S_IFREG {
                    return URL(fileURLWithPath: currentPath, isDirectory: true).standardizedFileURL
                }
            }

            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == currentPath {
                return nil
            }
            current = parent
        }
    }

    // MARK: - Non-Blocking Subprocess Execution on Dedicated GCD Queue

    private static func runGitStatusOffCooperativePool(
        gitExecutableURL: URL,
        repoRootURL: URL,
        maxOutputBytes: Int,
        maxFileStatusEntries: Int,
        handle: SubprocessHandle
    ) async -> GitRepositoryStatus? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                subprocessQueue.async {
                    let status = fetchPorcelainV2StatusSync(
                        gitExecutableURL: gitExecutableURL,
                        repoRootURL: repoRootURL,
                        maxOutputBytes: maxOutputBytes,
                        maxFileStatusEntries: maxFileStatusEntries,
                        handle: handle
                    )
                    continuation.resume(returning: status)
                }
            }
        } onCancel: {
            handle.cancel()
        }
    }

    private static func fetchPorcelainV2StatusSync(
        gitExecutableURL: URL,
        repoRootURL: URL,
        maxOutputBytes: Int,
        maxFileStatusEntries: Int,
        handle: SubprocessHandle
    ) -> GitRepositoryStatus? {
        if handle.isCancelled {
            return nil
        }
        guard FileManager.default.isExecutableFile(atPath: gitExecutableURL.path) else {
            return nil
        }

        let process = Process()
        process.executableURL = gitExecutableURL
        process.arguments = buildHardenedGitArguments(repoRootPath: repoRootURL.path)
        process.environment = buildSanitizedGitEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe

        guard handle.attach(process) else {
            return nil
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var parser = PorcelainV2StreamParser(
            repoRootURL: repoRootURL,
            maxFileStatusEntries: maxFileStatusEntries,
            maxRecordBytes: Self.maxSingleRecordBytes
        )
        var totalBytesRead = 0
        var hitOutputByteCap = false

        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16_384) { buf in
            guard let base = buf.baseAddress else { return }
            while !handle.isCancelled {
                let n = Darwin.read(readFD, base, buf.count)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 { break }

                let remainingBudget = maxOutputBytes - totalBytesRead
                if remainingBudget <= 0 {
                    hitOutputByteCap = true
                    break
                }

                let usable = min(n, remainingBudget)
                totalBytesRead += usable
                parser.consume(UnsafeBufferPointer(start: base, count: usable))

                if usable < n || totalBytesRead >= maxOutputBytes {
                    hitOutputByteCap = true
                    break
                }
            }
        }

        if (handle.isCancelled || hitOutputByteCap) && process.isRunning {
            process.terminate()
        }
        try? stdoutPipe.fileHandleForReading.close()
        process.waitUntilExit()

        guard !handle.isCancelled, (process.terminationStatus == 0 || hitOutputByteCap) else {
            return nil
        }

        return parser.finish(discardTrailingPartialRecord: hitOutputByteCap)
    }

    // MARK: - Incremental Streaming Porcelain v2 `-z` Parser (Bounded Memory & Entry Caps)

    struct PorcelainV2StreamParser {
        let stdRoot: URL
        let realRoot: URL
        let includeDualSymlinkAlias: Bool
        let maxFileStatusEntries: Int
        let maxRecordBytes: Int

        private var pendingRecord: [UInt8] = []
        private var droppingOversizedRecord = false
        private var skipNextTokenForRenameOrigPath = false

        private var branchName = "HEAD"
        private var shortOID: String?
        private var aheadCount = 0
        private var behindCount = 0
        private var modifiedCount = 0
        private var stagedCount = 0
        private var untrackedCount = 0
        private var conflictedCount = 0
        private var fileStatuses: [URL: GitFileStatus] = [:]

        init(
            repoRootURL: URL,
            maxFileStatusEntries: Int = GitStatusService.defaultMaxFileStatusEntries,
            maxRecordBytes: Int = GitStatusService.maxSingleRecordBytes
        ) {
            self.stdRoot = repoRootURL.standardizedFileURL
            self.realRoot = repoRootURL.resolvingSymlinksInPath().standardizedFileURL
            self.includeDualSymlinkAlias = (self.realRoot.path != self.stdRoot.path)
            self.maxFileStatusEntries = max(1, maxFileStatusEntries)
            self.maxRecordBytes = max(256, maxRecordBytes)
            self.pendingRecord.reserveCapacity(512)
        }

        mutating func consume(_ chunk: UnsafeBufferPointer<UInt8>) {
            var pos = 0
            let count = chunk.count
            while pos < count {
                var nulIdx = pos
                while nulIdx < count && chunk[nulIdx] != 0 {
                    nulIdx += 1
                }

                let segLen = nulIdx - pos
                if segLen > 0 && !droppingOversizedRecord {
                    if pendingRecord.count + segLen <= maxRecordBytes {
                        if let base = chunk.baseAddress {
                            pendingRecord.append(contentsOf: UnsafeBufferPointer(start: base + pos, count: segLen))
                        }
                    } else {
                        pendingRecord.removeAll(keepingCapacity: true)
                        droppingOversizedRecord = true
                    }
                }

                if nulIdx < count {
                    // Completed NUL-delimited record
                    if !droppingOversizedRecord && !pendingRecord.isEmpty {
                        processRecordBytes(pendingRecord)
                    }
                    pendingRecord.removeAll(keepingCapacity: true)
                    droppingOversizedRecord = false
                    pos = nulIdx + 1
                } else {
                    break
                }
            }
        }

        mutating func finish(discardTrailingPartialRecord: Bool = false) -> GitRepositoryStatus {
            if !discardTrailingPartialRecord && !droppingOversizedRecord && !pendingRecord.isEmpty {
                processRecordBytes(pendingRecord)
            }
            pendingRecord.removeAll(keepingCapacity: false)

            if branchName == "HEAD (detached)", let shortOID {
                branchName = "HEAD (\(shortOID))"
            }

            return GitRepositoryStatus(
                rootURL: stdRoot,
                branchName: branchName,
                aheadCount: aheadCount,
                behindCount: behindCount,
                modifiedCount: modifiedCount,
                stagedCount: stagedCount,
                untrackedCount: untrackedCount,
                conflictedCount: conflictedCount,
                fileStatuses: fileStatuses
            )
        }

        private mutating func processRecordBytes(_ bytes: [UInt8]) {
            if skipNextTokenForRenameOrigPath {
                skipNextTokenForRenameOrigPath = false
                return
            }
            guard let entry = String(bytes: bytes, encoding: .utf8), !entry.isEmpty else {
                return
            }

            if entry.hasPrefix("# ") {
                if entry.hasPrefix("# branch.oid ") {
                    let oid = String(entry.dropFirst("# branch.oid ".count))
                    if oid != "(initial)" && oid.count >= 7 {
                        shortOID = String(oid.prefix(7))
                    }
                } else if entry.hasPrefix("# branch.head ") {
                    let head = String(entry.dropFirst("# branch.head ".count))
                    if head == "(detached)" {
                        branchName = shortOID.map { "HEAD (\($0))" } ?? "HEAD (detached)"
                    } else if !head.isEmpty {
                        branchName = head
                    }
                } else if entry.hasPrefix("# branch.ab ") {
                    let abParts = entry.dropFirst("# branch.ab ".count).split(separator: " ")
                    for part in abParts {
                        if part.hasPrefix("+"), let val = Int(part.dropFirst()) {
                            aheadCount = max(0, val)
                        } else if part.hasPrefix("-"), let val = Int(part.dropFirst()) {
                            behindCount = max(0, val)
                        }
                    }
                }
                return
            }

            if entry.hasPrefix("? ") {
                let relPath = GitStatusService.trimTrailingSlash(String(entry.dropFirst(2)))
                guard !relPath.isEmpty else { return }
                untrackedCount += 1
                GitStatusService.recordStatus(
                    .untracked,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    maxEntries: maxFileStatusEntries,
                    into: &fileStatuses
                )
                return
            }

            if entry.hasPrefix("! ") {
                let relPath = GitStatusService.trimTrailingSlash(String(entry.dropFirst(2)))
                guard !relPath.isEmpty else { return }
                let stdURL = stdRoot.appendingPathComponent(relPath).standardizedFileURL
                if fileStatuses[stdURL] == nil && fileStatuses.count < maxFileStatusEntries {
                    fileStatuses[stdURL] = .ignored
                }
                return
            }

            if entry.hasPrefix("u ") {
                let parts = entry.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: true)
                guard parts.count >= 11 else { return }
                let relPath = GitStatusService.trimTrailingSlash(String(parts[10]))
                guard !relPath.isEmpty else { return }
                conflictedCount += 1
                GitStatusService.recordStatus(
                    .conflicted,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    maxEntries: maxFileStatusEntries,
                    into: &fileStatuses
                )
                return
            }

            if entry.hasPrefix("2 ") {
                // Rename/copy record is followed by an extra NUL-terminated original path token.
                skipNextTokenForRenameOrigPath = true
                let parts = entry.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: true)
                guard parts.count >= 10 else { return }
                let xy = Array(parts[1])
                let relPath = GitStatusService.trimTrailingSlash(String(parts[9]))
                guard xy.count >= 2, !relPath.isEmpty else { return }

                let status = GitStatusService.classifyChangedXY(
                    x: xy[0],
                    y: xy[1],
                    isRenameRecord: true,
                    modifiedCount: &modifiedCount,
                    stagedCount: &stagedCount,
                    conflictedCount: &conflictedCount
                )
                GitStatusService.recordStatus(
                    status,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    maxEntries: maxFileStatusEntries,
                    into: &fileStatuses
                )
                return
            }

            if entry.hasPrefix("1 ") {
                let parts = entry.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
                guard parts.count >= 9 else { return }
                let xy = Array(parts[1])
                let relPath = GitStatusService.trimTrailingSlash(String(parts[8]))
                guard xy.count >= 2, !relPath.isEmpty else { return }

                let status = GitStatusService.classifyChangedXY(
                    x: xy[0],
                    y: xy[1],
                    isRenameRecord: false,
                    modifiedCount: &modifiedCount,
                    stagedCount: &stagedCount,
                    conflictedCount: &conflictedCount
                )
                GitStatusService.recordStatus(
                    status,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    maxEntries: maxFileStatusEntries,
                    into: &fileStatuses
                )
                return
            }
        }
    }

    static func parsePorcelainV2NullDelimited(
        _ bytes: [UInt8],
        repoRootURL: URL,
        maxFileStatusEntries: Int = GitStatusService.defaultMaxFileStatusEntries
    ) -> GitRepositoryStatus {
        var parser = PorcelainV2StreamParser(
            repoRootURL: repoRootURL,
            maxFileStatusEntries: maxFileStatusEntries
        )
        bytes.withUnsafeBufferPointer { buf in
            parser.consume(buf)
        }
        return parser.finish()
    }

    private static func classifyChangedXY(
        x: Character,
        y: Character,
        isRenameRecord: Bool,
        modifiedCount: inout Int,
        stagedCount: inout Int,
        conflictedCount: inout Int
    ) -> GitFileStatus {
        if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
            conflictedCount += 1
            return .conflicted
        }

        if x != "." {
            stagedCount += 1
        }
        if y != "." {
            modifiedCount += 1
        }

        if y == "M" || y == "T" {
            return .modified
        }
        if y == "D" {
            return .deleted
        }
        if isRenameRecord || x == "R" || x == "C" {
            return .renamed
        }
        if x == "A" {
            return .added
        }
        if x == "D" {
            return .deleted
        }
        if x == "M" || x == "T" {
            return .staged
        }
        return .modified
    }

    private static func recordStatus(
        _ status: GitFileStatus,
        relativePath: String,
        stdRoot: URL,
        realRoot: URL,
        includeDualAlias: Bool,
        maxEntries: Int,
        into fileStatuses: inout [URL: GitFileStatus]
    ) {
        insertAndPropagateAncestors(
            status: status,
            relativePath: relativePath,
            rootURL: stdRoot,
            maxEntries: maxEntries,
            into: &fileStatuses
        )
        if includeDualAlias {
            insertAndPropagateAncestors(
                status: status,
                relativePath: relativePath,
                rootURL: realRoot,
                maxEntries: maxEntries,
                into: &fileStatuses
            )
        }
    }

    private static func insertAndPropagateAncestors(
        status: GitFileStatus,
        relativePath: String,
        rootURL: URL,
        maxEntries: Int,
        into fileStatuses: inout [URL: GitFileStatus]
    ) {
        let itemURL = rootURL.appendingPathComponent(relativePath).standardizedFileURL
        if let existing = fileStatuses[itemURL] {
            fileStatuses[itemURL] = min(existing, status)
        } else if fileStatuses.count < maxEntries {
            fileStatuses[itemURL] = status
        }

        guard status != .ignored && status != .unmodified else { return }

        let rootPath = rootURL.path
        var ancestor = itemURL.deletingLastPathComponent().standardizedFileURL
        while ancestor.path.count >= rootPath.count && ancestor.path.hasPrefix(rootPath) {
            if let existing = fileStatuses[ancestor] {
                fileStatuses[ancestor] = min(existing, status)
            } else if fileStatuses.count < maxEntries {
                fileStatuses[ancestor] = status
            }
            if ancestor.path == rootPath {
                break
            }
            let next = ancestor.deletingLastPathComponent().standardizedFileURL
            if next.path == ancestor.path {
                break
            }
            ancestor = next
        }
    }

    private static func rebaseIfNeeded(
        _ cached: GitRepositoryStatus,
        requestedRoot: URL
    ) -> GitRepositoryStatus {
        let reqStd = requestedRoot.standardizedFileURL
        if cached.rootURL == reqStd {
            return cached
        }
        let oldPrefix = cached.rootURL.path.hasSuffix("/") ? cached.rootURL.path : (cached.rootURL.path + "/")
        var remapped = cached.fileStatuses
        for (url, st) in cached.fileStatuses {
            if url.path == cached.rootURL.path {
                remapped[reqStd] = st
            } else if url.path.hasPrefix(oldPrefix) {
                let rel = String(url.path.dropFirst(oldPrefix.count))
                let rebased = reqStd.appendingPathComponent(rel).standardizedFileURL
                remapped[rebased] = st
            }
        }
        return GitRepositoryStatus(
            rootURL: reqStd,
            branchName: cached.branchName,
            aheadCount: cached.aheadCount,
            behindCount: cached.behindCount,
            modifiedCount: cached.modifiedCount,
            stagedCount: cached.stagedCount,
            untrackedCount: cached.untrackedCount,
            conflictedCount: cached.conflictedCount,
            fileStatuses: remapped
        )
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }
}
