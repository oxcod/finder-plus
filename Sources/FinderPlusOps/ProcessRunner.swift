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
    static let defaultMaxOutputBytes: Int = 32 * 1024 * 1024
    static let defaultTimeout: TimeInterval = 300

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

    private final class ExecutionController: @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private let maxOutputBytes: Int
        private var continuation: CheckedContinuation<ProcessOutput, Error>?
        private var stdoutData = Data()
        private var stderrData = Data()
        private var totalBytesRead: Int = 0
        private var started: Bool = false
        private var cancelled: Bool = false
        private var finished: Bool = false
        private var terminationTriggered: Bool = false
        private var timeoutTimer: DispatchSourceTimer?
        private var sigkillWorkItem: DispatchWorkItem?

        init(process: Process, maxOutputBytes: Int) {
            self.process = process
            self.maxOutputBytes = max(1, maxOutputBytes)
        }

        var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        /// Registers the continuation and returns `false` if cancellation already happened before launch.
        func registerContinuation(_ cont: CheckedContinuation<ProcessOutput, Error>) -> Bool {
            lock.lock()
            if cancelled || finished {
                finished = true
                lock.unlock()
                cont.resume(throwing: FinderPlusError.operationCancelled)
                return false
            }
            continuation = cont
            lock.unlock()
            return true
        }

        func installTimeout(seconds: TimeInterval) {
            guard seconds > 0 else { return }
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            let ns = UInt64(min(seconds, 86_400) * 1_000_000_000.0)
            timer.schedule(deadline: .now() + .nanoseconds(Int(min(ns, UInt64(Int.max)))))
            timer.setEventHandler { [weak self] in
                self?.fail(
                    with: FinderPlusError.ioFailure(
                        "Subprocess timed out after \(String(format: "%.2f", seconds))s"
                    )
                )
            }
            lock.lock()
            if finished {
                lock.unlock()
                timer.cancel()
                return
            }
            timeoutTimer = timer
            lock.unlock()
            timer.resume()
        }

        /// Marks the process as launched; returns `false` if cancellation raced before/during launch.
        func markStarted() -> Bool {
            lock.lock()
            started = true
            if cancelled || finished {
                terminateProcessLocked()
                let cont = finishLocked()
                lock.unlock()
                cont?.resume(throwing: FinderPlusError.operationCancelled)
                return false
            }
            lock.unlock()
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            if finished {
                terminateProcessLocked()
                lock.unlock()
                return
            }
            terminateProcessLocked()
            let cont = finishLocked()
            lock.unlock()
            cont?.resume(throwing: FinderPlusError.operationCancelled)
        }

        func appendChunk(_ bytes: UnsafeRawBufferPointer, isStderr: Bool) -> Bool {
            lock.lock()
            if finished {
                lock.unlock()
                return false
            }
            let (newTotal, overflow) = totalBytesRead.addingReportingOverflow(bytes.count)
            if overflow || newTotal > maxOutputBytes {
                terminateProcessLocked()
                let cont = finishLocked()
                let limit = maxOutputBytes
                lock.unlock()
                cont?.resume(throwing: FinderPlusError.ioFailure(
                    "Subprocess output exceeded limit of \(limit) bytes"
                ))
                return false
            }
            totalBytesRead = newTotal
            if isStderr {
                stderrData.append(bytes.bindMemory(to: UInt8.self))
            } else {
                stdoutData.append(bytes.bindMemory(to: UInt8.self))
            }
            lock.unlock()
            return true
        }

        func noteProcessExited() {
            lock.lock()
            sigkillWorkItem?.cancel()
            sigkillWorkItem = nil
            lock.unlock()
        }

        func completeNormally(status: Int32, reason: Process.TerminationReason) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            let out = stdoutData
            let err = stderrData
            let cont = finishLocked()
            lock.unlock()
            cont?.resume(returning: ProcessOutput(
                terminationStatus: status,
                terminationReason: reason,
                stdout: out,
                stderr: err
            ))
        }

        func fail(with error: Error) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            terminateProcessLocked()
            let cont = finishLocked()
            lock.unlock()
            cont?.resume(throwing: error)
        }

        private func finishLocked() -> CheckedContinuation<ProcessOutput, Error>? {
            finished = true
            timeoutTimer?.cancel()
            timeoutTimer = nil
            let cont = continuation
            continuation = nil
            return cont
        }

        private func terminateProcessLocked() {
            guard started, !terminationTriggered else { return }
            terminationTriggered = true
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            let killItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillRunning = self.process.isRunning && self.process.processIdentifier == pid
                self.lock.unlock()
                if stillRunning && pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            sigkillWorkItem = killItem
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .milliseconds(250),
                execute: killItem
            )
        }
    }

    private static func drainPipe(
        handle: FileHandle,
        isStderr: Bool,
        controller: ExecutionController
    ) {
        defer { try? handle.close() }
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while !controller.isFinished {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if n > 0 {
                let keepGoing = buffer.withUnsafeBytes { rawBuf in
                    controller.appendChunk(
                        UnsafeRawBufferPointer(rebasing: rawBuf.prefix(n)),
                        isStderr: isStderr
                    )
                }
                if !keepGoing {
                    break
                }
            } else if n == 0 {
                break
            } else {
                if errno == EINTR {
                    continue
                }
                break
            }
        }
    }

    /// Runs a subprocess asynchronously without blocking Swift's cooperative pool or deadlocking on >64 KB pipes.
    /// Enforces bounded stdout/stderr buffering, Task cancellation (SIGTERM -> SIGKILL), and optional timeout.
    static func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        extraEnvironment: [String: String] = [:],
        timeout: TimeInterval? = defaultTimeout,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) async throws -> ProcessOutput {
        if Task.isCancelled {
            throw FinderPlusError.operationCancelled
        }
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw FinderPlusError.ioFailure("Executable not found at \(executableURL.path)")
        }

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

        let controller = ExecutionController(process: process, maxOutputBytes: maxOutputBytes)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard controller.registerContinuation(continuation) else {
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    return
                }

                if let timeout, timeout > 0 {
                    controller.installTimeout(seconds: timeout)
                }

                let group = DispatchGroup()
                group.enter()
                group.enter()

                process.terminationHandler = { proc in
                    controller.noteProcessExited()
                    group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                        controller.completeNormally(
                            status: proc.terminationStatus,
                            reason: proc.terminationReason
                        )
                    }
                }

                do {
                    try process.run()
                } catch {
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    group.leave()
                    group.leave()
                    controller.fail(with: FinderPlusError.ioFailure(error.localizedDescription))
                    return
                }

                // Close parent copies of write ends so pipe readers always see EOF once child exits.
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                DispatchQueue.global(qos: .userInitiated).async {
                    drainPipe(handle: stdoutPipe.fileHandleForReading, isStderr: false, controller: controller)
                    group.leave()
                }

                DispatchQueue.global(qos: .userInitiated).async {
                    drainPipe(handle: stderrPipe.fileHandleForReading, isStderr: true, controller: controller)
                    group.leave()
                }

                _ = controller.markStarted()
            }
        } onCancel: {
            controller.cancel()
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

    enum LstatOutcome: Sendable, Equatable {
        case ok(StatMetadata)
        case failed(Int32)
    }

    static func lstatInfo(at url: URL) -> StatMetadata? {
        switch lstatWithErrno(at: url) {
        case .ok(let info):
            return info
        case .failed:
            return nil
        }
    }

    static func lstatWithErrno(at url: URL) -> LstatOutcome {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            return .failed(errno)
        }
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        let modDate = Date(
            timeIntervalSince1970: TimeInterval(sec) + TimeInterval(nsec) / 1_000_000_000.0
        )
        return .ok(StatMetadata(
            device: st.st_dev,
            inode: st.st_ino,
            mode: st.st_mode,
            size: Int64(st.st_size),
            mtimeSec: sec,
            mtimeNsec: nsec,
            modificationDate: modDate
        ))
    }

    /// Atomically renames `sourceName` in `sourceDirFD` to `destName` in `destDirFD` ONLY if `destName` does not exist.
    /// Returns `0` on success, or the POSIX `errno` (such as `EEXIST`) on failure. Never overwrites existing destinations.
    static func renameExclusive(
        sourceDirFD: Int32,
        sourceName: String,
        destDirFD: Int32,
        destName: String,
        allowRegularFileLinkFallback: Bool = false
    ) -> Int32 {
        let rc = sourceName.withCString { srcCStr in
            destName.withCString { dstCStr in
                Darwin.renameatx_np(sourceDirFD, srcCStr, destDirFD, dstCStr, UInt32(RENAME_EXCL))
            }
        }
        if rc == 0 {
            return 0
        }
        let err = errno
        if allowRegularFileLinkFallback && err == ENOTSUP {
            let linkRC = sourceName.withCString { srcCStr in
                destName.withCString { dstCStr in
                    Darwin.linkat(sourceDirFD, srcCStr, destDirFD, dstCStr, 0)
                }
            }
            if linkRC == 0 {
                _ = sourceName.withCString { srcCStr in
                    Darwin.unlinkat(sourceDirFD, srcCStr, 0)
                }
                return 0
            }
            return errno
        }
        return err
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
