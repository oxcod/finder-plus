import Foundation
import Darwin
import FinderPlusCore

// MARK: - Async Non-Blocking Process Runner

struct ProcessOutput: Sendable {
    let terminationStatus: Int32
    let terminationReason: Process.TerminationReason
    let stdout: Data
    let stderr: Data

    var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? String(decoding: stderr, as: UTF8.self)
    }
}

enum ProcessRunner {
    static let standardSearchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static func mergedEnvironment(extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let existingPath = env["PATH"] ?? ""
        if existingPath.isEmpty {
            env["PATH"] = standardSearchPath
        } else if !existingPath.contains("/opt/homebrew/bin") {
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
        }
        for (key, value) in extra {
            env[key] = value
        }
        return env
    }

    /// Runs a subprocess asynchronously without blocking Swift's cooperative pool or deadlocking on >64 KB pipes.
    static func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        extraEnvironment: [String: String] = [:]
    ) async throws -> ProcessOutput {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw FinderPlusError.ioFailure("Executable not found at \(executableURL.path)")
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            if let currentDirectoryURL {
                process.currentDirectoryURL = currentDirectoryURL
            }
            process.environment = mergedEnvironment(extra: extraEnvironment)

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = FileHandle.nullDevice

            final class DataBox: @unchecked Sendable {
                var data = Data()
            }
            let outBox = DataBox()
            let errBox = DataBox()
            let group = DispatchGroup()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            process.terminationHandler = { proc in
                group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    continuation.resume(returning: ProcessOutput(
                        terminationStatus: proc.terminationStatus,
                        terminationReason: proc.terminationReason,
                        stdout: outBox.data,
                        stderr: errBox.data
                    ))
                }
            }

            do {
                try process.run()
            } catch {
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()
                continuation.resume(throwing: FinderPlusError.ioFailure(error.localizedDescription))
            }
        }
    }

    /// Launches a GUI or CLI process detached without waiting for it to exit.
    static func spawnDetached(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        extraEnvironment: [String: String] = [:]
    ) throws {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        process.environment = mergedEnvironment(extra: extraEnvironment)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

// MARK: - Low-Level POSIX Filesystem Helpers

enum POSIXFileHelpers {
    struct StatMetadata: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: Int64
        let mtimeSec: Int64
        let mtimeNsec: Int64
        let modificationDate: Date

        var isDirectory: Bool { (mode & S_IFMT) == S_IFDIR }
        var isSymlink: Bool { (mode & S_IFMT) == S_IFLNK }
        var isRegularFile: Bool { (mode & S_IFMT) == S_IFREG }

        func isSameInode(as other: StatMetadata) -> Bool {
            device == other.device && inode == other.inode
        }
    }

    static func lstatInfo(at url: URL) -> StatMetadata? {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return nil }
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        let modDate = Date(
            timeIntervalSince1970: TimeInterval(sec) + TimeInterval(nsec) / 1_000_000_000.0
        )
        return StatMetadata(
            device: st.st_dev,
            inode: st.st_ino,
            mode: st.st_mode,
            size: Int64(st.st_size),
            mtimeSec: sec,
            mtimeNsec: nsec,
            modificationDate: modDate
        )
    }

    static func existsNoFollow(at url: URL) -> Bool {
        lstatInfo(at: url) != nil
    }

    static func captureManifestEntry(at url: URL) -> CreatedArtifactManifestEntry? {
        let clean = url.standardizedFileURL
        guard let st = lstatInfo(at: clean) else { return nil }
        return CreatedArtifactManifestEntry(
            url: clean,
            isDirectory: st.isDirectory && !st.isSymlink,
            isSymlink: st.isSymlink,
            device: Int32(st.device),
            inode: UInt64(st.inode),
            size: st.size,
            mtimeSec: st.mtimeSec,
            mtimeNsec: st.mtimeNsec
        )
    }

    static func validateFilename(_ name: String) throws {
        if let reason = BatchRenameEvaluator.validateFilename(name) {
            throw FinderPlusError.invalidFilename(reason)
        }
    }

    static func mapCocoaOrPOSIXError(_ error: Error, url: URL) -> FinderPlusError {
        if let fpError = error as? FinderPlusError {
            return fpError
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                return .itemNotFound(url)
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
                return .permissionDenied(url)
            case NSFileWriteFileExistsError:
                return .destinationAlreadyExists(url)
            case NSUserCancelledError:
                return .operationCancelled
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            switch Int32(nsError.code) {
            case ENOENT:
                return .itemNotFound(url)
            case EACCES, EPERM:
                return .permissionDenied(url)
            case EEXIST:
                return .destinationAlreadyExists(url)
            default:
                break
            }
        }
        return .ioFailure(error.localizedDescription)
    }

    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "xcodeproj", "xcworkspace",
        "playground", "rtfd", "pages", "key", "numbers"
    ]

    static func isPackageURL(_ url: URL, isDirectory: Bool) -> Bool {
        guard isDirectory else { return false }
        return packageExtensions.contains(url.pathExtension.lowercased())
    }

    /// Generates `name (2).ext`, `name (3).ext`, ... without clobbering any existing item.
    static func disambiguatedKeepBothURL(for targetURL: URL) -> URL {
        if !existsNoFollow(at: targetURL) {
            return targetURL
        }
        let parent = targetURL.deletingLastPathComponent()
        let isDir = lstatInfo(at: targetURL)?.isDirectory ?? targetURL.hasDirectoryPath
        let isPkg = isPackageURL(targetURL, isDirectory: isDir)
        let split = FileItem.splitFilename(targetURL.lastPathComponent, isDirectory: isDir, isPackage: isPkg)

        var counter = 2
        while true {
            let candidateName = split.ext.isEmpty
                ? "\(split.stem) (\(counter))"
                : "\(split.stem) (\(counter)).\(split.ext)"
            let candidateURL = parent.appendingPathComponent(candidateName, isDirectory: isDir).standardizedFileURL
            if !existsNoFollow(at: candidateURL) {
                return candidateURL
            }
            counter += 1
        }
    }

    /// Generates `name copy.ext` first, then `name (2).ext`, `name (3).ext` for same-folder copy / duplicate.
    static func disambiguatedDuplicateURL(for sourceURL: URL, in destinationDirectory: URL) -> URL {
        let isDir = lstatInfo(at: sourceURL)?.isDirectory ?? sourceURL.hasDirectoryPath
        let isPkg = isPackageURL(sourceURL, isDirectory: isDir)
        let split = FileItem.splitFilename(sourceURL.lastPathComponent, isDirectory: isDir, isPackage: isPkg)

        if !split.stem.hasSuffix(" copy") {
            let firstCopyName = split.ext.isEmpty
                ? "\(split.stem) copy"
                : "\(split.stem) copy.\(split.ext)"
            let firstCopyURL = destinationDirectory
                .appendingPathComponent(firstCopyName, isDirectory: isDir)
                .standardizedFileURL
            if !existsNoFollow(at: firstCopyURL) {
                return firstCopyURL
            }
        }

        let baseStem = split.stem.hasSuffix(" copy")
            ? String(split.stem.dropLast(5))
            : split.stem
        let baseName = split.ext.isEmpty ? baseStem : "\(baseStem).\(split.ext)"
        let baseTarget = destinationDirectory.appendingPathComponent(baseName, isDirectory: isDir).standardizedFileURL
        return disambiguatedKeepBothURL(for: baseTarget)
    }

    /// Performs a rename supporting case-only rename (`readme.md -> README.md`) on case-insensitive APFS via a two-step temp hop.
    static func renameSingleItem(from sourceURL: URL, to destinationURL: URL) throws {
        let src = sourceURL.standardizedFileURL
        let dst = destinationURL.standardizedFileURL
        if src.path == dst.path {
            return
        }

        guard let srcStat = lstatInfo(at: src) else {
            throw FinderPlusError.itemNotFound(src)
        }

        let fm = FileManager.default
        if let dstStat = lstatInfo(at: dst) {
            if srcStat.isSameInode(as: dstStat) {
                let parent = src.deletingLastPathComponent()
                let tempURL = parent.appendingPathComponent(".fp-case-hop-\(UUID().uuidString)")
                do {
                    try fm.moveItem(at: src, to: tempURL)
                } catch {
                    throw mapCocoaOrPOSIXError(error, url: src)
                }
                do {
                    try fm.moveItem(at: tempURL, to: dst)
                } catch {
                    try? fm.moveItem(at: tempURL, to: src)
                    throw mapCocoaOrPOSIXError(error, url: dst)
                }
                return
            } else {
                throw FinderPlusError.destinationAlreadyExists(dst)
            }
        }

        do {
            try fm.moveItem(at: src, to: dst)
        } catch {
            throw mapCocoaOrPOSIXError(error, url: src)
        }
    }

    /// Executes a cycle-safe two-phase atomic rename for `[sourceURL: destinationURL]` pairs.
    static func executeCycleSafeBatchMove(pairs: [(source: URL, destination: URL)]) throws {
        let activePairs = pairs.map { ($0.source.standardizedFileURL, $0.destination.standardizedFileURL) }
            .filter { $0.0.path != $0.1.path }
        guard !activePairs.isEmpty else { return }

        var sourceInodes: [(dev: dev_t, ino: ino_t)] = []
        sourceInodes.reserveCapacity(activePairs.count)
        for (src, _) in activePairs {
            guard let st = lstatInfo(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
            sourceInodes.append((st.device, st.inode))
        }

        let sourceLowerPaths = Set(activePairs.map { $0.0.path.lowercased() })
        var requiresTwoPhase = false

        for (_, dst) in activePairs {
            if sourceLowerPaths.contains(dst.path.lowercased()) {
                requiresTwoPhase = true
            }
            if let dstStat = lstatInfo(at: dst) {
                let belongsToBatch = sourceInodes.contains { $0.dev == dstStat.device && $0.ino == dstStat.inode }
                if belongsToBatch {
                    requiresTwoPhase = true
                } else {
                    throw FinderPlusError.destinationAlreadyExists(dst)
                }
            }
        }

        let fm = FileManager.default
        if !requiresTwoPhase {
            var completed: [(source: URL, destination: URL)] = []
            do {
                for (src, dst) in activePairs {
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: src, to: dst)
                    completed.append((src, dst))
                }
            } catch {
                for (src, dst) in completed.reversed() {
                    try? fm.moveItem(at: dst, to: src)
                }
                throw mapCocoaOrPOSIXError(error, url: activePairs[0].0)
            }
            return
        }

        // Phase 1: Move all sources to temporary `.fp-rename-<uuid>` siblings.
        var staged: [(source: URL, temp: URL, destination: URL)] = []
        staged.reserveCapacity(activePairs.count)
        do {
            for (src, dst) in activePairs {
                let parent = src.deletingLastPathComponent()
                let temp = parent.appendingPathComponent(".fp-rename-\(UUID().uuidString)")
                try fm.moveItem(at: src, to: temp)
                staged.append((src, temp, dst))
            }
        } catch {
            for entry in staged.reversed() {
                try? fm.moveItem(at: entry.temp, to: entry.source)
            }
            throw mapCocoaOrPOSIXError(error, url: activePairs[0].0)
        }

        // Phase 2: Move all temporary intermediates to final destinations.
        var finalized: [(source: URL, temp: URL, destination: URL)] = []
        finalized.reserveCapacity(staged.count)
        do {
            for entry in staged {
                try fm.createDirectory(at: entry.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: entry.temp, to: entry.destination)
                finalized.append(entry)
            }
        } catch {
            for entry in finalized.reversed() {
                try? fm.moveItem(at: entry.destination, to: entry.temp)
            }
            for entry in staged.reversed() {
                try? fm.moveItem(at: entry.temp, to: entry.source)
            }
            throw mapCocoaOrPOSIXError(error, url: staged[0].destination)
        }
    }
}
