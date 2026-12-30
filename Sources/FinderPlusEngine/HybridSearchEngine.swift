import Darwin
import Dispatch
import Foundation
import Synchronization
import FinderPlusCore

// MARK: - Active Search Process & Cancellation Registry

private final class ActiveSearchRegistry: Sendable {
    struct Entry: @unchecked Sendable {
        var processes: [Process] = []
        var isCancelled: Bool = false
    }

    private let entries = Mutex<[UUID: Entry]>([:])

    func register(id: UUID) {
        entries.withLock { $0[id] = Entry() }
    }

    func attachProcess(_ process: Process, for id: UUID) -> Bool {
        let cancelled = entries.withLock { dict -> Bool in
            guard var entry = dict[id] else { return true }
            if entry.isCancelled {
                return true
            }
            entry.processes.append(process)
            dict[id] = entry
            return false
        }
        if cancelled, process.isRunning {
            process.terminate()
        }
        return !cancelled
    }

    func isCancelled(_ id: UUID) -> Bool {
        entries.withLock { $0[id]?.isCancelled ?? true }
    }

    func cancelAndRemove(id: UUID) {
        let removed = entries.withLock { dict -> Entry? in
            guard var entry = dict.removeValue(forKey: id) else { return nil }
            entry.isCancelled = true
            return entry
        }
        guard let removed else { return }
        for proc in removed.processes where proc.isRunning {
            proc.terminate()
        }
    }

    func activeIDs() -> Set<UUID> {
        entries.withLock { Set($0.keys) }
    }

    func cancelAll() {
        let all = entries.withLock { dict -> [Entry] in
            let vals = Array(dict.values)
            dict.removeAll()
            return vals
        }
        for entry in all {
            for proc in entry.processes where proc.isRunning {
                proc.terminate()
            }
        }
    }
}

// MARK: - HybridSearchEngine

