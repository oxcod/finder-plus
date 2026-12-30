import Foundation
import Darwin
import FinderPlusCore

/// Explicit resource and security bounds enforced during archive inspection and extraction.
public struct ArchiveExtractionLimits: Sendable, Equatable {
    public var maxEntryCount: Int
    public var maxTotalUncompressedBytes: Int64
    public var minFreeDiskHeadroomBytes: Int64
    public var maxDirectoryDepth: Int
    public var processTimeout: TimeInterval
    public var maxProcessOutputBytes: Int

    public static let `default` = ArchiveExtractionLimits(
        maxEntryCount: 100_000,
        maxTotalUncompressedBytes: 20 * 1024 * 1024 * 1024, // 20 GiB
        minFreeDiskHeadroomBytes: 64 * 1024 * 1024,         // 64 MiB safety headroom
        maxDirectoryDepth: 512,
        processTimeout: 300,
        maxProcessOutputBytes: 32 * 1024 * 1024             // 32 MiB
    )

    public init(
        maxEntryCount: Int = 100_000,
        maxTotalUncompressedBytes: Int64 = 20 * 1024 * 1024 * 1024,
        minFreeDiskHeadroomBytes: Int64 = 64 * 1024 * 1024,
        maxDirectoryDepth: Int = 512,
        processTimeout: TimeInterval = 300,
        maxProcessOutputBytes: Int = 32 * 1024 * 1024
    ) {
        self.maxEntryCount = max(1, maxEntryCount)
        self.maxTotalUncompressedBytes = max(0, maxTotalUncompressedBytes)
        self.minFreeDiskHeadroomBytes = max(0, minFreeDiskHeadroomBytes)
        self.maxDirectoryDepth = max(1, maxDirectoryDepth)
        self.processTimeout = max(0.05, processTimeout)
        self.maxProcessOutputBytes = max(1024, maxProcessOutputBytes)
    }
}

/// Destination publication collision policy for archive creation.
public enum ArchiveCollisionPolicy: Sendable, Equatable {
    /// Atomically disambiguate (`name (2).ext`, ...) via `RENAME_EXCL` up to `maxAttempts`, failing with
    /// `.destinationAlreadyExists` when exhausted. Never overwrites existing files.
    case autoDisambiguate(maxAttempts: Int = 1000)
    /// Strictly fail with `.destinationAlreadyExists` if the destination already exists (`EEXIST`).
    case failIfExists
}

/// Archive browsing, smart anti-tarbomb & zip-slip-hardened extraction, and atomic zero-`.DS_Store` compression service.
/// Supports `.zip`, `.tar.gz`/`.tgz`, `.tar.xz`/`.txz`, `.tar.zst`, `.tar.bz2`/`.tbz2`, `.tar`, `.7z`, and `.rar`.
public struct ArchiveService: ArchiveServiceProtocol, Sendable {
    public enum DetectedKind: String, Sendable, Equatable {
        case zip
        case tarGz
        case tarXz
        case tarZst
        case tarBz2
        case tar
        case sevenZip
        case rar

