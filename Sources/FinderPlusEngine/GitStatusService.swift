import Darwin
import Foundation
import FinderPlusCore

// MARK: - GitStatusService

/// Non-blocking Git repository status service with fast upward `.git` filesystem probing
/// (zero process spawns outside git repos), `--porcelain=v2 -b -z` parsing, ancestor dirty-folder
/// badge propagation, and short-TTL caching.
public actor GitStatusService: GitStatusServiceProtocol {
    private struct CacheEntry {
        let status: GitRepositoryStatus
        let fetchedAt: Date
    }

    public let gitExecutableURL: URL
    public let cacheTTLSeconds: TimeInterval

    private var cache: [URL: CacheEntry] = [:]
    private var inFlight: [URL: Task<GitRepositoryStatus?, Never>] = [:]

    public init(
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        cacheTTLSeconds: TimeInterval = 2.0
    ) {
        self.gitExecutableURL = gitExecutableURL
        self.cacheTTLSeconds = max(0, cacheTTLSeconds)
    }

    nonisolated public func repositoryRoot(for directory: URL) async -> URL? {
        Self.probeRepositoryRootSync(for: directory)
    }

    public func statusSummary(for directory: URL) async -> GitRepositoryStatus? {
        guard let rootURL = Self.probeRepositoryRootSync(for: directory) else {
            return nil
        }

        let canonicalKey = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let now = Date()

        if let cached = cache[canonicalKey],
           now.timeIntervalSince(cached.fetchedAt) <= cacheTTLSeconds {
            return Self.rebaseIfNeeded(cached.status, requestedRoot: rootURL)
        }

        if let existingTask = inFlight[canonicalKey] {
            guard let result = await existingTask.value else { return nil }
            return Self.rebaseIfNeeded(result, requestedRoot: rootURL)
        }

        let gitURL = self.gitExecutableURL
        let task = Task.detached(priority: .utility) { () -> GitRepositoryStatus? in
            Self.fetchPorcelainV2StatusSync(gitExecutableURL: gitURL, repoRootURL: rootURL)
        }
        inFlight[canonicalKey] = task

        let computed = await task.value
        inFlight.removeValue(forKey: canonicalKey)

        if let computed {
            cache[canonicalKey] = CacheEntry(status: computed, fetchedAt: Date())
            return Self.rebaseIfNeeded(computed, requestedRoot: rootURL)
        }
        return nil
    }

    public func invalidate(for directory: URL) async {
        if let rootURL = Self.probeRepositoryRootSync(for: directory) {
            let canonicalKey = rootURL.resolvingSymlinksInPath().standardizedFileURL
            cache.removeValue(forKey: canonicalKey)
            cache.removeValue(forKey: rootURL.standardizedFileURL)
            if let task = inFlight.removeValue(forKey: canonicalKey) {
                task.cancel()
            }
            return
        }

        let targetPath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let targetPrefix = targetPath.hasSuffix("/") ? targetPath : (targetPath + "/")
        let matchingKeys = cache.keys.filter { key in
            let kPath = key.path
            let kPrefix = kPath.hasSuffix("/") ? kPath : (kPath + "/")
            return kPath == targetPath || kPath.hasPrefix(targetPrefix) || targetPath.hasPrefix(kPrefix)
        }
        for key in matchingKeys {
            cache.removeValue(forKey: key)
        }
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
                // Supports both standard `.git/` directories and git worktree/submodule `.git` files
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

    // MARK: - Subprocess Execution & Porcelain v2 `-z` Parser

    private static func fetchPorcelainV2StatusSync(
        gitExecutableURL: URL,
        repoRootURL: URL
    ) -> GitRepositoryStatus? {
        guard FileManager.default.isExecutableFile(atPath: gitExecutableURL.path) else {
            return nil
        }

        let process = Process()
        process.executableURL = gitExecutableURL
        // `--no-optional-locks` ensures FinderPlus never contends on `.git/index.lock`!
        process.arguments = [
            "--no-optional-locks",
            "-C", repoRootURL.path,
            "status",
            "--porcelain=v2",
            "-b",
            "-z",
            "--untracked-files=all"
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe

        do {
            try process.run()
        } catch {
            return nil
        }

        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var outputBytes: [UInt8] = []
        outputBytes.reserveCapacity(4_096)

        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16_384) { buf in
            guard let base = buf.baseAddress else { return }
            while true {
                let n = Darwin.read(readFD, base, buf.count)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                outputBytes.append(contentsOf: UnsafeBufferPointer(start: base, count: n))
            }
        }

        try? stdoutPipe.fileHandleForReading.close()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            return nil
        }

        return parsePorcelainV2NullDelimited(outputBytes, repoRootURL: repoRootURL)
    }

    static func parsePorcelainV2NullDelimited(
        _ bytes: [UInt8],
        repoRootURL: URL
    ) -> GitRepositoryStatus {
        var tokens: [String] = []
        var start = 0
        for idx in 0..<bytes.count where bytes[idx] == 0 {
            if idx > start, let token = String(bytes: bytes[start..<idx], encoding: .utf8) {
                tokens.append(token)
            }
            start = idx + 1
        }
        if start < bytes.count, let trailing = String(bytes: bytes[start..<bytes.count], encoding: .utf8), !trailing.isEmpty {
            tokens.append(trailing)
        }

        var branchName = "HEAD"
        var shortOID: String?
        var aheadCount = 0
        var behindCount = 0
        var modifiedCount = 0
        var stagedCount = 0
        var untrackedCount = 0
        var conflictedCount = 0

        let stdRoot = repoRootURL.standardizedFileURL
        let realRoot = repoRootURL.resolvingSymlinksInPath().standardizedFileURL
        let includeDualSymlinkAlias = (realRoot.path != stdRoot.path)

        var fileStatuses: [URL: GitFileStatus] = [:]

        var index = 0
        while index < tokens.count {
            let entry = tokens[index]
            index += 1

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
                    // Format: `# branch.ab +<ahead> -<behind>`
                    let abParts = entry.dropFirst("# branch.ab ".count).split(separator: " ")
                    for part in abParts {
                        if part.hasPrefix("+"), let val = Int(part.dropFirst()) {
                            aheadCount = max(0, val)
                        } else if part.hasPrefix("-"), let val = Int(part.dropFirst()) {
                            behindCount = max(0, val)
                        }
                    }
                }
                continue
            }

            if entry.hasPrefix("? ") {
                let relPath = trimTrailingSlash(String(entry.dropFirst(2)))
                guard !relPath.isEmpty else { continue }
                untrackedCount += 1
                recordStatus(
                    .untracked,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    into: &fileStatuses
                )
                continue
            }

            if entry.hasPrefix("! ") {
                let relPath = trimTrailingSlash(String(entry.dropFirst(2)))
                guard !relPath.isEmpty else { continue }
                let stdURL = stdRoot.appendingPathComponent(relPath).standardizedFileURL
                if fileStatuses[stdURL] == nil {
                    fileStatuses[stdURL] = .ignored
                }
                continue
            }

            if entry.hasPrefix("u ") {
                // `u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>` (11 fields, maxSplits: 10)
                let parts = entry.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: true)
                guard parts.count >= 11 else { continue }
                let relPath = trimTrailingSlash(String(parts[10]))
                guard !relPath.isEmpty else { continue }
                conflictedCount += 1
                recordStatus(
                    .conflicted,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    into: &fileStatuses
                )
                continue
            }

            if entry.hasPrefix("2 ") {
                // `2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <X><score> <path>\0<origPath>\0`
                let parts = entry.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: true)
                // Consume the paired `<origPath>` token emitted after `2 ... <path>\0`!
                if index < tokens.count {
                    index += 1
                }
                guard parts.count >= 10 else { continue }
                let xy = Array(parts[1])
                let relPath = trimTrailingSlash(String(parts[9]))
                guard xy.count >= 2, !relPath.isEmpty else { continue }

                let status = classifyChangedXY(
                    x: xy[0],
                    y: xy[1],
                    isRenameRecord: true,
                    modifiedCount: &modifiedCount,
                    stagedCount: &stagedCount,
                    conflictedCount: &conflictedCount
                )
                recordStatus(
                    status,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    into: &fileStatuses
                )
                continue
            }

            if entry.hasPrefix("1 ") {
                // `1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>` (9 fields, maxSplits: 8)
                let parts = entry.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
                guard parts.count >= 9 else { continue }
                let xy = Array(parts[1])
                let relPath = trimTrailingSlash(String(parts[8]))
                guard xy.count >= 2, !relPath.isEmpty else { continue }

                let status = classifyChangedXY(
                    x: xy[0],
                    y: xy[1],
                    isRenameRecord: false,
                    modifiedCount: &modifiedCount,
                    stagedCount: &stagedCount,
                    conflictedCount: &conflictedCount
                )
                recordStatus(
                    status,
                    relativePath: relPath,
                    stdRoot: stdRoot,
                    realRoot: realRoot,
                    includeDualAlias: includeDualSymlinkAlias,
                    into: &fileStatuses
                )
                continue
            }
        }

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
        into fileStatuses: inout [URL: GitFileStatus]
    ) {
        insertAndPropagateAncestors(
            status: status,
            relativePath: relativePath,
            rootURL: stdRoot,
            into: &fileStatuses
        )
        if includeDualAlias {
            insertAndPropagateAncestors(
                status: status,
                relativePath: relativePath,
                rootURL: realRoot,
                into: &fileStatuses
            )
        }
    }

    private static func insertAndPropagateAncestors(
        status: GitFileStatus,
        relativePath: String,
        rootURL: URL,
        into fileStatuses: inout [URL: GitFileStatus]
    ) {
        let itemURL = rootURL.appendingPathComponent(relativePath).standardizedFileURL
        if let existing = fileStatuses[itemURL] {
            fileStatuses[itemURL] = min(existing, status)
        } else {
            fileStatuses[itemURL] = status
        }

        guard status != .ignored && status != .unmodified else { return }

        // Propagate dirty badge up every ancestor directory inside the repository root
        let rootPath = rootURL.path
        var ancestor = itemURL.deletingLastPathComponent().standardizedFileURL
        while ancestor.path.count >= rootPath.count && ancestor.path.hasPrefix(rootPath) {
            if let existing = fileStatuses[ancestor] {
                fileStatuses[ancestor] = min(existing, status)
            } else {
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