/// Everything-grade direct-disk filename, content (`ripgrep`), and Spotlight (`mdfind`) search engine.
/// Executes blocking pipe I/O and subprocess lifecycle on a dedicated GCD queue so Swift Concurrency's
/// cooperative thread pool is never blocked.
public final class HybridSearchEngine: SearchEngineProtocol, Sendable {
    private static let batchSizeLimit = 32
    private static let batchTimeLimitNanos: UInt64 = 25_000_000 // 25ms
    private static let maxNativeContentFileBytes: Int64 = 32 * 1_024 * 1_024
    static let maxRipgrepLineBufferBytes = 16 * 1_024
    static let maxNullDelimitedRecordBytes = 16 * 1_024
    static let maxNativeLineBufferBytes = 64 * 1_024
    private static let nativeReadChunkBytes = 64 * 1_024
    private static let maxPhase0Depth2Directories = 512
    private static let maxPhase0ScannedEntries = 20_000
    private static let executionQueue = DispatchQueue(
        label: "com.finderplus.engine.search",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public let fdExecutableURL: URL?
    public let rgExecutableURL: URL?
    public let mdfindExecutableURL: URL?
    public let preferNativeFallbacks: Bool

    private let registry = ActiveSearchRegistry()

    public init(
        fdExecutableURL: URL? = HybridSearchEngine.detectExecutable(candidates: ["/opt/homebrew/bin/fd", "/usr/local/bin/fd"]),
        rgExecutableURL: URL? = HybridSearchEngine.detectExecutable(candidates: ["/opt/homebrew/bin/rg", "/usr/local/bin/rg"]),
        mdfindExecutableURL: URL? = HybridSearchEngine.detectExecutable(candidates: ["/usr/bin/mdfind"]),
        preferNativeFallbacks: Bool = false
    ) {
        self.fdExecutableURL = fdExecutableURL
        self.rgExecutableURL = rgExecutableURL
        self.mdfindExecutableURL = mdfindExecutableURL
        self.preferNativeFallbacks = preferNativeFallbacks
    }

    public static func detectExecutable(candidates: [String]) -> URL? {
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public func cancelActiveSearches() async {
        // Never allow an already-cancelled stale task to wipe out a newly registered search.
        guard !Task.isCancelled else { return }
        registry.cancelAll()
    }

    /// Cancels only the specific search identified by `id`, leaving all other active searches unaffected.
    public func cancelSearch(id searchID: UUID) async {
        registry.cancelAndRemove(id: searchID)
    }

    /// Starts a search and returns both its unique search ID (for targeted cancellation) and its result stream.
    public func startSearch(_ query: SearchQuery) -> (id: UUID, stream: AsyncThrowingStream<[SearchResult], Error>) {
        let searchID = UUID()
        return (searchID, search(query, id: searchID))
    }

    public func search(_ query: SearchQuery) -> AsyncThrowingStream<[SearchResult], Error> {
        search(query, id: UUID())
    }

    public func search(_ query: SearchQuery, id searchID: UUID) -> AsyncThrowingStream<[SearchResult], Error> {
        registry.register(id: searchID)

        return AsyncThrowingStream { continuation in
            continuation.onTermination = { @Sendable [weak self] _ in
                self?.registry.cancelAndRemove(id: searchID)
            }

            Self.executionQueue.async { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                defer {
                    self.registry.cancelAndRemove(id: searchID)
                }
                if self.registry.isCancelled(searchID) {
                    continuation.finish()
                    return
                }
                do {
                    try self.executeSearchSync(
                        query: query,
                        searchID: searchID,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    if self.registry.isCancelled(searchID) {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
        }
    }

    func activeSearchIDsForTesting() -> Set<UUID> {
        registry.activeIDs()
    }

    // MARK: - Spotlight Multi-Extension Predicate Builder

    /// Builds a deterministic Spotlight `mdfind` query predicate combining all requested `extensions`
    /// with `||` OR clauses (sorted alphabetically) and optional query text.
    static func buildSpotlightQueryPredicate(for query: SearchQuery) -> String {
        let normalizedExts = Set(
            query.extensions.map { ext in
                let stripped = ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
                return stripped.lowercased()
            }.filter { !$0.isEmpty }
        ).sorted()

        let extPredicate: String?
        if !normalizedExts.isEmpty {
            let clauses = normalizedExts.map { ext in
                "kMDItemFSName == '*.\(escapeSpotlightLiteral(ext))'c"
            }
            extPredicate = clauses.count == 1
                ? clauses[0]
                : "(\(clauses.joined(separator: " || ")))"
        } else {
            extPredicate = nil
        }

        if !query.text.isEmpty && !query.useRegex {
            if let extPredicate {
                let escapedText = escapeSpotlightLiteral(query.text)
                let caseMod = query.caseSensitive ? "" : "cd"
                return "((kMDItemFSName == '*\(escapedText)*'\(caseMod) || kMDItemTextContent == '*\(escapedText)*'\(caseMod)) && \(extPredicate))"
            }
            return query.text
        }

        if let extPredicate {
            return extPredicate
        }
        return "kMDItemFSName == '*'"
    }

    private static func escapeSpotlightLiteral(_ raw: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(raw.count)
        for ch in raw {
            if ch == "\\" || ch == "'" || ch == "\"" {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        return escaped
    }

    // MARK: - Execution Dispatcher

    private struct QueueNode {
        let url: URL
        let depth: Int
    }

    private struct VisitedDirKey: Hashable, Sendable {
        let dev: Int32
        let ino: UInt64
    }

    private struct Phase0PassOutcome {
        let coveredThroughDepth: Int
        let nextBFSFrontier: [QueueNode]
        let visitedDirectories: Set<VisitedDirKey>
        let emittedPaths: Set<String>
    }

    private struct PreparedMatcher {
        let query: SearchQuery
        let normalizedExtensions: Set<String>
        let normalizedExcludedList: [String]
        let excludedExactSet: Set<String>
        let regex: NSRegularExpression?
        let tokens: [String]
        let loweredTokens: [String]
        let loweredText: String

        init(query: SearchQuery) throws {
            self.query = query
            self.normalizedExtensions = Set(
                query.extensions.map { ext in
                    let stripped = ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
                    return stripped.lowercased()
                }.filter { !$0.isEmpty }
            )

            let exactExcluded = AppSettings.normalizeExcludedDirectorySet(query.excludedDirectoryNames)
            self.excludedExactSet = exactExcluded
            self.normalizedExcludedList = exactExcluded.sorted()

            if query.useRegex && !query.text.isEmpty {
                let opts: NSRegularExpression.Options = query.caseSensitive ? [] : [.caseInsensitive]
                do {
                    self.regex = try NSRegularExpression(pattern: query.text, options: opts)
                } catch {
                    throw FinderPlusError.ioFailure("Invalid search regex '\(query.text)': \(error.localizedDescription)")
                }
            } else {
                self.regex = nil
            }
            let splitTokens = query.text.split(whereSeparator: \.isWhitespace).map(String.init)
            self.tokens = splitTokens
            self.loweredTokens = splitTokens.map { $0.lowercased() }
            self.loweredText = query.text.lowercased()
        }

        @inline(__always)
        func isExcludedDirectoryName(_ name: String) -> Bool {
            AppSettings.isExcludedDirectoryName(name, in: excludedExactSet)
        }
    }

    private struct BatchEmitter {
        let maxResults: Int
        let continuation: AsyncThrowingStream<[SearchResult], Error>.Continuation
        private(set) var totalEmitted: Int = 0
        private var buffer: [SearchResult] = []
        private var lastFlushNanos: UInt64 = DispatchTime.now().uptimeNanoseconds

        init(
            maxResults: Int,
            continuation: AsyncThrowingStream<[SearchResult], Error>.Continuation
        ) {
            self.maxResults = max(0, maxResults)
            self.continuation = continuation
            self.buffer.reserveCapacity(HybridSearchEngine.batchSizeLimit)
        }

        var hasReachedLimit: Bool {
            totalEmitted >= maxResults
        }

        mutating func emitImmediateBatch(_ results: [SearchResult]) {
            guard !results.isEmpty, totalEmitted < maxResults else { return }
            flush()
            let remaining = maxResults - totalEmitted
            guard remaining > 0 else { return }
            let slice = results.count <= remaining ? results : Array(results.prefix(remaining))
            guard !slice.isEmpty else { return }
            totalEmitted += slice.count
            lastFlushNanos = DispatchTime.now().uptimeNanoseconds
            continuation.yield(slice)
        }

        mutating func push(_ result: SearchResult) -> Bool {
            guard totalEmitted < maxResults else { return false }
            buffer.append(result)
            totalEmitted += 1

            let now = DispatchTime.now().uptimeNanoseconds
            if buffer.count >= HybridSearchEngine.batchSizeLimit
                || (now - lastFlushNanos) >= HybridSearchEngine.batchTimeLimitNanos
                || totalEmitted >= maxResults {
                flush(now: now)
            }
            return totalEmitted < maxResults
        }

        mutating func flush(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            guard !buffer.isEmpty else { return }
            let chunk = buffer
            buffer.removeAll(keepingCapacity: true)
            lastFlushNanos = now
            continuation.yield(chunk)
        }
    }

    private func executeSearchSync(
        query: SearchQuery,
        searchID: UUID,
        continuation: AsyncThrowingStream<[SearchResult], Error>.Continuation
    ) throws {
        if query.maxResults <= 0 {
            return
        }
        if query.mode == .content && query.text.isEmpty {
            return
        }

        let matcher = try PreparedMatcher(query: query)
        let (roots, maxDepth) = resolveRootsAndDepth(for: query)
        var existingRoots: [URL] = []
        var initialRootPermissionError: Error?
        for root in roots {
            var st = Darwin.stat()
            if root.path.withCString({ fstatat(AT_FDCWD, $0, &st, 0) == 0 }) {
                existingRoots.append(root)
            } else {
                let err = Darwin.errno
                if err == EACCES || err == EPERM {
                    initialRootPermissionError = initialRootPermissionError
                        ?? DarwinDirectoryScanner.mapErrno(err, for: root)
                }
            }
        }
        if existingRoots.isEmpty {
            if let initialRootPermissionError, !registry.isCancelled(searchID) {
                throw initialRootPermissionError
            }
            return
        }

        let rootPrefixes = Self.buildRootPrefixes(for: existingRoots)
        var emitter = BatchEmitter(maxResults: query.maxResults, continuation: continuation)
        var modeError: Error?

        do {
            switch query.mode {
            case .filename:
                var emittedPaths = Set<String>()
                var coveredDepth = 0
                var initialFrontier: [QueueNode] = existingRoots.map { QueueNode(url: $0, depth: 0) }
                var initialVisitedDirectories = Set<VisitedDirKey>()

                if maxDepth == nil || maxDepth! >= 1 {
                    let phase0 = runPhase0ShallowFilenamePass(
                        roots: existingRoots,
                        maxDepth: maxDepth,
                        matcher: matcher,
                        searchID: searchID,
                        emitter: &emitter
                    )
                    coveredDepth = phase0.coveredThroughDepth
                    emittedPaths = phase0.emittedPaths
                    initialFrontier = phase0.nextBFSFrontier
                    initialVisitedDirectories = phase0.visitedDirectories
                }

                if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    break
                }
                if let maxDepth, maxDepth <= coveredDepth {
                    break
                }
                if coveredDepth >= 1 && initialFrontier.isEmpty {
                    break
                }

                if !preferNativeFallbacks, let fdURL = fdExecutableURL {
                    do {
                        try runFdFilenameSearch(
                            fdURL: fdURL,
                            roots: existingRoots,
                            rootPrefixes: rootPrefixes,
                            minDepth: coveredDepth > 0 ? (coveredDepth + 1) : nil,
                            maxDepth: maxDepth,
                            matcher: matcher,
                            emittedPaths: &emittedPaths,
                            searchID: searchID,
                            emitter: &emitter
                        )
                    } catch {
                        // `fd` exits 1 on PCRE lookaround/backreference regexes that `NSRegularExpression` supports.
                        // Seamlessly resume from `initialFrontier` via native BFS with `emittedPaths` dedup!
                        if !registry.isCancelled(searchID) && !emitter.hasReachedLimit {
                            if !initialFrontier.isEmpty {
                                try runNativeFilenameBFS(
                                    initialQueue: initialFrontier,
                                    initialVisitedDirectories: initialVisitedDirectories,
                                    maxDepth: maxDepth,
                                    matcher: matcher,
                                    emittedPaths: &emittedPaths,
                                    searchID: searchID,
                                    emitter: &emitter
                                )
                            } else {
                                throw error
                            }
                        }
                    }
                } else if !initialFrontier.isEmpty {
                    try runNativeFilenameBFS(
                        initialQueue: initialFrontier,
                        initialVisitedDirectories: initialVisitedDirectories,
                        maxDepth: maxDepth,
                        matcher: matcher,
                        emittedPaths: &emittedPaths,
                        searchID: searchID,
                        emitter: &emitter
                    )
                }

            case .content:
                if !preferNativeFallbacks, let rgURL = rgExecutableURL {
                    try runRipgrepContentSearch(
                        rgURL: rgURL,
                        roots: existingRoots,
                        rootPrefixes: rootPrefixes,
                        maxDepth: maxDepth,
                        matcher: matcher,
                        searchID: searchID,
                        emitter: &emitter
                    )
                } else {
                    try runNativeContentSearch(
                        roots: existingRoots,
                        maxDepth: maxDepth,
                        matcher: matcher,
                        searchID: searchID,
                        emitter: &emitter
                    )
                }

            case .spotlight:
                if let mdfindURL = mdfindExecutableURL {
                    try runSpotlightSearch(
                        mdfindURL: mdfindURL,
                        roots: existingRoots,
                        maxDepth: maxDepth,
                        matcher: matcher,
                        searchID: searchID,
                        emitter: &emitter
                    )
                } else {
                    var emittedPaths = Set<String>()
                    let phase0 = runPhase0ShallowFilenamePass(
                        roots: existingRoots,
                        maxDepth: maxDepth,
                        matcher: matcher,
                        searchID: searchID,
                        emitter: &emitter
                    )
                    emittedPaths = phase0.emittedPaths
                    if !registry.isCancelled(searchID),
                       !emitter.hasReachedLimit,
                       (maxDepth == nil || maxDepth! > phase0.coveredThroughDepth),
                       !phase0.nextBFSFrontier.isEmpty {
                        try runNativeFilenameBFS(
                            initialQueue: phase0.nextBFSFrontier,
                            initialVisitedDirectories: phase0.visitedDirectories,
                            maxDepth: maxDepth,
                            matcher: matcher,
                            emittedPaths: &emittedPaths,
                            searchID: searchID,
                            emitter: &emitter
                        )
                    }
                }
            }
        } catch {
            modeError = error
        }

        emitter.flush()
        if !registry.isCancelled(searchID) && !emitter.hasReachedLimit,
           let err = initialRootPermissionError ?? modeError {
            throw err
        }
    }

    private func resolveRootsAndDepth(for query: SearchQuery) -> (roots: [URL], maxDepth: Int?) {
        switch query.scope {
        case .currentDirectoryOnly:
            return ([query.rootURL.standardizedFileURL], 1)
        case .currentSubtree:
            return ([query.rootURL.standardizedFileURL], nil)
        case .userHome:
            return ([FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL], nil)
        case .entireMac:
            return ([URL(fileURLWithPath: "/", isDirectory: true)], nil)
        case .customRoots(let urls):
            let resolved = urls.isEmpty ? [query.rootURL.standardizedFileURL] : urls.map(\.standardizedFileURL)
            return (resolved, nil)
        }
    }

    // MARK: - 0. Phase-0 Instant Shallow Breadth-First Pass (`<1 ms` Depth 1 & Depth 2 Priority)

    private func runPhase0ShallowFilenamePass(
        roots: [URL],
        maxDepth: Int?,
        matcher: PreparedMatcher,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) -> Phase0PassOutcome {
        struct Candidate {
            let item: FileItem
            let standardizedPath: String
            let relativeDepth: Int
            let score: Double

            @inline(__always)
            static func ranksBefore(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                if lhs.relativeDepth != rhs.relativeDepth {
                    return lhs.relativeDepth < rhs.relativeDepth
                }
                if lhs.item.isDirectory != rhs.item.isDirectory {
                    return lhs.item.isDirectory && !rhs.item.isDirectory
                }
                let cmp = NaturalStringComparator.compare(lhs.item.name, rhs.item.name)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.standardizedPath < rhs.standardizedPath
            }
        }

        /// Strictly bounded top-K collector (`O(min(matches, maxResults))` memory) so even `maxResults: 1`
        /// over huge directories retains at most `maxResults` matching `FileItem`s in memory.
        struct BoundedTopKCollector {
            let limit: Int
            private(set) var ordered: [Candidate] = []
            private var byPath: [String: Candidate] = [:]

            init(limit: Int) {
                self.limit = max(1, limit)
                let initialCap = min(256, max(1, limit))
                self.ordered.reserveCapacity(initialCap)
                self.byPath.reserveCapacity(initialCap)
            }

            private func lowerBoundIndex(for candidate: Candidate) -> Int {
                var lo = 0
                var hi = ordered.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if Candidate.ranksBefore(candidate, ordered[mid]) {
                        hi = mid
                    } else {
                        lo = mid + 1
                    }
                }
                return lo
            }

            mutating func offer(_ candidate: Candidate) {
                if let prev = byPath[candidate.standardizedPath] {
                    guard Candidate.ranksBefore(candidate, prev) else { return }
                    if let oldIdx = ordered.firstIndex(where: { $0.standardizedPath == prev.standardizedPath }) {
                        ordered.remove(at: oldIdx)
                    }
                    let insertIdx = lowerBoundIndex(for: candidate)
                    ordered.insert(candidate, at: insertIdx)
                    byPath[candidate.standardizedPath] = candidate
                    return
                }

                if ordered.count >= limit {
                    guard let worst = ordered.last, Candidate.ranksBefore(candidate, worst) else {
                        return
                    }
                    let evicted = ordered.removeLast()
                    byPath.removeValue(forKey: evicted.standardizedPath)
                }

                let insertIdx = lowerBoundIndex(for: candidate)
                ordered.insert(candidate, at: insertIdx)
                byPath[candidate.standardizedPath] = candidate
            }
        }

        let query = matcher.query
        let uid = Darwin.getuid()
        let gid = Darwin.getgid()
        let needTags = (query.tagFilter != nil)

        var visitedDirectories = Set<VisitedDirKey>()
        var topK = BoundedTopKCollector(limit: query.maxResults)
        var depth1Dirs: [QueueNode] = []
        var incompleteRootFrontier: [QueueNode] = []
        var allRootsCompleted = true
        var scannedEntries = 0

        // Depth 1 pass across all roots:
        // Evaluates EVERY Depth-1 item (even if its name is in `excludedDirectoryNames`, so searching
        // `"node_mod"` inside a project still finds `./node_modules` itself!), while NOT descending into
        // Depth 2 for any directory in `excludedDirectoryNames`.
        let allowDescendToDepth2 = (maxDepth == nil || maxDepth! >= 2)

        for (rootIdx, root) in roots.enumerated() {
            if registry.isCancelled(searchID) {
                allRootsCompleted = false
                break
            }
            if scannedEntries >= Self.maxPhase0ScannedEntries {
                allRootsCompleted = false
                for remRoot in roots[rootIdx...] {
                    incompleteRootFrontier.append(QueueNode(url: remRoot, depth: 0))
                }
                break
            }

            let rootPath = root.path
            if rootPath == "/dev" || rootPath == "/System/Volumes/Data" {
                continue
            }

            guard let snapshot = try? DarwinDirectoryScanner.scanDirectorySync(
                at: root,
                includeHidden: query.includeHidden,
                readTags: needTags,
                currentUID: uid,
                currentGID: gid
            ) else {
                // Do NOT mark Depth 1 as covered when a root scan fails; preserve root in frontier for retry.
                allRootsCompleted = false
                incompleteRootFrontier.append(QueueNode(url: root, depth: 0))
                continue
            }

            var rootStat = Darwin.stat()
            if rootPath.withCString({ fstatat(AT_FDCWD, $0, &rootStat, 0) == 0 }), rootStat.st_ino != 0 {
                visitedDirectories.insert(VisitedDirKey(dev: rootStat.st_dev, ino: rootStat.st_ino))
            }

            var finishedThisRoot = true
            for item in snapshot.items {
                if registry.isCancelled(searchID) {
                    finishedThisRoot = false
                    break
                }
                if scannedEntries >= Self.maxPhase0ScannedEntries {
                    finishedThisRoot = false
                    break
                }
                scannedEntries += 1

                if let score = Self.evaluateFilenameMatch(item: item, relativeDepth: 1, matcher: matcher) {
                    let stdPath = Self.stripTrailingSlash(item.url.standardizedFileURL.path)
                    topK.offer(Candidate(
                        item: item,
                        standardizedPath: stdPath,
                        relativeDepth: 1,
                        score: score
                    ))
                }

                if allowDescendToDepth2,
                   item.isDirectory,
                   !item.isSymlink,
                   !matcher.isExcludedDirectoryName(item.name) {
                    let childPath = item.url.path
                    if childPath != "/dev" && childPath != "/System/Volumes/Data" {
                        if Self.shouldVisitDirectory(
                            atPath: childPath,
                            fallbackInode: item.inode,
                            visitedDirectories: &visitedDirectories
                        ) {
                            depth1Dirs.append(QueueNode(url: item.url, depth: 1))
                        }
                    }
                }
            }

            if !finishedThisRoot {
                allRootsCompleted = false
                incompleteRootFrontier.append(QueueNode(url: root, depth: 0))
            }
        }

        var coveredThroughDepth = allRootsCompleted ? 1 : 0
        var nextBFSFrontier: [QueueNode] = incompleteRootFrontier + (allowDescendToDepth2 ? depth1Dirs : [])

        // Depth 2 pass when all roots completed and eligible Depth-1 directories fit within the instant Phase-0 budget:
        if allRootsCompleted,
           allowDescendToDepth2,
           !registry.isCancelled(searchID),
           depth1Dirs.count <= Self.maxPhase0Depth2Directories,
           scannedEntries < Self.maxPhase0ScannedEntries {
            let allowDescendToDepth3 = (maxDepth == nil || maxDepth! >= 3)
            var depth2Dirs: [QueueNode] = []
            var unscannedOrFailedDepth1Dirs: [QueueNode] = []
            var completedAllDepth2 = true

            for (d1Idx, d1Node) in depth1Dirs.enumerated() {
                if registry.isCancelled(searchID) {
                    completedAllDepth2 = false
                    break
                }
                if scannedEntries >= Self.maxPhase0ScannedEntries {
                    completedAllDepth2 = false
                    unscannedOrFailedDepth1Dirs.append(contentsOf: depth1Dirs[d1Idx...])
                    break
                }

                guard let snapshot2 = try? DarwinDirectoryScanner.scanDirectorySync(
                    at: d1Node.url,
                    includeHidden: query.includeHidden,
                    readTags: needTags,
                    currentUID: uid,
                    currentGID: gid
                ) else {
                    // Never mark Depth 2 as covered when a Depth-1 directory scan fails!
                    completedAllDepth2 = false
                    unscannedOrFailedDepth1Dirs.append(d1Node)
                    continue
                }

                var finishedThisD1 = true
                for item in snapshot2.items {
                    if registry.isCancelled(searchID) {
                        finishedThisD1 = false
                        break
                    }
                    if scannedEntries >= Self.maxPhase0ScannedEntries {
                        finishedThisD1 = false
                        break
                    }
                    scannedEntries += 1

                    // At Depth >= 2, skip directories whose name is in `excludedDirectoryNames`
                    if item.isDirectory && matcher.isExcludedDirectoryName(item.name) {
                        continue
                    }

                    if let score = Self.evaluateFilenameMatch(item: item, relativeDepth: 2, matcher: matcher) {
                        let stdPath = Self.stripTrailingSlash(item.url.standardizedFileURL.path)
                        topK.offer(Candidate(
                            item: item,
                            standardizedPath: stdPath,
                            relativeDepth: 2,
                            score: score
                        ))
                    }

                    if allowDescendToDepth3 && item.isDirectory && !item.isSymlink {
                        let childPath = item.url.path
                        if childPath != "/dev" && childPath != "/System/Volumes/Data" {
                            if Self.shouldVisitDirectory(
                                atPath: childPath,
                                fallbackInode: item.inode,
                                visitedDirectories: &visitedDirectories
                            ) {
                                depth2Dirs.append(QueueNode(url: item.url, depth: 2))
                            }
                        }
                    }
                }

                if !finishedThisD1 {
                    completedAllDepth2 = false
                    unscannedOrFailedDepth1Dirs.append(d1Node)
                }
            }

            if completedAllDepth2 {
                coveredThroughDepth = 2
                nextBFSFrontier = depth2Dirs
            } else {
                coveredThroughDepth = 1
                nextBFSFrontier = unscannedOrFailedDepth1Dirs + depth2Dirs
            }
        }

        if registry.isCancelled(searchID) {
            return Phase0PassOutcome(
                coveredThroughDepth: coveredThroughDepth,
                nextBFSFrontier: [],
                visitedDirectories: visitedDirectories,
                emittedPaths: []
            )
        }

        let limited = topK.ordered
        var emittedPaths = Set<String>()
        emittedPaths.reserveCapacity(limited.count)
        var initialBatch: [SearchResult] = []
        initialBatch.reserveCapacity(limited.count)

        for cand in limited {
            emittedPaths.insert(cand.standardizedPath)
            initialBatch.append(SearchResult(item: cand.item, score: cand.score))
        }

        if !initialBatch.isEmpty {
            emitter.emitImmediateBatch(initialBatch)
        }

        return Phase0PassOutcome(
            coveredThroughDepth: coveredThroughDepth,
            nextBFSFrontier: nextBFSFrontier,
            visitedDirectories: visitedDirectories,
            emittedPaths: emittedPaths
        )
    }

    // MARK: - 1A. `.filename` via `/opt/homebrew/bin/fd`

    private func runFdFilenameSearch(
        fdURL: URL,
        roots: [URL],
        rootPrefixes: [String],
        minDepth: Int?,
        maxDepth: Int?,
        matcher: PreparedMatcher,
        emittedPaths: inout Set<String>,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) throws {
        let query = matcher.query
        var args: [String] = [
            "--print0",
            "--color=never",
            "--no-ignore"
        ]
        if query.includeHidden {
            args.append("--hidden")
        }
        args.append(query.caseSensitive ? "--case-sensitive" : "--ignore-case")
        if let minDepth, minDepth > 1 {
            args.append("--min-depth")
            args.append(String(minDepth))
        }
        if let maxDepth {
            args.append("--max-depth")
            args.append(String(maxDepth))
        }
        for dirName in matcher.normalizedExcludedList {
            // Escape glob metacharacters and append trailing `/` so `fd` excludes directories ONLY
            // (never regular files sharing an excluded name such as `target` or `dist`).
            let dirGlob = "\(Self.escapeGlobLiteral(dirName))/"
            if dirGlob.hasPrefix("-") {
                args.append("--exclude=\(dirGlob)")
            } else {
                args.append("--exclude")
                args.append(dirGlob)
            }
        }
        for ext in matcher.normalizedExtensions.sorted() {
            args.append("--extension")
            args.append(ext)
        }
        if query.minSizeBytes != nil || query.maxSizeBytes != nil {
            args.append("--type")
            args.append("f")
        }

        if query.useRegex {
            args.append("--")
            args.append(query.text.isEmpty ? "." : query.text)
        } else if matcher.tokens.isEmpty {
            args.append("--")
            args.append(".")
        } else {
            args.append("--fixed-strings")
            args.append("--")
            args.append(matcher.tokens[0])
        }

        for root in roots {
            args.append(root.path)
        }

        try streamNullDelimitedProcessOutput(
            executableURL: fdURL,
            arguments: args,
            allowedExitCodes: [0],
            searchID: searchID
        ) { rawToken in
            if self.registry.isCancelled(searchID) || emitter.hasReachedLimit {
                return false
            }
            let cleanedPath = Self.stripTrailingSlash(rawToken)
            guard !cleanedPath.isEmpty else { return true }
            let stdPath = Self.stripTrailingSlash(URL(fileURLWithPath: cleanedPath).standardizedFileURL.path)
            if emittedPaths.contains(stdPath) {
                return true
            }
            if !query.includeHidden && Self.hasHiddenRelativeComponent(path: stdPath, rootPrefixes: rootPrefixes) {
                return true
            }
            if Self.hasExcludedAncestorDirectory(path: stdPath, rootPrefixes: rootPrefixes, matcher: matcher) {
                return true
            }
            guard let item = try? DarwinDirectoryScanner.statItemSync(at: URL(fileURLWithPath: stdPath)) else {
                return true
            }
            let relDepth = Self.computeRelativeDepth(for: stdPath, rootPrefixes: rootPrefixes)
            if item.isDirectory && relDepth >= 2 && matcher.isExcludedDirectoryName(item.name) {
                return true
            }
            guard let score = Self.evaluateFilenameMatch(item: item, relativeDepth: relDepth, matcher: matcher) else {
                return true
            }
            emittedPaths.insert(stdPath)
            return emitter.push(SearchResult(item: item, score: score))
        }
    }

    // MARK: - 1B. `.filename` via Fast Native `getattrlistbulk` BFS (Zero Spotlight Dependency!)

    private func runNativeFilenameBFS(
        initialQueue: [QueueNode],
        initialVisitedDirectories: Set<VisitedDirKey>,
        maxDepth: Int?,
        matcher: PreparedMatcher,
        emittedPaths: inout Set<String>,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) throws {
        let query = matcher.query
        let uid = Darwin.getuid()
        let gid = Darwin.getgid()
        let needTags = (query.tagFilter != nil)

        var queue: [QueueNode] = initialQueue
        var head = 0
        var visitedDirectories = initialVisitedDirectories

        while head < queue.count {
            if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                break
            }
            let node = queue[head]
            head += 1

            if head >= 1_024 && head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }

            let path = node.url.path
            if path == "/dev" || path == "/System/Volumes/Data" {
                continue
            }

            guard let snapshot = try? DarwinDirectoryScanner.scanDirectorySync(
                at: node.url,
                includeHidden: query.includeHidden,
                readTags: needTags,
                currentUID: uid,
                currentGID: gid
            ) else {
                continue
            }

            let itemDepth = node.depth + 1
            let canDescend = (maxDepth == nil) || (itemDepth < maxDepth!)

            for item in snapshot.items {
                if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    return
                }

                let isExcludedDir = item.isDirectory && matcher.isExcludedDirectoryName(item.name)
                if isExcludedDir && itemDepth >= 2 {
                    continue
                }

                let stdPath = Self.stripTrailingSlash(item.url.standardizedFileURL.path)
                if !emittedPaths.contains(stdPath),
                   let score = Self.evaluateFilenameMatch(item: item, relativeDepth: itemDepth, matcher: matcher) {
                    emittedPaths.insert(stdPath)
                    if !emitter.push(SearchResult(item: item, score: score)) {
                        return
                    }
                }

                if canDescend && item.isDirectory && !item.isSymlink && !isExcludedDir {
                    if Self.shouldVisitDirectory(
                        atPath: item.url.path,
                        fallbackInode: item.inode,
                        visitedDirectories: &visitedDirectories
                    ) {
                        queue.append(QueueNode(url: item.url, depth: itemDepth))
                    }
                }
            }
        }
    }

    // MARK: - 2A. `.content` via `/opt/homebrew/bin/rg`

    private func runRipgrepContentSearch(
        rgURL: URL,
        roots: [URL],
        rootPrefixes: [String],
        maxDepth: Int?,
        matcher: PreparedMatcher,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) throws {
        let query = matcher.query
        var baseArgs: [String] = [
            "--null",
            "--line-number",
            "--no-heading",
            "--color=never",
            "--no-ignore",
            "--with-filename",
            "--max-filesize", "32M"
        ]
        if query.includeHidden {
            baseArgs.append("--hidden")
        }
        for dirName in matcher.normalizedExcludedList {
            // Escape glob metacharacters and match `<dir>/**` & `**/<dir>/**` relative to each `root`
            // (`currentDirectoryURL = root`, target `"."`) so `rg` excludes descendant directories ONLY
            // and can NEVER match ancestor path components above `root`!
            let escapedDir = Self.escapeGlobLiteral(dirName)
            baseArgs.append("--glob")
            baseArgs.append("!\(escapedDir)/**")
            baseArgs.append("--glob")
            baseArgs.append("!**/\(escapedDir)/**")
        }
        baseArgs.append(query.caseSensitive ? "--case-sensitive" : "--ignore-case")
        if !query.useRegex {
            baseArgs.append("--fixed-strings")
        }
        if let maxDepth {
            baseArgs.append("--max-depth")
            baseArgs.append(String(maxDepth))
        }
        baseArgs.append("-e")
        baseArgs.append(query.text)
        baseArgs.append("--")

        var itemCache: [String: FileItem?] = [:]
        var deferredError: Error?
        _ = rootPrefixes

        for root in roots {
            if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                break
            }

            let stdRootPath = Self.stripTrailingSlash(root.standardizedFileURL.path)
            let localPrefixes = Self.buildRootPrefixes(for: [root])

            var st = Darwin.stat()
            let statOK = stdRootPath.withCString { fstatat(AT_FDCWD, $0, &st, 0) == 0 }
            guard statOK else {
                let err = DarwinDirectoryScanner.mapErrno(Darwin.errno, for: root)
                deferredError = deferredError ?? err
                continue
            }
            let isDirRoot = (st.st_mode & S_IFMT) == S_IFDIR

            if isDirRoot {
                let canEnter = stdRootPath.withCString { Darwin.access($0, R_OK | X_OK) == 0 }
                if !canEnter {
                    let err = DarwinDirectoryScanner.mapErrno(Darwin.errno, for: root)
                    deferredError = deferredError ?? err
                    continue
                }
            } else {
                let canRead = stdRootPath.withCString { Darwin.access($0, R_OK) == 0 }
                if !canRead {
                    let err = DarwinDirectoryScanner.mapErrno(Darwin.errno, for: root)
                    deferredError = deferredError ?? err
                    continue
                }
            }

            let fileRootURL = URL(fileURLWithPath: stdRootPath, isDirectory: false)
            let parentDirPath = Self.stripTrailingSlash(fileRootURL.deletingLastPathComponent().path)
            let canEnterParent = !isDirRoot && parentDirPath.withCString { Darwin.access($0, X_OK) == 0 }
            let invocationArgs: [String]
            let workingDir: URL?
            let resolveBaseDirPath: String
            if isDirRoot {
                invocationArgs = baseArgs + ["."]
                workingDir = URL(fileURLWithPath: stdRootPath, isDirectory: true)
                resolveBaseDirPath = stdRootPath
            } else if canEnterParent {
                invocationArgs = baseArgs + ["./\(fileRootURL.lastPathComponent)"]
                workingDir = URL(fileURLWithPath: parentDirPath, isDirectory: true)
                resolveBaseDirPath = parentDirPath
            } else {
                invocationArgs = baseArgs + [stdRootPath]
                workingDir = nil
                resolveBaseDirPath = stdRootPath
            }

            do {
                try streamNewlineDelimitedProcessOutput(
                    executableURL: rgURL,
                    arguments: invocationArgs,
                    currentDirectoryURL: workingDir,
                    allowedExitCodes: [0, 1],
                    searchID: searchID
                ) { lineData in
                    if self.registry.isCancelled(searchID) || emitter.hasReachedLimit {
                        return false
                    }
                    guard let nulIndex = lineData.firstIndex(of: 0) else {
                        return true
                    }
                    let pathBytes = lineData[..<nulIndex]
                    let restBytes = lineData[lineData.index(after: nulIndex)...]
                    guard let colonIndex = restBytes.firstIndex(of: 0x3A) else {
                        return true
                    }
                    let lineNumBytes = restBytes[..<colonIndex]
                    let previewBytes = restBytes[restBytes.index(after: colonIndex)...]

                    guard let rawFilePath = String(bytes: pathBytes, encoding: .utf8),
                          let lineNumStr = String(bytes: lineNumBytes, encoding: .utf8),
                          let lineNum = Int(lineNumStr) else {
                        return true
                    }

                    let filePath: String
                    if rawFilePath.hasPrefix("/") {
                        filePath = rawFilePath
                    } else {
                        let rel = rawFilePath.hasPrefix("./")
                            ? String(rawFilePath.dropFirst(2))
                            : (rawFilePath == "." ? "" : rawFilePath)
                        if rel.isEmpty {
                            filePath = resolveBaseDirPath
                        } else if resolveBaseDirPath == "/" {
                            filePath = "/\(rel)"
                        } else {
                            filePath = "\(resolveBaseDirPath)/\(rel)"
                        }
                    }

                    if !query.includeHidden && Self.hasHiddenRelativeComponent(path: filePath, rootPrefixes: localPrefixes) {
                        return true
                    }
                    if Self.hasExcludedAncestorDirectory(path: filePath, rootPrefixes: localPrefixes, matcher: matcher) {
                        return true
                    }

                    let resolvedItem: FileItem?
                    if let cached = itemCache[filePath] {
                        resolvedItem = cached
                    } else {
                        let statted = try? DarwinDirectoryScanner.statItemSync(at: URL(fileURLWithPath: filePath))
                        let validated = statted.flatMap { Self.passesAttributeFilters(item: $0, matcher: matcher, requireRegularFile: true) ? $0 : nil }
                        itemCache[filePath] = validated
                        resolvedItem = validated
                    }

                    guard let item = resolvedItem else {
                        return true
                    }

                    let rawPreview = String(decoding: previewBytes, as: UTF8.self)
                        .trimmingCharacters(in: .newlines)
                    let preview = rawPreview.count > 240 ? String(rawPreview.prefix(240)) : rawPreview
                    let score = Self.scoreContentMatch(item: item, preview: preview, matcher: matcher)

                    let result = SearchResult(
                        item: item,
                        matchedLineNumber: lineNum,
                        matchedLinePreview: preview,
                        score: score
                    )
                    return emitter.push(result)
                }
            } catch {
                deferredError = deferredError ?? error
            }
        }

        if let deferredError, !registry.isCancelled(searchID) && !emitter.hasReachedLimit {
            emitter.flush()
            throw deferredError
        }
    }

    // MARK: - 2B. `.content` Native Swift File-Reader Fallback

    private func runNativeContentSearch(
        roots: [URL],
        maxDepth: Int?,
        matcher: PreparedMatcher,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) throws {
        let query = matcher.query
        let uid = Darwin.getuid()
        let gid = Darwin.getgid()
        let needTags = (query.tagFilter != nil)

        var queue: [QueueNode] = roots.map { QueueNode(url: $0, depth: 0) }
        var head = 0
        var deferredError: Error?
        var visitedDirectories = Set<VisitedDirKey>()
        for root in roots {
            var rootStat = Darwin.stat()
            if root.path.withCString({ fstatat(AT_FDCWD, $0, &rootStat, 0) == 0 }),
               (rootStat.st_mode & S_IFMT) == S_IFDIR,
               rootStat.st_ino != 0 {
                visitedDirectories.insert(VisitedDirKey(dev: rootStat.st_dev, ino: rootStat.st_ino))
            }
        }

        while head < queue.count {
            if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                break
            }
            let node = queue[head]
            head += 1

            let snapshot: DirectorySnapshot
            if node.depth == 0 {
                var rootSt = Darwin.stat()
                let statOK = node.url.path.withCString { fstatat(AT_FDCWD, $0, &rootSt, 0) == 0 }
                guard statOK else {
                    let err = DarwinDirectoryScanner.mapErrno(Darwin.errno, for: node.url)
                    deferredError = deferredError ?? err
                    continue
                }
                let rootMode = rootSt.st_mode & S_IFMT
                if rootMode == S_IFREG {
                    let canRead = node.url.path.withCString { Darwin.access($0, R_OK) == 0 }
                    if !canRead {
                        let err = DarwinDirectoryScanner.mapErrno(Darwin.errno, for: node.url)
                        deferredError = deferredError ?? err
                        continue
                    }
                    do {
                        let fileItem = try DarwinDirectoryScanner.statItemSync(
                            at: node.url,
                            currentUID: uid,
                            currentGID: gid
                        )
                        if !scanNativeRegularFileContent(
                            item: fileItem,
                            matcher: matcher,
                            searchID: searchID,
                            emitter: &emitter
                        ) {
                            return
                        }
                    } catch {
                        deferredError = deferredError ?? error
                    }
                    continue
                }
                guard rootMode == S_IFDIR else {
                    continue
                }
                do {
                    let canTraverse = node.url.path.withCString { Darwin.access($0, R_OK | X_OK) == 0 }
                    if !canTraverse {
                        throw DarwinDirectoryScanner.mapErrno(Darwin.errno, for: node.url)
                    }
                    snapshot = try DarwinDirectoryScanner.scanDirectorySync(
                        at: node.url,
                        includeHidden: query.includeHidden,
                        readTags: needTags,
                        currentUID: uid,
                        currentGID: gid
                    )
                } catch {
                    deferredError = deferredError ?? error
                    continue
                }
            } else {
                guard let childSnapshot = try? DarwinDirectoryScanner.scanDirectorySync(
                    at: node.url,
                    includeHidden: query.includeHidden,
                    readTags: needTags,
                    currentUID: uid,
                    currentGID: gid
                ) else {
                    continue
                }
                snapshot = childSnapshot
            }

            let canDescend = (maxDepth == nil) || (node.depth + 1 < maxDepth!)

            for item in snapshot.items {
                if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    return
                }
                if item.isDirectory {
                    if canDescend && !item.isSymlink && !matcher.isExcludedDirectoryName(item.name) {
                        if Self.shouldVisitDirectory(
                            atPath: item.url.path,
                            fallbackInode: item.inode,
                            visitedDirectories: &visitedDirectories
                        ) {
                            queue.append(QueueNode(url: item.url, depth: node.depth + 1))
                        }
                    }
                    continue
                }
                guard !item.isSymlink else {
                    continue
                }
                if !scanNativeRegularFileContent(
                    item: item,
                    matcher: matcher,
                    searchID: searchID,
                    emitter: &emitter
                ) {
                    return
                }
            }
        }

        if let deferredError, !registry.isCancelled(searchID) && !emitter.hasReachedLimit {
            emitter.flush()
            throw deferredError
        }
    }

