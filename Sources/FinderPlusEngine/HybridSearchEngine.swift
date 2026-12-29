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
        registry.cancelAll()
    }

    public func search(_ query: SearchQuery) -> AsyncThrowingStream<[SearchResult], Error> {
        let searchID = UUID()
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

    private struct PreparedMatcher {
        let query: SearchQuery
        let normalizedExtensions: Set<String>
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

        let matcher = try PreparedMatcher(query: query)
        let (roots, maxDepth) = resolveRootsAndDepth(for: query)
        let existingRoots = roots.filter { root in
            var st = Darwin.stat()
            return root.path.withCString { fstatat(AT_FDCWD, $0, &st, 0) == 0 }
        }
        if existingRoots.isEmpty {
            return
        }

        var emitter = BatchEmitter(maxResults: query.maxResults, continuation: continuation)

        switch query.mode {
        case .filename:
            if !preferNativeFallbacks, let fdURL = fdExecutableURL {
                try runFdFilenameSearch(
                    fdURL: fdURL,
                    roots: existingRoots,
                    maxDepth: maxDepth,
                    matcher: matcher,
                    searchID: searchID,
                    emitter: &emitter
                )
            } else {
                try runNativeFilenameBFS(
                    roots: existingRoots,
                    maxDepth: maxDepth,
                    matcher: matcher,
                    searchID: searchID,
                    emitter: &emitter
                )
            }

        case .content:
            guard !query.text.isEmpty else { return }
            if !preferNativeFallbacks, let rgURL = rgExecutableURL {
                try runRipgrepContentSearch(
                    rgURL: rgURL,
                    roots: existingRoots,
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
                try runNativeFilenameBFS(
                    roots: existingRoots,
                    maxDepth: maxDepth,
                    matcher: matcher,
                    searchID: searchID,
                    emitter: &emitter
                )
            }
        }

        emitter.flush()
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

    // MARK: - 1A. `.filename` via `/opt/homebrew/bin/fd`

    private func runFdFilenameSearch(
        fdURL: URL,
        roots: [URL],
        maxDepth: Int?,
        matcher: PreparedMatcher,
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
        if let maxDepth {
            args.append("--max-depth")
            args.append(String(maxDepth))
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
            searchID: searchID
        ) { rawToken in
            if self.registry.isCancelled(searchID) || emitter.hasReachedLimit {
                return false
            }
            let cleanedPath = Self.stripTrailingSlash(rawToken)
            guard !cleanedPath.isEmpty else { return true }
            if !query.includeHidden && Self.hasHiddenRelativeComponent(path: cleanedPath, roots: roots) {
                return true
            }
            guard let item = try? DarwinDirectoryScanner.statItemSync(at: URL(fileURLWithPath: cleanedPath)) else {
                return true
            }
            guard let score = Self.evaluateFilenameMatch(item: item, matcher: matcher) else {
                return true
            }
            return emitter.push(SearchResult(item: item, score: score))
        }
    }

    // MARK: - 1B. `.filename` via Fast Native `getattrlistbulk` BFS (Zero Spotlight Dependency!)

    private func runNativeFilenameBFS(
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

        struct QueueNode {
            let url: URL
            let depth: Int
        }

        var queue: [QueueNode] = roots.map { QueueNode(url: $0, depth: 0) }
        var head = 0
        var visitedInodes = Set<UInt64>()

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

            let canDescend = (maxDepth == nil) || (node.depth + 1 < maxDepth!)

            for item in snapshot.items {
                if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    return
                }

                if let score = Self.evaluateFilenameMatch(item: item, matcher: matcher) {
                    if !emitter.push(SearchResult(item: item, score: score)) {
                        return
                    }
                }

                if canDescend && item.isDirectory && !item.isSymlink {
                    if item.inode == 0 || visitedInodes.insert(item.inode).inserted {
                        queue.append(QueueNode(url: item.url, depth: node.depth + 1))
                    }
                }
            }
        }
    }

    // MARK: - 2A. `.content` via `/opt/homebrew/bin/rg`

    private func runRipgrepContentSearch(
        rgURL: URL,
        roots: [URL],
        maxDepth: Int?,
        matcher: PreparedMatcher,
        searchID: UUID,
        emitter: inout BatchEmitter
    ) throws {
        let query = matcher.query
        var args: [String] = [
            "--null",
            "--line-number",
            "--no-heading",
            "--color=never",
            "--no-ignore",
            "--with-filename"
        ]
        if query.includeHidden {
            args.append("--hidden")
            args.append("--glob")
            args.append("!.git/*")
        }
        args.append(query.caseSensitive ? "--case-sensitive" : "--ignore-case")
        if !query.useRegex {
            args.append("--fixed-strings")
        }
        if let maxDepth {
            args.append("--max-depth")
            args.append(String(maxDepth))
        }
        args.append("-e")
        args.append(query.text)
        args.append("--")
        for root in roots {
            args.append(root.path)
        }

        var itemCache: [String: FileItem?] = [:]

        try streamNewlineDelimitedProcessOutput(
            executableURL: rgURL,
            arguments: args,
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

            guard let filePath = String(bytes: pathBytes, encoding: .utf8),
                  let lineNumStr = String(bytes: lineNumBytes, encoding: .utf8),
                  let lineNum = Int(lineNumStr) else {
                return true
            }

            if !query.includeHidden && Self.hasHiddenRelativeComponent(path: filePath, roots: roots) {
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

        struct QueueNode {
            let url: URL
            let depth: Int
        }

        var queue: [QueueNode] = roots.map { QueueNode(url: $0, depth: 0) }
        var head = 0

        while head < queue.count {
            if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                break
            }
            let node = queue[head]
            head += 1

            guard let snapshot = try? DarwinDirectoryScanner.scanDirectorySync(
                at: node.url,
                includeHidden: query.includeHidden,
                readTags: needTags,
                currentUID: uid,
                currentGID: gid
            ) else {
                continue
            }

            let canDescend = (maxDepth == nil) || (node.depth + 1 < maxDepth!)

            for item in snapshot.items {
                if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    return
                }
                if item.isDirectory {
                    if canDescend && !item.isSymlink && item.name != ".git" {
                        queue.append(QueueNode(url: item.url, depth: node.depth + 1))
                    }
                    continue
                }
                guard !item.isSymlink,
                      item.logicalSize > 0,
                      item.logicalSize <= Self.maxNativeContentFileBytes,
                      Self.passesAttributeFilters(item: item, matcher: matcher, requireRegularFile: true) else {
                    continue
                }

                guard let data = try? Data(contentsOf: item.url, options: [.mappedIfSafe]) else {
                    continue
                }
                let probeCount = min(4_096, data.count)
                if data.prefix(probeCount).contains(0) {
                    continue
                }
                guard let content = String(data: data, encoding: .utf8) else {
                    continue
                }

                var lineNumber = 0
                for lineSub in content.split(separator: "\n", omittingEmptySubsequences: false) {
                    lineNumber += 1
                    if registry.isCancelled(searchID) || emitter.hasReachedLimit {
                        return
                    }
                    let line = lineSub.hasSuffix("\r") ? String(lineSub.dropLast()) : String(lineSub)
                    if Self.matchesContentLine(line, matcher: matcher) {
                        let preview = line.count > 240 ? String(line.prefix(240)) : line
                        let score = Self.scoreContentMatch(item: item, preview: preview, matcher: matcher)
                        let res = SearchResult(
                            item: item,
                            matchedLineNumber: lineNumber,
                            matchedLinePreview: preview,
                            score: score
                        )
                        if !emitter.push(res) {
                            return
                        }
                    }
                }
            }
        }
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

            let rootPrefix = root.path.hasSuffix("/") ? root.path : (root.path + "/")

            try streamNullDelimitedProcessOutput(
                executableURL: mdfindURL,
                arguments: args,
                searchID: searchID
            ) { rawPath in
                if self.registry.isCancelled(searchID) || emitter.hasReachedLimit {
                    return false
                }
                let cleaned = Self.stripTrailingSlash(rawPath)
                guard !cleaned.isEmpty, cleaned != root.path else { return true }

                if let maxDepth, maxDepth == 1 {
                    if cleaned.hasPrefix(rootPrefix) {
                        let rel = cleaned.dropFirst(rootPrefix.count)
                        if rel.contains("/") {
                            return true
                        }
                    }
                }

                if !query.includeHidden && Self.hasHiddenRelativeComponent(path: cleaned, roots: [root]) {
                    return true
                }

                guard let item = try? DarwinDirectoryScanner.statItemSync(at: URL(fileURLWithPath: cleaned)) else {
                    return true
                }

                if query.useRegex {
                    guard let score = Self.evaluateFilenameMatch(item: item, matcher: matcher) else {
                        return true
                    }
                    return emitter.push(SearchResult(item: item, score: score))
                } else {
                    let requireFile = (query.minSizeBytes != nil || query.maxSizeBytes != nil)
                    guard Self.passesAttributeFilters(item: item, matcher: matcher, requireRegularFile: requireFile) else {
                        return true
                    }
                    let score = Self.scoreFilenameRelevance(name: item.name, stem: item.stem, matcher: matcher)
                    return emitter.push(SearchResult(item: item, score: score))
                }
            }
        }
    }

    // MARK: - Streaming Subprocess Pipe Readers (Executed Exclusively on GCD `executionQueue`)

    private func streamNullDelimitedProcessOutput(
        executableURL: URL,
        arguments: [String],
        allowedExitCodes: Set<Int32> = [0],
        searchID: UUID,
        onRecord: (String) -> Bool
    ) throws {
        try streamDelimitedProcessBytes(
            executableURL: executableURL,
            arguments: arguments,
            delimiter: 0x00,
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
        allowedExitCodes: Set<Int32> = [0],
        searchID: UUID,
        onLine: (ArraySlice<UInt8>) -> Bool
    ) throws {
        try streamDelimitedProcessBytes(
            executableURL: executableURL,
            arguments: arguments,
            delimiter: 0x0A,
            allowedExitCodes: allowedExitCodes,
            searchID: searchID,
            onToken: onLine
        )
    }

    private func streamDelimitedProcessBytes(
        executableURL: URL,
        arguments: [String],
        delimiter: UInt8,
        allowedExitCodes: Set<Int32>,
        searchID: UUID,
        onToken: (ArraySlice<UInt8>) -> Bool
    ) throws {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe

        guard registry.attachProcess(process, for: searchID) else {
            return
        }

        try process.run()

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var pending: [UInt8] = []
        pending.reserveCapacity(8_192)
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

                pending.append(contentsOf: UnsafeBufferPointer(start: base, count: n))
                var searchStart = 0
                while let delimIdx = pending[searchStart...].firstIndex(of: delimiter) {
                    let tokenSlice = pending[searchStart..<delimIdx]
                    searchStart = delimIdx + 1
                    if !onToken(tokenSlice) {
                        stoppedEarly = true
                        break
                    }
                }
                if searchStart > 0 {
                    pending.removeFirst(searchStart)
                }
                if stoppedEarly {
                    break
                }
            }
        }

        if !stoppedEarly && !pending.isEmpty && !registry.isCancelled(searchID) {
            _ = onToken(pending[...])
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
        matcher: PreparedMatcher
    ) -> Double? {
        guard passesAttributeFilters(item: item, matcher: matcher, requireRegularFile: false) else {
            return nil
        }

        let q = matcher.query
        if q.text.isEmpty {
            return 50.0
        }

        let name = item.name
        if let regex = matcher.regex {
            let nsRange = NSRange(name.startIndex..<name.endIndex, in: name)
            guard let firstMatch = regex.firstMatch(in: name, options: [], range: nsRange) else {
                return nil
            }
            if firstMatch.range.location == 0 && firstMatch.range.length == nsRange.length {
                return 95.0
            }
            if firstMatch.range.location == 0 {
                return 80.0
            }
            return 65.0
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

        return scoreFilenameRelevance(name: name, stem: item.stem, matcher: matcher)
    }

    private static func scoreFilenameRelevance(
        name: String,
        stem: String,
        matcher: PreparedMatcher
    ) -> Double {
        let rawText = matcher.query.text
        if rawText.isEmpty { return 50.0 }
        if name == rawText { return 100.0 }

        let lowerName = name.lowercased()
        let lowerStem = stem.lowercased()
        if lowerName == matcher.loweredText { return 96.0 }
        if stem == rawText { return 93.0 }
        if lowerStem == matcher.loweredText { return 90.0 }
        if lowerName.hasPrefix(matcher.loweredText) {
            let penalty = min(15.0, Double(max(0, name.count - rawText.count)) * 0.25)
            return 85.0 - penalty
        }
        if lowerName.contains(matcher.loweredText) {
            let penalty = min(15.0, Double(max(0, name.count - rawText.count)) * 0.2)
            return 72.0 - penalty
        }
        return 60.0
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

    private static func hasHiddenRelativeComponent(path: String, roots: [URL]) -> Bool {
        for root in roots {
            let rootPath = root.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
            if path.hasPrefix(prefix) {
                let rel = path.dropFirst(prefix.count)
                for comp in rel.split(separator: "/") where comp.hasPrefix(".") {
                    return true
                }
                return false
            }
        }
        return URL(fileURLWithPath: path).lastPathComponent.hasPrefix(".")
    }
}