        static func detect(from url: URL) -> DetectedKind? {
            let lower = url.lastPathComponent.lowercased()
            if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") {
                return .tarGz
            }
            if lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz") {
                return .tarXz
            }
            if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") {
                return .tarZst
            }
            if lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tbz2") {
                return .tarBz2
            }
            let ext = url.pathExtension.lowercased()
            switch ext {
            case "zip", "jar", "war", "ipa":
                return .zip
            case "tar":
                return .tar
            case "gz":
                return .tarGz
            case "xz":
                return .tarXz
            case "zst":
                return .tarZst
            case "bz2":
                return .tarBz2
            case "7z":
                return .sevenZip
            case "rar":
                return .rar
            default:
                return nil
            }
        }
    }

    public let limits: ArchiveExtractionLimits

    public init(limits: ArchiveExtractionLimits = .default) {
        self.limits = limits
    }

    public func isSupportedArchive(_ url: URL) -> Bool {
        DetectedKind.detect(from: url) != nil
    }

    // MARK: - List Contents

    public func listContents(of archiveURL: URL) async throws -> [ArchiveEntry] {
        let target = archiveURL.standardizedFileURL
        guard POSIXFileHelpers.existsNoFollow(at: target) else {
            throw FinderPlusError.itemNotFound(target)
        }
        guard let kind = DetectedKind.detect(from: target) else {
            throw FinderPlusError.unsupportedArchiveFormat(target)
        }

        switch kind {
        case .zip:
            let output = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/unzip"),
                arguments: ["-Z", "-l", "-T", "--", target.path],
                timeout: limits.processTimeout,
                maxOutputBytes: limits.maxProcessOutputBytes
            )
            guard output.terminationStatus == 0, output.terminationReason == .exit else {
                throw FinderPlusError.archiveOperationFailed(
                    output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "unzip failed with exit status \(output.terminationStatus)"
                        : output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            return try Self.parseUnzipListOutputStrict(output.stdoutString)

        case .tar, .tarGz, .tarXz, .tarZst, .tarBz2:
            return try await listViaBSDTar(target)

        case .sevenZip, .rar:
            if let sevenZipBin = Self.findWorking7zBinary() {
                let maybeOutput: ProcessOutput?
                do {
                    maybeOutput = try await ProcessRunner.run(
                        executableURL: sevenZipBin,
                        arguments: ["l", "-slt", "-ba", "--", target.path],
                        timeout: limits.processTimeout,
                        maxOutputBytes: limits.maxProcessOutputBytes
                    )
                } catch let err as FinderPlusError where err == .operationCancelled {
                    throw err
                } catch {
                    maybeOutput = nil
                }
                if let out = maybeOutput, out.terminationStatus == 0 && out.terminationReason == .exit {
                    let parsed = try Self.parse7zSltOutputStrict(out.stdoutString)
                    if !parsed.isEmpty {
                        return parsed
                    }
                }
            }
            return try await listViaBSDTar(target)
        }
    }

    private func listViaBSDTar(_ archiveURL: URL) async throws -> [ArchiveEntry] {
        let output = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-tvf", archiveURL.path],
            timeout: limits.processTimeout,
            maxOutputBytes: limits.maxProcessOutputBytes
        )
        guard output.terminationStatus == 0, output.terminationReason == .exit else {
            throw FinderPlusError.archiveOperationFailed(
                output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "tar listing failed with status \(output.terminationStatus)"
                    : output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return try Self.parseTarListOutputStrict(output.stdoutString)
    }

    // MARK: - Smart Anti-Tarbomb & Zip-Slip-Safe Extraction

    public func extractArchive(
        at archiveURL: URL,
        to destinationDirectory: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let source = archiveURL.standardizedFileURL
        guard POSIXFileHelpers.existsNoFollow(at: source) else {
            throw FinderPlusError.itemNotFound(source)
        }
        guard let kind = DetectedKind.detect(from: source) else {
            throw FinderPlusError.unsupportedArchiveFormat(source)
        }

        let dstDir = destinationDirectory.standardizedFileURL
        guard FileManager.default.fileExists(atPath: dstDir.path) else {
            throw FinderPlusError.itemNotFound(dstDir)
        }

        progressHandler?(0.05)

        // Pre-flight entry path traversal, entry count, uncompressed size, and disk-space audit
        // (all enforced BEFORE unpacking any bytes to disk!):
        let listedEntries = try await listContents(of: source)
        try Self.validatePreFlightLimits(entries: listedEntries, destinationDirectory: dstDir, limits: limits)

        let fm = FileManager.default
        let stageDir = try await unpackIntoFreshStage(archiveURL: source, kind: kind, parentDirectory: dstDir)
        var stageStillExists = true
        defer {
            if stageStillExists {
                try? fm.removeItem(at: stageDir)
            }
        }

        // Fail-closed post-unpack audit (validates actual extracted entry count, actual byte total,
        // no special files, no unreadable/unenumerable subtrees, and no escaping/cyclic symlinks!).
        try Self.validateExtractedTreeContainsNoEscapingSymlinks(in: stageDir, limits: limits)

        progressHandler?(0.85)

        let macosxDir = stageDir.appendingPathComponent("__MACOSX", isDirectory: true)
        if POSIXFileHelpers.existsNoFollow(at: macosxDir) {
            try? fm.removeItem(at: macosxDir)
        }
        let stageDSStore = stageDir.appendingPathComponent(".DS_Store")
        if POSIXFileHelpers.existsNoFollow(at: stageDSStore) {
            try? fm.removeItem(at: stageDSStore)
        }

        let rawTopEntries: [URL]
        do {
            rawTopEntries = try fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil, options: [])
        } catch {
            throw FinderPlusError.archiveOperationFailed(
                "Failed to enumerate extracted staging directory: \(error.localizedDescription)"
            )
        }
        let topEntries = rawTopEntries
            .map(\.standardizedFileURL)
            .filter { $0.lastPathComponent != ".DS_Store" && $0.lastPathComponent != "__MACOSX" }

        let finalURL: URL
        if topEntries.count == 1 {
            let singleItem = topEntries[0]
            let singleStat: POSIXFileHelpers.StatMetadata
            switch POSIXFileHelpers.lstatWithErrno(at: singleItem) {
            case .ok(let st):
                singleStat = st
            case .failed(let err):
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to inspect extracted entry \"\(singleItem.lastPathComponent)\": \(String(cString: strerror(err)))"
                )
            }
            if singleStat.isSymlink {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe top-level symlink \"\(singleItem.lastPathComponent)\" in single-entry archive"
                )
            }
            if !singleStat.isDirectory && !singleStat.isRegularFile {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe top-level special file \"\(singleItem.lastPathComponent)\" in single-entry archive"
                )
            }
            let isDir = singleStat.isDirectory
            if isDir {
                // Critical containment check BEFORE flattening 1 level upward into `destinationDirectory`:
                // every relative symlink inside `singleItem` (e.g. `../sibling`) must resolve strictly inside
                // `singleItem` itself — not merely inside `stageDir`!
                try Self.validateExtractedTreeContainsNoEscapingSymlinks(in: singleItem, limits: limits)
            }
            let candidateTarget = dstDir.appendingPathComponent(singleItem.lastPathComponent, isDirectory: isDir).standardizedFileURL
            finalURL = try Self.publishExclusive(
                from: singleItem,
                preferredDestination: candidateTarget,
                policy: .autoDisambiguate(),
                isArchiveFile: false
            )
        } else {
            let stem = Self.cleanArchiveStem(for: source)
            let wrapperCandidate = dstDir.appendingPathComponent(stem, isDirectory: true).standardizedFileURL
            finalURL = try Self.publishExclusive(
                from: stageDir,
                preferredDestination: wrapperCandidate,
                policy: .autoDisambiguate(),
                isArchiveFile: false
            )
            stageStillExists = false
        }

        progressHandler?(1.0)
        return finalURL
    }

    static func validatePreFlightLimits(
        entries: [ArchiveEntry],
        destinationDirectory: URL,
        limits: ArchiveExtractionLimits
    ) throws {
        if entries.count > limits.maxEntryCount {
            throw FinderPlusError.archiveOperationFailed(
                "Archive entry count (\(entries.count)) exceeds maximum allowed (\(limits.maxEntryCount))"
            )
        }

        var totalUncompressed: Int64 = 0
        for entry in entries {
            try validateSafeArchiveEntryPath(entry.path)
            if entry.uncompressedSize < 0 {
                throw FinderPlusError.archiveOperationFailed(
                    "Archive entry \"\(entry.path)\" reports negative uncompressed size (\(entry.uncompressedSize))"
                )
            }
            let (nextTotal, overflow) = totalUncompressed.addingReportingOverflow(entry.uncompressedSize)
            if overflow || nextTotal > limits.maxTotalUncompressedBytes {
                throw FinderPlusError.archiveOperationFailed(
                    "Archive uncompressed size exceeds maximum allowed (\(limits.maxTotalUncompressedBytes) bytes)"
                )
            }
            totalUncompressed = nextTotal
        }

        let availableBytes = try availableDiskSpaceBytes(at: destinationDirectory)
        let (requiredBytes, reqOverflow) = totalUncompressed.addingReportingOverflow(limits.minFreeDiskHeadroomBytes)
        if reqOverflow || availableBytes < requiredBytes {
            throw FinderPlusError.archiveOperationFailed(
                "Insufficient disk space to extract archive (needs \(reqOverflow ? Int64.max : requiredBytes) bytes including headroom, available \(availableBytes) bytes)"
            )
        }
    }

    static func availableDiskSpaceBytes(at directoryURL: URL) throws -> Int64 {
        var sfs = Darwin.statfs()
        let ok = directoryURL.path.withCString { statfs($0, &sfs) == 0 }
        guard ok else {
            let err = errno
            throw FinderPlusError.archiveOperationFailed(
                "Failed to query available disk space at \(directoryURL.path): \(String(cString: strerror(err)))"
            )
        }
        let blocks = UInt64(sfs.f_bavail)
        let blockSize = UInt64(sfs.f_bsize)
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: blockSize)
        if overflow || bytes > UInt64(Int64.max) {
            return Int64.max
        }
        return Int64(bytes)
    }

    private func unpackIntoFreshStage(
        archiveURL: URL,
        kind: DetectedKind,
        parentDirectory: URL
    ) async throws -> URL {
        let fm = FileManager.default
        func makeCleanStage() throws -> URL {
            let dir = parentDirectory.appendingPathComponent(".fp-extract-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        func runInFreshStage(
            executableURL: URL,
            arguments: (URL) -> [String]
        ) async throws -> (stage: URL, output: ProcessOutput)? {
            let stage = try makeCleanStage()
            var keepStage = false
            defer {
                if !keepStage {
                    try? fm.removeItem(at: stage)
                }
            }
            let out = try await ProcessRunner.run(
                executableURL: executableURL,
                arguments: arguments(stage),
                timeout: limits.processTimeout,
                maxOutputBytes: limits.maxProcessOutputBytes
            )
            if out.terminationStatus == 0 && out.terminationReason == .exit {
                keepStage = true
                return (stage, out)
            }
            return (stage: stage, output: out) // defer cleans up stage because keepStage == false
        }

        switch kind {
        case .zip:
            do {
                let stage1 = try makeCleanStage()
                var keepStage1 = false
                defer {
                    if !keepStage1 {
                        try? fm.removeItem(at: stage1)
                    }
                }
                let dittoOut = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/ditto"),
                    arguments: ["-x", "-k", "--", archiveURL.path, stage1.path],
                    timeout: limits.processTimeout,
                    maxOutputBytes: limits.maxProcessOutputBytes
                )
                if dittoOut.terminationStatus == 0 && dittoOut.terminationReason == .exit {
                    keepStage1 = true
                    return stage1
                }
            }

            // Fresh staging directory for `unzip` fallback so failed `ditto` partial files never pollute output!
            let stage2 = try makeCleanStage()
            var keepStage2 = false
            defer {
                if !keepStage2 {
                    try? fm.removeItem(at: stage2)
                }
            }
            let unzipOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/unzip"),
                arguments: ["-q", archiveURL.path, "-d", stage2.path],
                timeout: limits.processTimeout,
                maxOutputBytes: limits.maxProcessOutputBytes
            )
            guard unzipOut.terminationStatus == 0, unzipOut.terminationReason == .exit else {
                throw FinderPlusError.archiveOperationFailed(unzipOut.stderrString)
            }
            keepStage2 = true
            return stage2

        case .tar, .tarGz, .tarXz, .tarZst, .tarBz2:
            let stage = try makeCleanStage()
            var keepStage = false
            defer {
                if !keepStage {
                    try? fm.removeItem(at: stage)
                }
            }
            let tarOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xf", archiveURL.path, "-C", stage.path],
                timeout: limits.processTimeout,
                maxOutputBytes: limits.maxProcessOutputBytes
            )
            guard tarOut.terminationStatus == 0, tarOut.terminationReason == .exit else {
                throw FinderPlusError.archiveOperationFailed(tarOut.stderrString)
            }
            keepStage = true
            return stage

        case .sevenZip, .rar:
            if let unarBin = Self.findWorkingUnarBinary() {
                do {
                    if let res = try await runInFreshStage(
                        executableURL: unarBin,
                        arguments: { stage in
                            ["-quiet", "-force-overwrite", "-no-directory", "-output-directory", stage.path, "--", archiveURL.path]
                        }
                    ), res.output.terminationStatus == 0, res.output.terminationReason == .exit {
                        return res.stage
                    }
                } catch let err as FinderPlusError where err == .operationCancelled {
                    throw err
                } catch {
                    // Fall through to next extractor; stage already cleaned up in `defer`.
                }
            }

            if let sevenZipBin = Self.findWorking7zBinary() {
                do {
                    if let res = try await runInFreshStage(
                        executableURL: sevenZipBin,
                        arguments: { stage in
                            ["x", "-y", "-o\(stage.path)", "--", archiveURL.path]
                        }
                    ), res.output.terminationStatus == 0, res.output.terminationReason == .exit {
                        return res.stage
                    }
                } catch let err as FinderPlusError where err == .operationCancelled {
                    throw err
                } catch {
                    // Fall through to bsdtar; stage already cleaned up in `defer`.
                }
            }

            let stageTar = try makeCleanStage()
            var keepStageTar = false
            defer {
                if !keepStageTar {
                    try? fm.removeItem(at: stageTar)
                }
            }
            let tarOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xf", archiveURL.path, "-C", stageTar.path],
                timeout: limits.processTimeout,
                maxOutputBytes: limits.maxProcessOutputBytes
            )
            guard tarOut.terminationStatus == 0, tarOut.terminationReason == .exit else {
                throw FinderPlusError.archiveOperationFailed(
                    tarOut.stderrString.isEmpty
                        ? "Failed to extract \(archiveURL.lastPathComponent)"
                        : tarOut.stderrString
                )
            }
            keepStageTar = true
            return stageTar
        }
    }

    static func validateSafeArchiveEntryPath(_ rawPath: String) throws {
        if rawPath.contains("\0") {
            throw FinderPlusError.archiveOperationFailed("Blocked unsafe archive entry containing NUL byte")
        }
        if rawPath.hasPrefix("/") {
            throw FinderPlusError.archiveOperationFailed("Blocked unsafe absolute archive entry path: \(rawPath)")
        }
        // On POSIX/macOS, `/` is the sole directory separator (`\` is a literal filename character).
        for segment in rawPath.split(separator: "/", omittingEmptySubsequences: false) {
            if segment == ".." {
                throw FinderPlusError.archiveOperationFailed("Blocked unsafe parent-traversal archive entry: \(rawPath)")
            }
        }
    }

    static func validateExtractedTreeContainsNoEscapingSymlinks(in containmentRootDir: URL) throws {
        try validateExtractedTreeContainsNoEscapingSymlinks(in: containmentRootDir, limits: .default)
    }

    /// Fail-closed post-extraction security audit using POSIX FD-anchored traversal (`openat` + `fdopendir` + `fstatat`):
    /// - Fails closed on ANY directory open, readdir, lstat/fstatat, or readlink error (never silently returns or continues).
    /// - Enforces actual extracted entry count, total regular-file uncompressed byte cap, and directory nesting depth cap.
    /// - Blocks any special files (FIFO, char/block devices, sockets).
    /// - Resolves every symlink with O(N) memoization, active-stack cycle detection, and 64-hop POSIX MAXSYMLINKS cap.
    static func validateExtractedTreeContainsNoEscapingSymlinks(
        in containmentRootDir: URL,
        limits: ArchiveExtractionLimits
    ) throws {
        let canonicalRoot = containmentRootDir.resolvingSymlinksInPath().standardizedFileURL
        let allowedPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let fm = FileManager.default

        func isContained(_ path: String) -> Bool {
            path == canonicalRoot.path || path.hasPrefix(allowedPrefix)
        }

        // Verify root itself exists as a real directory (fail-closed if unreadable or non-directory!).
        let rootFD = Darwin.open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            let err = errno
            throw FinderPlusError.archiveOperationFailed(
                "Post-extraction security validation failed to open root \"\(canonicalRoot.lastPathComponent)\": \(String(cString: strerror(err)))"
            )
        }

        // O(N) memoized symlink resolution + active-stack cycle detection + bounded 64-hop POSIX MAXSYMLINKS cap
        // (prevents both exponential O(2^K) symlink DAG blowup and stack overflow on deep linear acyclic chains).
        let maxSymlinkHops = 64
        var resolvedLinkCache: [String: (url: URL, hops: Int)] = [:]
        var currentlyResolving: Set<String> = []

        func resolveSymlinkNode(at symlinkURL: URL, depth: Int) throws -> (url: URL, hops: Int) {
            if depth > maxSymlinkHops {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked symlink chain \"\(symlinkURL.lastPathComponent)\" exceeding maximum link depth (\(maxSymlinkHops))"
                )
            }
            let linkKey = symlinkURL.standardizedFileURL.path
            if let cached = resolvedLinkCache[linkKey] {
                if depth + cached.hops - 1 > maxSymlinkHops {
                    throw FinderPlusError.archiveOperationFailed(
                        "Blocked symlink chain \"\(symlinkURL.lastPathComponent)\" exceeding maximum link depth (\(maxSymlinkHops))"
                    )
                }
                return cached
            }
            if currentlyResolving.contains(linkKey) {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked cyclic symlink \"\(symlinkURL.lastPathComponent)\""
                )
            }
            currentlyResolving.insert(linkKey)
            defer { currentlyResolving.remove(linkKey) }

            let rawTarget: String
            do {
                rawTarget = try fm.destinationOfSymbolicLink(atPath: symlinkURL.path)
            } catch {
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to read symlink target for \"\(symlinkURL.lastPathComponent)\": \(error.localizedDescription)"
                )
            }
            let baseDir = symlinkURL.deletingLastPathComponent().standardizedFileURL
            let (resolvedURL, childMaxHops) = try resolveTargetPath(
                rawTarget,
                fromDirectory: baseDir,
                linkName: symlinkURL.lastPathComponent,
                depth: depth
            )
            let result = (url: resolvedURL, hops: 1 + childMaxHops)
            resolvedLinkCache[linkKey] = result
            return result
        }

        func resolveTargetPath(
            _ rawTarget: String,
            fromDirectory baseDir: URL,
            linkName: String,
            depth: Int
        ) throws -> (url: URL, maxChildHops: Int) {
            if rawTarget.contains("\0") {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked symlink \"\(linkName)\" containing NUL byte"
                )
            }
            // Strictly POSIX: only leading `/` is absolute; `\` is a literal filename character on macOS/Darwin!
            if rawTarget.hasPrefix("/") {
                let absURL = URL(fileURLWithPath: rawTarget).standardizedFileURL
                guard isContained(absURL.path) else {
                    throw FinderPlusError.archiveOperationFailed(
                        "Blocked unsafe symlink \"\(linkName)\" escaping extraction directory"
                    )
                }
                return (absURL, 0)
            }

            var cursor = baseDir.standardizedFileURL
            guard isContained(cursor.path) else {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe symlink \"\(linkName)\" escaping extraction directory"
                )
            }

            var maxNestedHops = 0

            // Split strictly on POSIX `/` (never convert `\` to `/`, otherwise a literal folder `a\b` followed by `../..`
            // would be miscounted as 2 levels down instead of 1!).
            for segment in rawTarget.split(separator: "/", omittingEmptySubsequences: true) {
                if segment == "." {
                    continue
                } else if segment == ".." {
                    cursor = cursor.deletingLastPathComponent().standardizedFileURL
                    guard isContained(cursor.path) else {
                        throw FinderPlusError.archiveOperationFailed(
                            "Blocked unsafe symlink \"\(linkName)\" escaping extraction root via '..'"
                        )
                    }
                } else {
                    let nextURL = cursor.appendingPathComponent(String(segment))
                    switch POSIXFileHelpers.lstatWithErrno(at: nextURL) {
                    case .ok(let nextStat):
                        if nextStat.isSymlink {
                            let nested = try resolveSymlinkNode(at: nextURL, depth: depth + 1)
                            cursor = nested.url
                            if nested.hops > maxNestedHops {
                                maxNestedHops = nested.hops
                            }
                        } else {
                            cursor = nextURL.standardizedFileURL
                        }
                    case .failed(let err) where err == ENOENT || err == ENOTDIR:
                        // Target does not exist on disk (e.g. dangling in-root link); lexical containment is still enforced below.
                        cursor = nextURL.standardizedFileURL
                    case .failed(let err):
                        throw FinderPlusError.archiveOperationFailed(
                            "Failed to inspect symlink component \"\(segment)\" for \"\(linkName)\": \(String(cString: strerror(err)))"
                        )
                    }
                    guard isContained(cursor.path) else {
                        throw FinderPlusError.archiveOperationFailed(
                            "Blocked unsafe symlink \"\(linkName)\" escaping extraction directory"
                        )
                    }
                }
            }
            return (cursor, maxNestedHops)
        }

        var observedEntryCount = 0
        var observedTotalBytes: Int64 = 0

        func auditDirectory(ownedFD: Int32, directoryURL: URL, depth: Int) throws {
            if depth > limits.maxDirectoryDepth {
                Darwin.close(ownedFD)
                throw FinderPlusError.archiveOperationFailed(
                    "Extracted directory nesting exceeds maximum depth (\(limits.maxDirectoryDepth))"
                )
            }
            guard let dirStream = Darwin.fdopendir(ownedFD) else {
                let err = errno
                Darwin.close(ownedFD)
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to enumerate extracted directory \"\(directoryURL.lastPathComponent)\": \(String(cString: strerror(err)))"
                )
            }
            defer { Darwin.closedir(dirStream) }

            let dirFD = Darwin.dirfd(dirStream)
            while true {
                errno = 0
                guard let entryPtr = Darwin.readdir(dirStream) else {
                    if errno != 0 {
                        let err = errno
                        throw FinderPlusError.archiveOperationFailed(
                            "Failed while reading extracted directory \"\(directoryURL.lastPathComponent)\": \(String(cString: strerror(err)))"
                        )
                    }
                    break
                }

                let name: String = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                        String(cString: cStr)
                    }
                }
                if name == "." || name == ".." {
                    continue
                }

                observedEntryCount += 1
                if observedEntryCount > limits.maxEntryCount {
                    throw FinderPlusError.archiveOperationFailed(
                        "Extracted archive entry count exceeds maximum allowed (\(limits.maxEntryCount))"
                    )
                }

                var st = Darwin.stat()
                let statRC = name.withCString { cName in
                    Darwin.fstatat(dirFD, cName, &st, AT_SYMLINK_NOFOLLOW)
                }
                guard statRC == 0 else {
                    let err = errno
                    throw FinderPlusError.archiveOperationFailed(
                        "Failed to stat extracted item \"\(name)\": \(String(cString: strerror(err)))"
                    )
                }

                let childURL = directoryURL.appendingPathComponent(name)
                let fileType = st.st_mode & S_IFMT

                switch fileType {
                case S_IFLNK:
                    _ = try resolveSymlinkNode(at: childURL, depth: 1)

                case S_IFDIR:
                    let childFD = name.withCString { cName in
                        Darwin.openat(dirFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                    guard childFD >= 0 else {
                        let err = errno
                        throw FinderPlusError.archiveOperationFailed(
                            "Failed to open extracted subdirectory \"\(name)\" for security validation: \(String(cString: strerror(err)))"
                        )
                    }
                    try auditDirectory(ownedFD: childFD, directoryURL: childURL, depth: depth + 1)

                case S_IFREG:
                    let fileSize = Int64(st.st_size)
                    if fileSize < 0 {
                        throw FinderPlusError.archiveOperationFailed(
                            "Extracted file \"\(name)\" reported negative size"
                        )
                    }
                    let (nextBytes, overflow) = observedTotalBytes.addingReportingOverflow(fileSize)
                    if overflow || nextBytes > limits.maxTotalUncompressedBytes {
                        throw FinderPlusError.archiveOperationFailed(
                            "Extracted archive size exceeds maximum allowed (\(limits.maxTotalUncompressedBytes) bytes)"
                        )
                    }
                    observedTotalBytes = nextBytes

                default:
                    throw FinderPlusError.archiveOperationFailed(
                        "Blocked unsafe special file \"\(name)\" in extracted archive"
                    )
                }
            }
        }

        try auditDirectory(ownedFD: rootFD, directoryURL: canonicalRoot, depth: 0)
    }

    // MARK: - Atomic Exclusive Publication (`renameatx_np` with `RENAME_EXCL`)

    static func splitArchiveFilename(_ filename: String, isArchiveFile: Bool) -> (stem: String, ext: String) {
        if isArchiveFile {
            let lower = filename.lowercased()
            let compoundExts = ["tar.gz", "tar.xz", "tar.zst", "tar.bz2"]
            for ext in compoundExts where lower.hasSuffix(".\(ext)") {
                let stem = String(filename.dropLast(ext.count + 1))
                return (stem, ext)
            }
        }
        let split = FileItem.splitFilename(filename, isDirectory: !isArchiveFile, isPackage: false)
        return (split.stem, split.ext)
    }

    /// Publishes `sourceURL` to `preferredDestination` using kernel-enforced `RENAME_EXCL` (never overwriting existing files).
    /// Handles `EEXIST` either by failing immediately (`.failIfExists`) or atomically retrying disambiguated names
    /// up to `maxAttempts` (`.autoDisambiguate`), failing with `.destinationAlreadyExists` if exhausted.
    static func publishExclusive(
        from sourceURL: URL,
        preferredDestination: URL,
        policy: ArchiveCollisionPolicy,
        isArchiveFile: Bool
    ) throws -> URL {
        let src = sourceURL.standardizedFileURL
        let dst = preferredDestination.standardizedFileURL
        let srcParent = src.deletingLastPathComponent()
        let dstParent = dst.deletingLastPathComponent()

        let srcDirFD = Darwin.open(srcParent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard srcDirFD >= 0 else {
            let err = errno
            throw FinderPlusError.archiveOperationFailed(
                "Failed to open staging parent directory: \(String(cString: strerror(err)))"
            )
        }
        defer { Darwin.close(srcDirFD) }

        let dstDirFD: Int32
        let closeDstDirFD: Bool
        if srcParent.path == dstParent.path {
            dstDirFD = srcDirFD
            closeDstDirFD = false
        } else {
            dstDirFD = Darwin.open(dstParent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dstDirFD >= 0 else {
                let err = errno
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to open destination directory: \(String(cString: strerror(err)))"
                )
            }
            closeDstDirFD = true
        }
        defer {
            if closeDstDirFD {
                Darwin.close(dstDirFD)
            }
        }

        let srcName = src.lastPathComponent
        let preferredName = dst.lastPathComponent

        let firstErr = POSIXFileHelpers.renameExclusive(
            sourceDirFD: srcDirFD,
            sourceName: srcName,
            destDirFD: dstDirFD,
            destName: preferredName,
            allowRegularFileLinkFallback: isArchiveFile
        )
        if firstErr == 0 {
            return dst
        }
        if firstErr != EEXIST {
            throw FinderPlusError.archiveOperationFailed(
                "Failed to publish \(preferredName): \(String(cString: strerror(firstErr)))"
            )
        }

        switch policy {
        case .failIfExists:
            throw FinderPlusError.destinationAlreadyExists(dst)

        case .autoDisambiguate(let maxAttempts):
            let boundedAttempts = max(0, maxAttempts)
            let split = splitArchiveFilename(preferredName, isArchiveFile: isArchiveFile)
            if boundedAttempts > 0 {
                for counter in 2...(boundedAttempts + 1) {
                    let candidateName = split.ext.isEmpty
                        ? "\(split.stem) (\(counter))"
                        : "\(split.stem) (\(counter)).\(split.ext)"
                    let err = POSIXFileHelpers.renameExclusive(
                        sourceDirFD: srcDirFD,
                        sourceName: srcName,
                        destDirFD: dstDirFD,
                        destName: candidateName,
                        allowRegularFileLinkFallback: isArchiveFile
                    )
                    if err == 0 {
                        return dstParent.appendingPathComponent(
                            candidateName,
                            isDirectory: dst.hasDirectoryPath
                        ).standardizedFileURL
                    }
                    if err == EEXIST {
                        continue
                    }
                    throw FinderPlusError.archiveOperationFailed(
                        "Failed to publish \(candidateName): \(String(cString: strerror(err)))"
                    )
                }
            }
            throw FinderPlusError.destinationAlreadyExists(dst)
        }
    }

    // MARK: - Atomic Create Archive (Zero-.DS_Store, Option-Injection Safe, Multi-Parent Recursive Staging)

    public func createArchive(
        from sourceURLs: [URL],
        destinationArchiveURL: URL,
        format: ArchiveFormat,
        stripDSStore: Bool,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        try await createArchive(
            from: sourceURLs,
            destinationArchiveURL: destinationArchiveURL,
            format: format,
            stripDSStore: stripDSStore,
            collisionPolicy: .autoDisambiguate(),
            progressHandler: progressHandler
        )
    }

    public func createArchive(
        from sourceURLs: [URL],
        destinationArchiveURL: URL,
        format: ArchiveFormat,
        stripDSStore: Bool,
        collisionPolicy: ArchiveCollisionPolicy,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard !sourceURLs.isEmpty else {
            throw FinderPlusError.archiveOperationFailed("Cannot create archive from empty source selection")
        }

        let dstArchive = destinationArchiveURL.standardizedFileURL
        let canonicalDst = dstArchive.resolvingSymlinksInPath().standardizedFileURL

        // Reject if `dstArchive` already exists and is a directory (or if `.failIfExists` and any item exists)!
        if let existingDstStat = POSIXFileHelpers.lstatInfo(at: dstArchive) {
            if existingDstStat.isDirectory && !existingDstStat.isSymlink {
                throw FinderPlusError.destinationAlreadyExists(dstArchive)
            }
            if case .failIfExists = collisionPolicy {
                throw FinderPlusError.destinationAlreadyExists(dstArchive)
            }
        }

        let standardizedSources = sourceURLs.map(\.standardizedFileURL)
        for src in standardizedSources {
            guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
            let canonicalSrc = src.resolvingSymlinksInPath().standardizedFileURL
            if canonicalDst.path == canonicalSrc.path {
                throw FinderPlusError.archiveOperationFailed(
                    "Destination archive cannot overwrite source item \"\(src.lastPathComponent)\""
                )
            }
            if srcStat.isDirectory && !srcStat.isSymlink {
                let srcPrefix = canonicalSrc.path.hasSuffix("/") ? canonicalSrc.path : canonicalSrc.path + "/"
                if canonicalDst.path.hasPrefix(srcPrefix) {
                    throw FinderPlusError.archiveOperationFailed(
                        "Destination archive cannot be placed inside source folder \"\(src.lastPathComponent)\""
                    )
                }
            }
        }

        let dstParent = dstArchive.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dstParent, withIntermediateDirectories: true)

        progressHandler?(0.05)

        let uniqueParents = Set(standardizedSources.map { $0.deletingLastPathComponent().path })
        let fm = FileManager.default

        var tempStageRoot: URL?
        defer {
            if let tempStageRoot {
                try? fm.removeItem(at: tempStageRoot)
            }
        }

        let workingParent: URL
        let relativeNames: [String]

        if uniqueParents.count == 1 {
            workingParent = standardizedSources[0].deletingLastPathComponent()
            relativeNames = standardizedSources.map(\.lastPathComponent)
        } else {
            let stage = fm.temporaryDirectory.appendingPathComponent("fp-archive-stage-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            tempStageRoot = stage
            var names: [String] = []
            for src in standardizedSources {
                let srcStat = POSIXFileHelpers.lstatInfo(at: src)
                let isDir = (srcStat?.isDirectory ?? false) && !(srcStat?.isSymlink ?? false)
                let candidate = stage.appendingPathComponent(src.lastPathComponent, isDirectory: isDir)
                let target = POSIXFileHelpers.disambiguatedKeepBothURL(for: candidate)
                // Pass `COPYFILE_RECURSIVE` for directories so multi-parent folder archives include all nested children!
                let cloneFlags = isDir
                    ? copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE)
                    : copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW)
                if Darwin.copyfile(src.path, target.path, nil, cloneFlags) != 0 {
                    try? fm.removeItem(at: target)
                    try fm.copyItem(at: src, to: target)
                }
                names.append(target.lastPathComponent)
            }
            workingParent = stage
            relativeNames = names
        }

        // Prefix every relative name with `./` so filenames starting with `-` or `@` are NEVER parsed as CLI options!
        let safeDotSlashNames = relativeNames.map { "./\($0)" }
        let extraEnv = stripDSStore ? ["COPYFILE_DISABLE": "1"] : [:]

        let isPlainTarDestination = dstArchive.pathExtension.lowercased() == "tar"
            && DetectedKind.detect(from: dstArchive) == .tar

        // Build into a unique sibling temp archive file FIRST (preserving any pre-existing `dstArchive`!).
        let suffix = isPlainTarDestination ? "tar" : format.fileExtension
        let tempArchiveURL = dstParent
            .appendingPathComponent(".fp-archive-\(UUID().uuidString).\(suffix)")
            .standardizedFileURL
        defer {
            if POSIXFileHelpers.existsNoFollow(at: tempArchiveURL) {
                _ = Darwin.unlink(tempArchiveURL.path)
            }
        }

        if isPlainTarDestination {
            try await createWithBSDTar(
                compressionFlags: [],
                destination: tempArchiveURL,
                workingParent: workingParent,
                dotSlashNames: safeDotSlashNames,
                stripDSStore: stripDSStore,
                extraEnv: extraEnv
            )
        } else {
            switch format {
            case .zip:
                var args = ["-r", "-y", "-q", tempArchiveURL.path] + safeDotSlashNames
                if stripDSStore {
                    args += ["-x", ".DS_Store", "*.DS_Store", "*/.DS_Store", "__MACOSX/*", "*/._*", "._*"]
                }
                let out = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/zip"),
                    arguments: args,
                    currentDirectoryURL: workingParent,
                    extraEnvironment: extraEnv,
                    timeout: limits.processTimeout,
                    maxOutputBytes: limits.maxProcessOutputBytes
                )
                guard out.terminationStatus == 0, out.terminationReason == .exit else {
                    throw FinderPlusError.archiveOperationFailed(out.stderrString)
                }

            case .tarGz:
                try await createWithBSDTar(
                    compressionFlags: ["-z"],
                    destination: tempArchiveURL,
                    workingParent: workingParent,
                    dotSlashNames: safeDotSlashNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )

            case .tarXz:
                try await createWithBSDTar(
                    compressionFlags: ["-J"],
                    destination: tempArchiveURL,
                    workingParent: workingParent,
                    dotSlashNames: safeDotSlashNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )

            case .tarZst:
                try await createWithBSDTar(
                    compressionFlags: ["--zstd"],
                    destination: tempArchiveURL,
                    workingParent: workingParent,
                    dotSlashNames: safeDotSlashNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )

            case .sevenZip:
                var succeededWith7z = false
                if let sevenZipBin = Self.findWorking7zBinary() {
                    var args = ["a", "-y"]
                    if stripDSStore {
                        args += ["-xr!.DS_Store", "-xr!__MACOSX"]
                    }
                    args += ["--", tempArchiveURL.path] + safeDotSlashNames
                    do {
                        let out = try await ProcessRunner.run(
                            executableURL: sevenZipBin,
                            arguments: args,
                            currentDirectoryURL: workingParent,
                            extraEnvironment: extraEnv,
                            timeout: limits.processTimeout,
                            maxOutputBytes: limits.maxProcessOutputBytes
                        )
                        if out.terminationStatus == 0 && out.terminationReason == .exit {
                            succeededWith7z = true
                        } else {
                            _ = Darwin.unlink(tempArchiveURL.path)
                        }
                    } catch let err as FinderPlusError where err == .operationCancelled {
                        throw err
                    } catch {
                        _ = Darwin.unlink(tempArchiveURL.path)
                    }
                }
                if !succeededWith7z {
                    try await createWithBSDTar(
                        compressionFlags: ["--format=7zip"],
                        destination: tempArchiveURL,
                        workingParent: workingParent,
                        dotSlashNames: safeDotSlashNames,
                        stripDSStore: stripDSStore,
                        extraEnv: extraEnv
                    )
                }
            }
        }

        guard POSIXFileHelpers.existsNoFollow(at: tempArchiveURL) else {
            throw FinderPlusError.archiveOperationFailed("Archiver produced no output file")
        }

        // Publish atomically using `renameatx_np(..., RENAME_EXCL)` — NEVER overwriting an existing archive!
        let publishedURL = try Self.publishExclusive(
            from: tempArchiveURL,
            preferredDestination: dstArchive,
            policy: collisionPolicy,
            isArchiveFile: true
        )

        progressHandler?(1.0)
        return publishedURL
    }

    private func createWithBSDTar(
        compressionFlags: [String],
        destination: URL,
        workingParent: URL,
        dotSlashNames: [String],
        stripDSStore: Bool,
        extraEnv: [String: String]
    ) async throws {
        var args = compressionFlags
        if stripDSStore {
            args += [
                "--exclude=.DS_Store",
                "--exclude=./.DS_Store",
                "--exclude=*/.DS_Store",
                "--exclude=__MACOSX",
                "--exclude=._*",
                "--exclude=*/._*"
            ]
        }
        args += ["-cf", destination.path, "-C", workingParent.path, "--"] + dotSlashNames

        let out = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: args,
            extraEnvironment: extraEnv,
            timeout: limits.processTimeout,
            maxOutputBytes: limits.maxProcessOutputBytes
        )
        guard out.terminationStatus == 0, out.terminationReason == .exit else {
            throw FinderPlusError.archiveOperationFailed(out.stderrString)
        }
    }

    // MARK: - Fail-Closed Output Parsers (`unzip -Z -l`, `tar -tvf`, `7zz l -slt`)

    static func parseUnzipListOutput(_ raw: String) -> [ArchiveEntry] {
        (try? parseUnzipListOutputStrict(raw)) ?? []
    }

    static func parseUnzipListOutputStrict(_ raw: String) throws -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []
        var expectedEntryCount: Int?
        var parsedRawEntryLines = 0

        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.dateFormat = "yyyyMMdd.HHmmss"

        let shortFormatter = DateFormatter()
        shortFormatter.locale = Locale(identifier: "en_US_POSIX")
        shortFormatter.dateFormat = "yy-MMM-dd HH:mm"

        for lineSub in raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(lineSub)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                continue
            }
            if line.hasPrefix("Archive:") || trimmed == "Empty zipfile." {
                continue
            }
            if line.hasPrefix("Zip file size:") {
                if let range = line.range(of: "number of entries:") {
                    let countStr = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    if let count = Int(countStr) {
                        expectedEntryCount = count
                    }
                }
                continue
            }
            if isUnzipSummaryLine(trimmed) {
                continue
            }

            guard let firstChar = line.first else {
                continue
            }

            if firstChar == "b" || firstChar == "c" || firstChar == "p" || firstChar == "s" {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe special file entry in zip archive: \(line)"
                )
            }

            guard firstChar == "-" || firstChar == "d" || firstChar == "l" || firstChar == "?" else {
                throw FinderPlusError.archiveOperationFailed(
                    "Unexpected unparseable zip listing line: \(line)"
                )
            }

            let scanner = LightweightTokenScanner(line)
            guard let perms = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let uncompStr = scanner.nextToken(),
                  let uncompSize = Int64(uncompStr),
                  let _ = scanner.nextToken(),
                  let compStr = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let dateOrTimestamp = scanner.nextToken() else {
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to parse zip listing entry: \(line)"
                )
            }

            let compSize = Int64(compStr)
            let modDate: Date?
            var entryPath: String

            if dateOrTimestamp.contains(".") && dateOrTimestamp.count >= 15 {
                modDate = isoFormatter.date(from: dateOrTimestamp)
                entryPath = scanner.remainingAfterSingleSpace()
            } else {
                guard let timeTok = scanner.nextToken() else {
                    throw FinderPlusError.archiveOperationFailed(
                        "Failed to parse zip listing timestamp: \(line)"
                    )
                }
                modDate = shortFormatter.date(from: "\(dateOrTimestamp) \(timeTok)")
                entryPath = scanner.remainingAfterSingleSpace()
            }

            guard !entryPath.isEmpty else {
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to parse zip entry path: \(line)"
                )
            }

            parsedRawEntryLines += 1

            if entryPath.hasPrefix("./") {
                entryPath = String(entryPath.dropFirst(2))
            }
            if entryPath.isEmpty || entryPath == "." || entryPath.hasPrefix("__MACOSX/") {
                continue
            }

            let isDir = perms.hasPrefix("d") || entryPath.hasSuffix("/")
            entries.append(ArchiveEntry(
                path: entryPath,
                uncompressedSize: uncompSize,
                compressedSize: compSize,
                modificationDate: modDate,
                isDirectory: isDir
            ))
        }

        if let expectedEntryCount, parsedRawEntryLines != expectedEntryCount {
            throw FinderPlusError.archiveOperationFailed(
                "Zip listing entry count mismatch: header reported \(expectedEntryCount), parsed \(parsedRawEntryLines)"
            )
        }
        return entries
    }

    private static func isUnzipSummaryLine(_ trimmed: String) -> Bool {
        // Matches: "3 files, 17 bytes uncompressed, 17 bytes compressed:  0.0%"
        // or "1 file, 3 bytes uncompressed, 3 bytes compressed:  0.0%"
        guard trimmed.contains(" bytes uncompressed, "),
              trimmed.contains(" bytes compressed:") else {
            return false
        }
        let scanner = LightweightTokenScanner(trimmed)
        guard let countTok = scanner.nextToken(),
              Int(countTok) != nil,
              let filesTok = scanner.nextToken(),
              filesTok == "file," || filesTok == "files," else {
            return false
        }
        return true
    }

    static func parseTarListOutput(_ raw: String) -> [ArchiveEntry] {
        (try? parseTarListOutputStrict(raw)) ?? []
    }

    static func parseTarListOutputStrict(_ raw: String) throws -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []

        for lineSub in raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(lineSub)
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }
            guard let firstChar = line.first else {
                continue
            }
            if firstChar == "b" || firstChar == "c" || firstChar == "p" || firstChar == "s" {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe special file entry in tar archive: \(line)"
                )
            }
            guard firstChar == "-" || firstChar == "d" || firstChar == "l" || firstChar == "h" else {
                throw FinderPlusError.archiveOperationFailed(
                    "Unexpected unparseable tar listing line: \(line)"
                )
            }

            let scanner = LightweightTokenScanner(line)
            guard let perms = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let sizeStr = scanner.nextToken(),
                  let size = Int64(sizeStr),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken()
            else {
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to parse tar listing entry: \(line)"
                )
            }

            var path = scanner.remainingAfterSingleSpace()
            if perms.hasPrefix("l") {
                guard let arrowRange = path.range(of: " -> ") else {
                    throw FinderPlusError.archiveOperationFailed(
                        "Malformed symlink entry in tar listing: \(line)"
                    )
                }
                path = String(path[..<arrowRange.lowerBound])
            } else if perms.hasPrefix("h") {
                guard let linkRange = path.range(of: " link to ") else {
                    throw FinderPlusError.archiveOperationFailed(
                        "Malformed hardlink entry in tar listing: \(line)"
                    )
                }
                let linkTarget = String(path[linkRange.upperBound...])
                try validateSafeArchiveEntryPath(linkTarget)
                path = String(path[..<linkRange.lowerBound])
            }

            guard !path.isEmpty else {
                throw FinderPlusError.archiveOperationFailed(
                    "Failed to parse tar entry path: \(line)"
                )
            }

            if path.hasPrefix("./") {
                path = String(path.dropFirst(2))
            }
            if path.isEmpty || path == "." || path.hasPrefix("__MACOSX/") {
                continue
            }

            let isDir = perms.hasPrefix("d") || path.hasSuffix("/")
            entries.append(ArchiveEntry(
                path: path,
                uncompressedSize: size,
                compressedSize: nil,
                modificationDate: nil,
                isDirectory: isDir
            ))
        }
        return entries
    }

    static func parse7zSltOutput(_ raw: String) -> [ArchiveEntry] {
        (try? parse7zSltOutputStrict(raw)) ?? []
    }

    static func parse7zSltOutputStrict(_ raw: String) throws -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []
        var currentFields: [String: String] = [:]

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        func flushCurrent() throws {
            defer { currentFields.removeAll(keepingCapacity: true) }
            guard !currentFields.isEmpty else { return }
            guard var path = currentFields["Path"], !path.isEmpty else {
                throw FinderPlusError.archiveOperationFailed(
                    "Malformed 7z listing block missing Path field"
                )
            }
            if currentFields["Type"] != nil && currentFields["Folder"] == nil && currentFields["Attributes"] == nil {
                return
            }
            if path.hasPrefix("./") {
                path = String(path.dropFirst(2))
            }
            if path.isEmpty || path == "." || path.hasPrefix("__MACOSX/") {
                return
            }

            let size: Int64
            if let rawSize = currentFields["Size"], !rawSize.isEmpty {
                guard let parsedSize = Int64(rawSize) else {
                    throw FinderPlusError.archiveOperationFailed(
                        "Malformed 7z entry size \"\(rawSize)\" for \"\(path)\""
                    )
                }
                size = parsedSize
            } else {
                size = 0
            }
            let packed = currentFields["Packed Size"].flatMap { $0.isEmpty ? nil : Int64($0) }
            let isFolder = (currentFields["Folder"] == "+")
                || (currentFields["Attributes"]?.hasPrefix("D") == true)
                || path.hasSuffix("/")
            let modifiedRaw = currentFields["Modified"].map { String($0.prefix(19)) }
            let modDate = modifiedRaw.flatMap { dateFormatter.date(from: $0) }

            entries.append(ArchiveEntry(
                path: path,
                uncompressedSize: size,
                compressedSize: packed,
                modificationDate: modDate,
                isDirectory: isFolder
            ))
        }

        for lineSub in raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = lineSub.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try flushCurrent()
                continue
            }
            if trimmed == "----------" {
                continue
            }
            if let eqRange = trimmed.range(of: " = ") {
                let key = String(trimmed[..<eqRange.lowerBound])
                let val = String(trimmed[eqRange.upperBound...])
                currentFields[key] = val
            } else if trimmed.hasSuffix(" =") {
                let key = String(trimmed.dropLast(2))
                currentFields[key] = ""
            } else {
                throw FinderPlusError.archiveOperationFailed(
                    "Unexpected unparseable 7z -slt listing line: \(trimmed)"
                )
            }
        }
        try flushCurrent()
        return entries
    }

    static func cleanArchiveStem(for archiveURL: URL) -> String {
        let name = archiveURL.lastPathComponent
        let lower = name.lowercased()
        let compoundSuffixes = [".tar.gz", ".tar.xz", ".tar.zst", ".tar.bz2"]
        var candidate: String?
        for suffix in compoundSuffixes where lower.hasSuffix(suffix) {
            candidate = String(name.dropLast(suffix.count))
            break
        }
        if candidate == nil, let dotIndex = name.lastIndex(of: ".") {
            candidate = String(name[..<dotIndex])
        }
        let rawStem = (candidate ?? name).trimmingCharacters(in: .whitespacesAndNewlines)
        if rawStem.isEmpty || rawStem == "." || rawStem == ".." || rawStem.contains("/") || rawStem.contains("\0") {
            return "Archive"
        }
        return rawStem
    }

    // MARK: - External Binary Discovery (Homebrew `7zz` / Non-Sandboxed Keka Helpers)

    private static func findWorking7zBinary() -> URL? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/7zz",
            "/usr/local/bin/7zz",
            "/opt/homebrew/bin/7z",
            "/Applications/Keka.app/Contents/MacOS/keka7zz"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            if path.contains("/Keka.app/") && hasInheritedAppSandboxEntitlement(atPath: path) {
                continue
            }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func findWorkingUnarBinary() -> URL? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/unar",
            "/usr/local/bin/unar",
            "/Applications/Keka.app/Contents/MacOS/kekaunar"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            if path.contains("/Keka.app/") && hasInheritedAppSandboxEntitlement(atPath: path) {
                continue
            }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func hasInheritedAppSandboxEntitlement(atPath binaryPath: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: binaryPath), options: .mappedIfSafe) else {
            return false
        }
        let needle = Data("com.apple.security.inherit".utf8)
        return data.range(of: needle) != nil
    }
}

// MARK: - Fast Whitespace Token Scanner Preserving Trailing Filename Spaces

private final class LightweightTokenScanner {
    private let characters: [Character]
    private var index: Int = 0

    init(_ line: String) {
        self.characters = Array(line)
    }

    func nextToken() -> String? {
        while index < characters.count && characters[index].isWhitespace {
            index += 1
        }
        guard index < characters.count else { return nil }
        let start = index
        while index < characters.count && !characters[index].isWhitespace {
            index += 1
        }
        return String(characters[start..<index])
    }

    func remainingAfterSingleSpace() -> String {
        if index < characters.count && characters[index] == " " {
            index += 1
        } else {
            while index < characters.count && characters[index].isWhitespace {
                index += 1
            }
        }
        guard index < characters.count else { return "" }
        return String(characters[index...])
    }
}