    /// Scans a single regular `FileItem` for content line matches using bounded chunked I/O
    /// and line-by-line streaming (never loading the entire file into a `[Substring]` array);
    /// returns `false` when cancelled or `maxResults` reached.
    private func scanNativeRegularFileContent(
        item: FileItem,
        matcher: PreparedMatcher,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) -> Bool {
        guard !item.isDirectory,
              item.logicalSize > 0,
              item.logicalSize <= Self.maxNativeContentFileBytes,
              Self.passesAttributeFilters(item: item, matcher: matcher, requireRegularFile: true) else {
            return true
        }

        let fd = item.url.path.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else {
            return true
        }
        defer {
            _ = Darwin.close(fd)
        }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              Int64(st.st_size) <= Self.maxNativeContentFileBytes else {
            return true
        }

        let maxLineBytes = Self.maxNativeLineBufferBytes
        let overlapBytes = min(maxLineBytes / 4, max(256, matcher.query.text.utf8.count * 2))

        var lineBuf: [UInt8] = []
        lineBuf.reserveCapacity(min(4_096, maxLineBytes))
        var lineNumber = 1
        var matchedCurrentLine = false
        var probedBinaryBytes = 0
        var shouldContinue = true

        func evaluateLineSegment(_ bytes: [UInt8], trimCR: Bool, isOversizedSegment: Bool) -> Bool {
            if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                return false
            }
            guard !bytes.isEmpty else { return true }
            let slice: ArraySlice<UInt8> = (trimCR && bytes.last == 0x0D) ? bytes.dropLast() : bytes[...]
            guard !slice.isEmpty else { return true }

            let lineStr: String
            if isOversizedSegment {
                lineStr = String(decoding: slice, as: UTF8.self)
            } else if let valid = String(bytes: slice, encoding: .utf8) {
                lineStr = valid
            } else {
                return true
            }

            if Self.matchesContentLine(lineStr, matcher: matcher) {
                matchedCurrentLine = true
                let preview = Self.extractBoundedLinePreview(from: lineStr, matcher: matcher, limit: 240)
                let score = Self.scoreContentMatch(item: item, preview: preview, matcher: matcher)
                let res = SearchResult(
                    item: item,
                    matchedLineNumber: lineNumber,
                    matchedLinePreview: preview,
                    score: score
                )
                return emitter.push(res)
            }
            return true
        }

        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Self.nativeReadChunkBytes) { readBuf in
            guard let base = readBuf.baseAddress else { return }
            while shouldContinue {
                if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    shouldContinue = false
                    break
                }
                let n = Darwin.read(fd, base, readBuf.count)
                if n < 0 {
                    let err = Darwin.errno
                    if err == EINTR { continue }
                    break
                }
                if n == 0 {
                    break
                }

                // Binary file sniff across the first 4,096 bytes before doing line parsing
                if probedBinaryBytes < 4_096 {
                    let probeLen = min(n, 4_096 - probedBinaryBytes)
                    for i in 0..<probeLen where base[i] == 0 {
                        return
                    }
                    probedBinaryBytes += probeLen
                }

                var pos = 0
                while pos < n {
                    var nlPos = pos
                    while nlPos < n && base[nlPos] != 0x0A {
                        nlPos += 1
                    }

                    if !matchedCurrentLine {
                        var segPos = pos
                        while segPos < nlPos {
                            let room = maxLineBytes - lineBuf.count
                            let avail = nlPos - segPos
                            if avail <= room {
                                lineBuf.append(contentsOf: UnsafeBufferPointer(start: base + segPos, count: avail))
                                segPos = nlPos
                            } else {
                                if room > 0 {
                                    lineBuf.append(contentsOf: UnsafeBufferPointer(start: base + segPos, count: room))
                                    segPos += room
                                }
                                if !evaluateLineSegment(lineBuf, trimCR: false, isOversizedSegment: true) {
                                    shouldContinue = false
                                    return
                                }
                                if matchedCurrentLine {
                                    lineBuf.removeAll(keepingCapacity: true)
                                    break
                                }
                                // Keep a bounded overlap tail so matches straddling the 64 KB window are still detected
                                let keepCount = min(overlapBytes, lineBuf.count)
                                if keepCount > 0 {
                                    var tailStart = lineBuf.count - keepCount
                                    // Advance past any UTF-8 continuation bytes (`10xxxxxx`)
                                    var skip = 0
                                    while skip < 3 && tailStart < lineBuf.count && (lineBuf[tailStart] & 0xC0) == 0x80 {
                                        tailStart += 1
                                        skip += 1
                                    }
                                    if tailStart < lineBuf.count {
                                        let tail = Array(lineBuf[tailStart...])
                                        lineBuf.removeAll(keepingCapacity: true)
                                        lineBuf.append(contentsOf: tail)
                                    } else {
                                        lineBuf.removeAll(keepingCapacity: true)
                                    }
                                } else {
                                    lineBuf.removeAll(keepingCapacity: true)
                                }
                            }
                        }
                    }

                    if nlPos < n {
                        // Complete line reached
                        if !matchedCurrentLine && !lineBuf.isEmpty {
                            if !evaluateLineSegment(lineBuf, trimCR: true, isOversizedSegment: false) {
                                shouldContinue = false
                                return
                            }
                        }
                        lineBuf.removeAll(keepingCapacity: true)
                        matchedCurrentLine = false
                        lineNumber += 1
                        pos = nlPos + 1
                    } else {
                        break
                    }
                }
            }
        }

        if !shouldContinue {
            return false
        }

        if !matchedCurrentLine && !lineBuf.isEmpty {
            if !evaluateLineSegment(lineBuf, trimCR: true, isOversizedSegment: false) {
                return false
            }
        }

        return !registry.isCancelled(searchID) && !emitter.hasReachedLimit
    }

    private static func extractBoundedLinePreview(
        from line: String,
        matcher: PreparedMatcher,
        limit: Int
    ) -> String {
        guard line.count > limit else { return line }
        if !matcher.query.useRegex, !matcher.query.text.isEmpty {
            let options: String.CompareOptions = matcher.query.caseSensitive ? [] : [.caseInsensitive]
            if let range = line.range(of: matcher.query.text, options: options) {
                let distToStart = line.distance(from: line.startIndex, to: range.lowerBound)
                if distToStart >= limit {
                    let contextBefore = min(distToStart, 40)
                    let startIdx = line.index(range.lowerBound, offsetBy: -contextBefore)
                    let slice = line[startIdx...]
                    return String(slice.prefix(limit))
                }
            }
        }
        return String(line.prefix(limit))
    }

    // MARK: - 3. `.spotlight` via `/usr/bin/mdfind -onlyin <root>`

    private func runSpotlightSearch(
        mdfindURL: URL,
        roots: [URL],
        maxDepth: Int?,
        matcher: PreparedMatcher,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) throws {
        let query = matcher.query
        let predicate = Self.buildSpotlightQueryPredicate(for: query)

        for root in roots {
            if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                break
            }

            var args: [String] = ["-0"]
            if root.path != "/" {
                args.append("-onlyin")
                args.append(root.path)
            }
            args.append(predicate)

            let localPrefixes = Self.buildRootPrefixes(for: [root])
            let resolvedRootRealPath = Self.stripTrailingSlash(root.resolvingSymlinksInPath().path)
            let stdRootPath = Self.stripTrailingSlash(root.standardizedFileURL.path)

            try streamNullDelimitedProcessOutput(
                executableURL: mdfindURL,
                arguments: args,
                allowedExitCodes: [0, 1],
                searchID: searchID
            ) { rawPath in
                if self.registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    return false
                }
                let cleaned = Self.stripTrailingSlash(rawPath)
                guard !cleaned.isEmpty,
                      cleaned != stdRootPath,
                      cleaned != resolvedRootRealPath else {
                    return true
                }

                let relDepth = Self.computeRelativeDepth(for: cleaned, rootPrefixes: localPrefixes)
                if let maxDepth, relDepth > maxDepth {
                    return true
                }

                if !query.includeHidden && Self.hasHiddenRelativeComponent(path: cleaned, rootPrefixes: localPrefixes) {
                    return true
                }

                if Self.hasExcludedAncestorDirectory(path: cleaned, rootPrefixes: localPrefixes, matcher: matcher) {
                    return true
                }

                guard let item = try? DarwinDirectoryScanner.statItemSync(at: URL(fileURLWithPath: cleaned)) else {
                    return true
                }

                if item.isDirectory && matcher.isExcludedDirectoryName(item.name) {
                    return true
                }

                if query.useRegex {
                    guard let score = Self.evaluateFilenameMatch(item: item, relativeDepth: relDepth, matcher: matcher) else {
                        return true
                    }
                    return emitter.push(SearchResult(item: item, score: score))
                } else {
                    let requireFile = (query.minSizeBytes != nil || query.maxSizeBytes != nil)
                    guard Self.passesAttributeFilters(item: item, matcher: matcher, requireRegularFile: requireFile) else {
                        return true
                    }
                    let score = Self.scoreFilenameRelevance(
                        name: item.name,
                        stem: item.stem,
                        isDirectory: item.isDirectory,
                        relativeDepth: relDepth,
                        matcher: matcher
                    )
                    return emitter.push(SearchResult(item: item, score: score))
                }
            }
        }
    }

    // MARK: - Streaming Subprocess Pipe Readers (Executed Exclusively on GCD `executionQueue`)

    private func streamNullDelimitedProcessOutput(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        allowedExitCodes: Set<Int32> = [0],
        searchID: UUID,
        onRecord: (String) -> Bool
    ) throws {
        try streamDelimitedProcessBytes(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            delimiter: 0x00,
            maxRecordBytes: Self.maxNullDelimitedRecordBytes,
            truncateOversizedRecords: false,
            allowedExitCodes: allowedExitCodes,
            searchID: searchID
        ) { slice in
            guard !slice.isEmpty, let str = String(bytes: slice, encoding: .utf8) else {
                return true
            }
            return onRecord(str)
        }
    }

    private func streamNewlineDelimitedProcessOutput(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        allowedExitCodes: Set<Int32> = [0],
        searchID: UUID,
        onLine: (ArraySlice<UInt8>) -> Bool
    ) throws {
        try streamDelimitedProcessBytes(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            delimiter: 0x0A,
            maxRecordBytes: Self.maxRipgrepLineBufferBytes,
            truncateOversizedRecords: true,
            allowedExitCodes: allowedExitCodes,
            searchID: searchID,
            onToken: onLine
        )
    }

    private func streamDelimitedProcessBytes(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        delimiter: UInt8,
        maxRecordBytes: Int,
        truncateOversizedRecords: Bool,
        allowedExitCodes: Set<Int32>,
        searchID: UUID,
        onToken: (ArraySlice<UInt8>) -> Bool
    ) throws {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe

        guard registry.attachProcess(process, for: searchID) else {
            return
        }

        try process.run()

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let effectiveCap = max(512, maxRecordBytes)
        var pending: [UInt8] = []
        pending.reserveCapacity(min(8_192, effectiveCap))
        var recordExceededLimit = false
        var stoppedEarly = false

        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32_768) { readBuf in
            guard let base = readBuf.baseAddress else { return }
            while true {
                if registry.isCancelled(searchID) {
                    stoppedEarly = true
                    break
                }
                let n = Darwin.read(readFD, base, readBuf.count)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 {
                    break
                }

                var pos = 0
                while pos < n {
                    var delimPos = pos
                    while delimPos < n && base[delimPos] != delimiter {
                        delimPos += 1
                    }

                    let segLen = delimPos - pos
                    if segLen > 0 && !recordExceededLimit {
                        let room = effectiveCap - pending.count
                        if segLen <= room {
                            pending.append(contentsOf: UnsafeBufferPointer(start: base + pos, count: segLen))
                        } else {
                            if truncateOversizedRecords && room > 0 {
                                pending.append(contentsOf: UnsafeBufferPointer(start: base + pos, count: room))
                            } else if !truncateOversizedRecords {
                                pending.removeAll(keepingCapacity: true)
                            }
                            recordExceededLimit = true
                        }
                    }

                    if delimPos < n {
                        if !recordExceededLimit || truncateOversizedRecords {
                            if !onToken(pending[...]) {
                                stoppedEarly = true
                                break
                            }
                        }
                        pending.removeAll(keepingCapacity: true)
                        recordExceededLimit = false
                        pos = delimPos + 1
                    } else {
                        break
                    }
                }

                if stoppedEarly {
                    break
                }
            }
        }

        if !stoppedEarly && !pending.isEmpty && !registry.isCancelled(searchID) {
            if !recordExceededLimit || truncateOversizedRecords {
                _ = onToken(pending[...])
            }
        }

        if (stoppedEarly || registry.isCancelled(searchID)) && process.isRunning {
            process.terminate()
        }
        try? stdoutPipe.fileHandleForReading.close()
        process.waitUntilExit()

        if !stoppedEarly && !registry.isCancelled(searchID) {
            let status = process.terminationStatus
            if !allowedExitCodes.contains(status) && process.terminationReason == .exit {
                throw FinderPlusError.ioFailure(
                    "\(executableURL.lastPathComponent) exited with status \(status)"
                )
            }
        }
    }

    // MARK: - Filter Validation & Relevance Scoring

    private static func passesAttributeFilters(
        item: FileItem,
        matcher: PreparedMatcher,
        requireRegularFile: Bool
    ) -> Bool {
        let q = matcher.query
        if !q.includeHidden && item.isHidden {
            return false
        }
        let needsFile = requireRegularFile || q.minSizeBytes != nil || q.maxSizeBytes != nil
        if needsFile && item.isDirectory {
            return false
        }
        if !matcher.normalizedExtensions.isEmpty {
            if item.ext.isEmpty || !matcher.normalizedExtensions.contains(item.ext.lowercased()) {
                return false
            }
        }
        if let minBytes = q.minSizeBytes, item.logicalSize < minBytes {
            return false
        }
        if let maxBytes = q.maxSizeBytes, item.logicalSize > maxBytes {
            return false
        }
        if let after = q.modifiedAfter, item.modificationDate < after {
            return false
        }
        if let before = q.modifiedBefore, item.modificationDate > before {
            return false
        }
        if let tagFilter = q.tagFilter {
            let tags = item.finderTags.isEmpty
                ? DarwinDirectoryScanner.readFinderTags(atPath: item.url.path)
                : item.finderTags
            let matchesTag = tags.contains { candidate in
                if tagFilter.color != .none && candidate.color == tagFilter.color {
                    return true
                }
                return candidate.name.caseInsensitiveCompare(tagFilter.name) == .orderedSame
            }
            if !matchesTag {
                return false
            }
        }
        return true
    }

    private static func evaluateFilenameMatch(
        item: FileItem,
        relativeDepth: Int,
        matcher: PreparedMatcher
    ) -> Double? {
        guard passesAttributeFilters(item: item, matcher: matcher, requireRegularFile: false) else {
            return nil
        }

        let q = matcher.query
        if q.text.isEmpty {
            return applyDepthAndFolderPriority(
                baseScore: 50.0,
                relativeDepth: relativeDepth,
                isDirectory: item.isDirectory,
                isPrefixOrExact: true
            )
        }

        let name = item.name
        if let regex = matcher.regex {
            let nsRange = NSRange(name.startIndex..<name.endIndex, in: name)
            guard let firstMatch = regex.firstMatch(in: name, options: [], range: nsRange) else {
                return nil
            }
            let base: Double
            let isPrefix: Bool
            if firstMatch.range.location == 0 && firstMatch.range.length == nsRange.length {
                base = 95.0
                isPrefix = true
            } else if firstMatch.range.location == 0 {
                base = 80.0
                isPrefix = true
            } else {
                base = 65.0
                isPrefix = false
            }
            return applyDepthAndFolderPriority(
                baseScore: base,
                relativeDepth: relativeDepth,
                isDirectory: item.isDirectory,
                isPrefixOrExact: isPrefix
            )
        }

        if q.caseSensitive {
            for tok in matcher.tokens where !name.contains(tok) {
                return nil
            }
        } else {
            let lowerName = name.lowercased()
            for tok in matcher.loweredTokens where !lowerName.contains(tok) {
                return nil
            }
        }

        return scoreFilenameRelevance(
            name: name,
            stem: item.stem,
            isDirectory: item.isDirectory,
            relativeDepth: relativeDepth,
            matcher: matcher
        )
    }

    private static func scoreFilenameRelevance(
        name: String,
        stem: String,
        isDirectory: Bool,
        relativeDepth: Int,
        matcher: PreparedMatcher
    ) -> Double {
        let rawText = matcher.query.text
        if rawText.isEmpty {
            return applyDepthAndFolderPriority(
                baseScore: 50.0,
                relativeDepth: relativeDepth,
                isDirectory: isDirectory,
                isPrefixOrExact: true
            )
        }

        let lowerName = name.lowercased()
        let lowerStem = stem.lowercased()
        let base: Double
        if name == rawText {
            base = 100.0
        } else if lowerName == matcher.loweredText {
            base = 96.0
        } else if stem == rawText {
            base = 93.0
        } else if lowerStem == matcher.loweredText {
            base = 90.0
        } else if lowerName.hasPrefix(matcher.loweredText) {
            let penalty = min(15.0, Double(max(0, name.count - rawText.count)) * 0.25)
            base = 85.0 - penalty
        } else if lowerName.contains(matcher.loweredText) {
            let penalty = min(15.0, Double(max(0, name.count - rawText.count)) * 0.2)
            base = 72.0 - penalty
        } else {
            base = 60.0
        }

        let isPrefixOrExact = matcher.query.caseSensitive
            ? (name.hasPrefix(rawText) || stem == rawText)
            : (lowerName.hasPrefix(matcher.loweredText) || lowerStem == matcher.loweredText)

        return applyDepthAndFolderPriority(
            baseScore: base,
            relativeDepth: relativeDepth,
            isDirectory: isDirectory,
            isPrefixOrExact: isPrefixOrExact
        )
    }

    @inline(__always)
    private static func applyDepthAndFolderPriority(
        baseScore: Double,
        relativeDepth: Int,
        isDirectory: Bool,
        isPrefixOrExact: Bool
    ) -> Double {
        let adjustment: Double
        if relativeDepth == 1 {
            adjustment = 30.0 + ((isDirectory && isPrefixOrExact) ? 6.0 : 0.0)
        } else if relativeDepth == 2 {
            adjustment = 15.0 + ((isDirectory && isPrefixOrExact) ? 3.0 : 0.0)
        } else {
            let penalty = min(18.0, Double(max(0, relativeDepth - 2)) * 2.0)
            adjustment = -penalty
        }
        return max(1.0, baseScore + adjustment)
    }

    private static func matchesContentLine(_ line: String, matcher: PreparedMatcher) -> Bool {
        if let regex = matcher.regex {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            return regex.firstMatch(in: line, options: [], range: range) != nil
        }
        if matcher.query.caseSensitive {
            return line.contains(matcher.query.text)
        }
        return line.lowercased().contains(matcher.loweredText)
    }

    private static func scoreContentMatch(
        item: FileItem,
        preview: String,
        matcher: PreparedMatcher
    ) -> Double {
        var base = 75.0
        if !matcher.query.text.isEmpty && preview.contains(matcher.query.text) {
            base += 10.0
        }
        if !matcher.loweredText.isEmpty && item.name.lowercased().contains(matcher.loweredText) {
            base += 10.0
        }
        return min(100.0, base)
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func buildRootPrefixes(for roots: [URL]) -> [String] {
        var set = Set<String>()
        for root in roots {
            let stdPath = stripTrailingSlash(root.standardizedFileURL.path)
            set.insert(stdPath == "/" ? "/" : (stdPath + "/"))
            let realPath = stripTrailingSlash(root.resolvingSymlinksInPath().path)
            set.insert(realPath == "/" ? "/" : (realPath + "/"))
        }
        return set.sorted { $0.utf8.count > $1.utf8.count }
    }

    private static func relativeSubpath(for cleanedPath: String, rootPrefixes: [String]) -> Substring? {
        for prefix in rootPrefixes where cleanedPath.hasPrefix(prefix) {
            let sub = cleanedPath.dropFirst(prefix.count)
            if !sub.isEmpty {
                return sub
            }
        }
        return nil
    }

    private static func computeRelativeDepth(for cleanedPath: String, rootPrefixes: [String]) -> Int {
        guard let sub = relativeSubpath(for: cleanedPath, rootPrefixes: rootPrefixes) else {
            return 1
        }
        var slashes = 0
        for byte in sub.utf8 where byte == 0x2F {
            slashes += 1
        }
        return slashes + 1
    }

    private static func escapeGlobLiteral(_ raw: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(raw.count + 4)
        for ch in raw {
            switch ch {
            case "\\", "*", "?", "[", "]", "{", "}", "!", "#":
                escaped.append("\\")
                escaped.append(ch)
            default:
                escaped.append(ch)
            }
        }
        return escaped
    }

    @inline(__always)
    private static func shouldVisitDirectory(
        atPath path: String,
        fallbackInode: UInt64,
        visitedDirectories: inout Set<VisitedDirKey>
    ) -> Bool {
        var st = Darwin.stat()
        if path.withCString({ Darwin.lstat($0, &st) == 0 }) {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                return false
            }
            if st.st_ino != 0 {
                return visitedDirectories.insert(VisitedDirKey(dev: st.st_dev, ino: st.st_ino)).inserted
            }
        }
        if fallbackInode == 0 {
            return true
        }
        return visitedDirectories.insert(VisitedDirKey(dev: 0, ino: fallbackInode)).inserted
    }

    private static func hasExcludedAncestorDirectory(
        path: String,
        rootPrefixes: [String],
        matcher: PreparedMatcher
    ) -> Bool {
        guard !matcher.excludedExactSet.isEmpty,
              let sub = relativeSubpath(for: path, rootPrefixes: rootPrefixes) else {
            return false
        }
        let parts = sub.split(separator: "/")
        guard parts.count >= 2 else { return false }
        for comp in parts.dropLast() where matcher.isExcludedDirectoryName(String(comp)) {
            return true
        }
        return false
    }

    private static func hasHiddenRelativeComponent(path: String, rootPrefixes: [String]) -> Bool {
        if let rel = relativeSubpath(for: path, rootPrefixes: rootPrefixes) {
            for comp in rel.split(separator: "/") where comp.hasPrefix(".") {
                return true
            }
            return false
        }
        return URL(fileURLWithPath: path).lastPathComponent.hasPrefix(".")
    }
}
