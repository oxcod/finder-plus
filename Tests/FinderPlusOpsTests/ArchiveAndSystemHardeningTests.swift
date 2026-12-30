import Foundation
import Darwin
import Testing
import FinderPlusCore
@testable import FinderPlusOps

// MARK: - Isolated Sandbox Helper

private struct HardeningSandbox {
    let rootURL: URL

    init(prefix: String = "fp-hardening") throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.rootURL = dir.standardizedFileURL
    }

    func cleanup() {
        if let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: nil) {
            while let item = enumerator.nextObject() as? URL {
                if let st = POSIXFileHelpers.lstatInfo(at: item), st.isDirectory && !st.isSymlink {
                    _ = Darwin.chmod(item.path, mode_t(0o755))
                }
            }
        }
        try? FileManager.default.removeItem(at: rootURL)
    }

    func url(_ relativePath: String, isDirectory: Bool = false) -> URL {
        rootURL.appendingPathComponent(relativePath, isDirectory: isDirectory).standardizedFileURL
    }

    @discardableResult
    func writeText(_ text: String, at relativePath: String) throws -> URL {
        let fileURL = url(relativePath)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: fileURL)
        return fileURL
    }

    func readText(at fileURL: URL) throws -> String {
        String(decoding: try Data(contentsOf: fileURL), as: UTF8.self)
    }

    static var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FinderPlusOpsTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .standardizedFileURL
    }
}

// MARK: - Controllable Fault-Injecting SystemIntegration Backend

private actor FaultySystemIntegrationBackend: SystemIntegrationBackendProtocol {
    var nsFileViewer: String?
    var folderHandler: String?
    var finderBools: [String: Bool]

    var activeTransactionDepth = 0
    var maxObservedConcurrency = 0
    var writeDelayNs: UInt64 = 0

    var failOnWriteFolderHandler = false
    var failOnWriteCreateDesktop = false
    var failOnRollbackViewer = false
    var tamperFolderHandlerReadback: String? = nil

    init(
        nsFileViewer: String? = nil,
        folderHandler: String? = "com.apple.finder",
        finderBools: [String: Bool] = [:],
        writeDelayNs: UInt64 = 0
    ) {
        self.nsFileViewer = nsFileViewer
        self.folderHandler = folderHandler
        self.finderBools = finderBools
        self.writeDelayNs = writeDelayNs
    }

    func configure(
        failOnWriteFolderHandler: Bool = false,
        failOnWriteCreateDesktop: Bool = false,
        failOnRollbackViewer: Bool = false,
        tamperFolderHandlerReadback: String? = nil
    ) {
        self.failOnWriteFolderHandler = failOnWriteFolderHandler
        self.failOnWriteCreateDesktop = failOnWriteCreateDesktop
        self.failOnRollbackViewer = failOnRollbackViewer
        self.tamperFolderHandlerReadback = tamperFolderHandlerReadback
    }

    private func recordConcurrencyStep() async {
        activeTransactionDepth += 1
        if activeTransactionDepth > maxObservedConcurrency {
            maxObservedConcurrency = activeTransactionDepth
        }
        if writeDelayNs > 0 {
            try? await Task.sleep(nanoseconds: writeDelayNs)
        }
        activeTransactionDepth -= 1
    }

    func readGlobalNSFileViewer() async -> String? {
        await recordConcurrencyStep()
        return nsFileViewer
    }

    func writeGlobalNSFileViewer(_ bundleID: String?) async throws {
        await recordConcurrencyStep()
        if failOnRollbackViewer && bundleID != FinderReplacementStatus.finderPlusBundleIdentifier {
            throw FinderPlusError.systemIntegrationFailed("Injected rollback failure on NSFileViewer")
        }
        nsFileViewer = bundleID
    }

    func readDefaultFolderHandlerBundleID() async -> String? {
        await recordConcurrencyStep()
        return tamperFolderHandlerReadback ?? folderHandler
    }

    func writeDefaultFolderHandler(bundleID: String, appBundleURL: URL?) async throws {
        await recordConcurrencyStep()
        if failOnWriteFolderHandler && bundleID == FinderReplacementStatus.finderPlusBundleIdentifier {
            throw FinderPlusError.systemIntegrationFailed("Injected LaunchServices write failure")
        }
        folderHandler = bundleID
    }

    func readFinderBool(key: String) async -> Bool? {
        finderBools[key]
    }

    func writeFinderBool(key: String, value: Bool?) async throws {
        await recordConcurrencyStep()
        if failOnWriteCreateDesktop && key == "CreateDesktop" && value == false {
            throw FinderPlusError.systemIntegrationFailed("Injected CreateDesktop write failure")
        }
        if let value {
            finderBools[key] = value
        } else {
            finderBools.removeValue(forKey: key)
        }
    }

    func relaunchAppleFinderIfNeeded(shouldActivate: Bool) async {}
}

// MARK: - Hardening Regression Test Suite

@Suite("Archive, ProcessRunner & SystemIntegration Hardening Tests")
struct ArchiveAndSystemHardeningTests {

    // MARK: - P0-05: Exclusive Archive Publication (`RENAME_EXCL`) & Zero Overwrites

    @Test("P0-05: createArchive publishes via RENAME_EXCL without overwriting existing files, disambiguates cleanly, handles exhaustion, and survives concurrent races")
    func archiveExclusivePublishAndConcurrency() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p0-05")
        defer { sandbox.cleanup() }

        let archiveService = ArchiveService()
        let srcFile = try sandbox.writeText("fresh-archive-payload", at: "Src/hello.txt")
        let outDir = sandbox.url("Out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // 1. Strict `.failIfExists`: existing file MUST survive untouched, throws `.destinationAlreadyExists`, zero temp residue.
        let existingZip = try sandbox.writeText("PRECIOUS-EXISTING-ZIP", at: "Out/Archive.zip")
        await #expect(throws: FinderPlusError.destinationAlreadyExists(existingZip)) {
            _ = try await archiveService.createArchive(
                from: [srcFile],
                destinationArchiveURL: existingZip,
                format: .zip,
                stripDSStore: true,
                collisionPolicy: .failIfExists,
                progressHandler: nil
            )
        }
        #expect(try sandbox.readText(at: existingZip) == "PRECIOUS-EXISTING-ZIP")
        let leftover1 = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        #expect(!leftover1.contains { $0.hasPrefix(".fp-archive-") })

        // 2. Default `.autoDisambiguate`: NEVER overwrites `Archive.zip`, publishes `Archive (2).zip` atomically!
        let published2 = try await archiveService.createArchive(
            from: [srcFile],
            destinationArchiveURL: existingZip,
            format: .zip,
            stripDSStore: true,
            progressHandler: nil
        )
        #expect(published2.lastPathComponent == "Archive (2).zip")
        #expect(try sandbox.readText(at: existingZip) == "PRECIOUS-EXISTING-ZIP")
        let entries2 = try await archiveService.listContents(of: published2)
        #expect(entries2.map(\.name) == ["hello.txt"])

        // 3. Compound extension disambiguation (`.tar.gz` -> `pack (2).tar.gz`).
        let existingTarGz = try sandbox.writeText("OLD-TAR-GZ", at: "Out/pack.tar.gz")
        let publishedTarGz2 = try await archiveService.createArchive(
            from: [srcFile],
            destinationArchiveURL: existingTarGz,
            format: .tarGz,
            stripDSStore: true,
            progressHandler: nil
        )
        #expect(publishedTarGz2.lastPathComponent == "pack (2).tar.gz")
        #expect(try sandbox.readText(at: existingTarGz) == "OLD-TAR-GZ")

        // 4. Disambiguation exhaustion throws `.destinationAlreadyExists` and cleans up temp archive!
        let exhaustedBase = try sandbox.writeText("BASE", at: "Out/Full.zip")
        let exhausted2 = try sandbox.writeText("TWO", at: "Out/Full (2).zip")
        let exhausted3 = try sandbox.writeText("THREE", at: "Out/Full (3).zip")
        await #expect(throws: FinderPlusError.destinationAlreadyExists(exhaustedBase)) {
            _ = try await archiveService.createArchive(
                from: [srcFile],
                destinationArchiveURL: exhaustedBase,
                format: .zip,
                stripDSStore: true,
                collisionPolicy: .autoDisambiguate(maxAttempts: 2),
                progressHandler: nil
            )
        }
        #expect(try sandbox.readText(at: exhaustedBase) == "BASE")
        #expect(try sandbox.readText(at: exhausted2) == "TWO")
        #expect(try sandbox.readText(at: exhausted3) == "THREE")
        let leftoverAfterExhaust = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        #expect(!leftoverAfterExhaust.contains { $0.hasPrefix(".fp-archive-") })

        // 5. Concurrent compression race: 4 tasks targeting the exact same `Race.zip` produce 4 distinct valid archives!
        let raceTarget = sandbox.url("Out/Race.zip")
        let raceResults = try await withThrowingTaskGroup(of: URL.self) { group in
            for idx in 0..<4 {
                let uniqueFile = try sandbox.writeText("race-payload-\(idx)", at: "RaceSrc\(idx)/item.txt")
                group.addTask {
                    try await archiveService.createArchive(
                        from: [uniqueFile],
                        destinationArchiveURL: raceTarget,
                        format: .zip,
                        stripDSStore: true,
                        progressHandler: nil
                    )
                }
            }
            var urls: [URL] = []
            for try await url in group {
                urls.append(url)
            }
            return urls
        }
        let uniqueNames = Set(raceResults.map(\.lastPathComponent))
        #expect(uniqueNames == Set(["Race.zip", "Race (2).zip", "Race (3).zip", "Race (4).zip"]))
        let finalOutContents = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        #expect(!finalOutContents.contains { $0.hasPrefix(".fp-archive-") })
    }

    // MARK: - P1-25: Fail-Closed Security Validation, Resource Caps & ProcessRunner Hardening

    @Test("P1-25: Post-extraction validation is fail-closed on missing root, unreadable subdirs, special files, and resource caps")
    func archivePostExtractionFailClosedValidation() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-25-post")
        defer { sandbox.cleanup() }

        // 1. Missing root directory MUST throw (never silently return!).
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(
                in: sandbox.url("DoesNotExist", isDirectory: true)
            )
        }

        // 2. Regular file passed as root MUST throw.
        let regularFile = try sandbox.writeText("not-a-dir", at: "plain.txt")
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(in: regularFile)
        }

        // 3. Unreadable `0o000` subdirectory MUST fail closed (never silently skip!).
        let lockedRoot = sandbox.url("LockedTree", isDirectory: true)
        let lockedSub = lockedRoot.appendingPathComponent("SecretSub", isDirectory: true)
        try sandbox.writeText("hidden", at: "LockedTree/SecretSub/payload.txt")
        #expect(Darwin.chmod(lockedSub.path, mode_t(0o000)) == 0)
        defer { _ = Darwin.chmod(lockedSub.path, mode_t(0o755)) }
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(in: lockedRoot)
        }

        // 4. Special file (FIFO) inside extracted tree MUST be rejected!
        let fifoRoot = sandbox.url("FifoTree", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoRoot, withIntermediateDirectories: true)
        let fifoPath = fifoRoot.appendingPathComponent("sneaky.fifo").path
        #expect(Darwin.mkfifo(fifoPath, mode_t(0o600)) == 0)
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(in: fifoRoot)
        }

        // 5. Post-extraction actual entry count & total byte caps are strictly enforced!
        let cappedRoot = sandbox.url("CappedTree", isDirectory: true)
        try sandbox.writeText("1234567890", at: "CappedTree/a.txt")
        try sandbox.writeText("1234567890", at: "CappedTree/b.txt")

        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(
                in: cappedRoot,
                limits: ArchiveExtractionLimits(maxEntryCount: 1)
            )
        }
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(
                in: cappedRoot,
                limits: ArchiveExtractionLimits(maxTotalUncompressedBytes: 15)
            )
        }
        // Within bounds succeeds:
        try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(
            in: cappedRoot,
            limits: ArchiveExtractionLimits(maxEntryCount: 5, maxTotalUncompressedBytes: 100)
        )
    }

    @Test("P1-25: Strict archive listing parsers fail closed and extractArchive enforces entry count, byte size, and disk space caps")
    func archiveStrictParsersAndPreFlightCaps() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-25-caps")
        defer { sandbox.cleanup() }

        // 1. Strict unzip parser rejects malformed lines, unexpected lines, special files, and entry-count mismatches.
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseUnzipListOutputStrict("""
            Archive:  /tmp/bad.zip
            Zip file size: 120 bytes, number of entries: 1
            -rw-r--r-- malformed_line_missing_columns
            """)
        }
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseUnzipListOutputStrict("""
            Archive:  /tmp/bad.zip
            UNEXPECTED_INJECTED_LINE ../evil.sh
            """)
        }
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseUnzipListOutputStrict("""
            Archive:  /tmp/bad.zip
            Zip file size: 120 bytes, number of entries: 2
            -rw-r--r--  3.0 unx        2 tx        2 stor 20261230.234506 ok.txt
            1 file, 2 bytes uncompressed, 2 bytes compressed:  0.0%
            """)
        }

        // 2. Strict tar parser rejects malformed lines, special files, and escaping hardlinks.
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseTarListOutputStrict("garbage line without permissions")
        }
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseTarListOutputStrict("prw-r--r--  0 pkq staff 0 Dec 30 23:45 sneaky.fifo")
        }
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseTarListOutputStrict("hrw-r--r--  0 pkq staff 0 Dec 30 23:45 decoy.txt link to ../../etc/passwd")
        }
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parseTarListOutputStrict("lrwxr-xr-x  0 pkq staff 0 Dec 30 23:45 broken_symlink_no_arrow")
        }

        // 3. Strict 7z -slt parser rejects malformed blocks and invalid sizes.
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parse7zSltOutputStrict("NOT_A_KEY_VALUE_LINE")
        }
        #expect(throws: FinderPlusError.self) {
            _ = try ArchiveService.parse7zSltOutputStrict("""
            Path = bad.bin
            Folder = -
            Size = not-a-number
            """)
        }

        // 4. End-to-end extractArchive enforces entry count, total uncompressed size, and disk headroom BEFORE unpacking!
        let srcDir = sandbox.url("Pack", isDirectory: true)
        try sandbox.writeText(String(repeating: "A", count: 512), at: "Pack/one.txt")
        try sandbox.writeText(String(repeating: "B", count: 512), at: "Pack/two.txt")

        let standardService = ArchiveService()
        let zipURL = sandbox.url("pack.zip")
        _ = try await standardService.createArchive(
            from: [srcDir],
            destinationArchiveURL: zipURL,
            format: .zip,
            stripDSStore: true,
            progressHandler: nil
        )

        let outDir = sandbox.url("Out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // Entry count cap exceeded:
        let entryCappedService = ArchiveService(limits: ArchiveExtractionLimits(maxEntryCount: 1))
        await #expect(throws: FinderPlusError.self) {
            _ = try await entryCappedService.extractArchive(at: zipURL, to: outDir)
        }

        // Uncompressed byte cap exceeded:
        let byteCappedService = ArchiveService(limits: ArchiveExtractionLimits(maxTotalUncompressedBytes: 256))
        await #expect(throws: FinderPlusError.self) {
            _ = try await byteCappedService.extractArchive(at: zipURL, to: outDir)
        }

        // Disk space headroom exceeded:
        let diskCappedService = ArchiveService(limits: ArchiveExtractionLimits(minFreeDiskHeadroomBytes: Int64.max - 1024))
        await #expect(throws: FinderPlusError.self) {
            _ = try await diskCappedService.extractArchive(at: zipURL, to: outDir)
        }

        // Ensure zero staging directories leaked in `outDir`!
        let outEntries = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        #expect(outEntries.isEmpty)
    }

    @Test("P1-25: ProcessRunner enforces output byte caps, timeouts, and Task cancellation termination")
    func processRunnerCapsTimeoutAndCancellation() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-25-proc")
        defer { sandbox.cleanup() }

        // 1. Output byte cap terminates child and fails cleanly.
        await #expect(throws: FinderPlusError.self) {
            _ = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: ["-c", "import sys; sys.stdout.write('X' * 65536); sys.stdout.flush()"],
                timeout: 10,
                maxOutputBytes: 256
            )
        }

        // 2. Timeout kills long-running child quickly.
        let timeoutStart = Date()
        await #expect(throws: FinderPlusError.self) {
            _ = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["15"],
                timeout: 0.25,
                maxOutputBytes: 4096
            )
        }
        #expect(Date().timeIntervalSince(timeoutStart) < 3.0)

        // 3. Task cancellation kills the child process and throws `.operationCancelled`.
        let pidFile = sandbox.url("child.pid")
        let cancelStart = Date()
        let task = Task<ProcessOutput, Error> {
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "echo $$ > '\(pidFile.path)'; exec /bin/sleep 30"],
                timeout: 30,
                maxOutputBytes: 4096
            )
        }

        // Wait until child has written its PID (up to 2s).
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: pidFile.path),
               let content = try? sandbox.readText(at: pidFile),
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected ProcessRunner task to throw operationCancelled")
        } catch let err as FinderPlusError {
            #expect(err == .operationCancelled)
        }
        #expect(Date().timeIntervalSince(cancelStart) < 3.0)

        // Verify the child PID is actually terminated (no orphaned `sleep 30`).
        if let rawPID = try? sandbox.readText(at: pidFile).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = pid_t(rawPID), pid > 0 {
            var exited = false
            for _ in 0..<40 {
                if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                    exited = true
                    break
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            #expect(exited == true)
        }
    }

    // MARK: - P1-26: Transaction Serialization, Cross-Process `flock`, Exclusive Backup & Rollback

    @Test("P1-26: SystemIntegrationService serializes concurrent transactions, honors cross-process flock, validates exclusive backups, and rolls back partial activation failures")
    func systemIntegrationSerializationFlockExclusiveBackupAndRollback() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-26")
        defer { sandbox.cleanup() }

        let fakeExec = try sandbox.writeText("#!/bin/sh\necho ok\n", at: "App/FinderPlus")
        _ = Darwin.chmod(fakeExec.path, 0o755)
        let backupURL = sandbox.url("backup.json")
        let cliDir = sandbox.url("bin", isDirectory: true)

        // 1. Concurrent activate + activate + restore MUST serialize across `await` suspension points (`maxObservedConcurrency == 1`).
        let backend = FaultySystemIntegrationBackend(
            nsFileViewer: "com.initial.viewer",
            folderHandler: "com.initial.folder",
            finderBools: ["CreateDesktop": true, "QuitMenuItem": false],
            writeDelayNs: 25_000_000
        )
        let service = SystemIntegrationService(
            backupFileURL: backupURL,
            cliDirectories: [cliDir],
            defaultExecutableURL: fakeExec,
            backend: backend
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try await service.activateAsDefaultFileManager(
                    installCLI: true,
                    allowQuitFinder: true,
                    hideFinderDesktop: true
                )
            }
            group.addTask {
                _ = try await service.activateAsDefaultFileManager(
                    installCLI: true,
                    allowQuitFinder: false,
                    hideFinderDesktop: false
                )
            }
            for try await _ in group {}
        }
        #expect(await backend.maxObservedConcurrency == 1)

        // Original pre-activation backup snapshot MUST preserve `com.initial.viewer` and `com.initial.folder`!
        let restored = try await service.restoreAppleFinder()
        #expect(restored.currentNSFileViewer == "com.initial.viewer")
        #expect(restored.currentFolderHandlerBundleID == "com.initial.folder")
        #expect(!restored.hasBackupSnapshot)

        // 2. Cross-process `flock`: external process holding LOCK_EX blocks `activateAsDefaultFileManager` until lock is released!
        let lockPath = service.transactionLockFileURL.path
        let readyFile = sandbox.url("lock-ready")
        let holderTask = Task {
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: [
                    "-c",
                    """
                    import fcntl, os, time
                    os.makedirs(os.path.dirname('\(lockPath)'), exist_ok=True)
                    fd = os.open('\(lockPath)', os.O_CREAT | os.O_RDWR, 0o600)
                    fcntl.flock(fd, fcntl.LOCK_EX)
                    open('\(readyFile.path)', 'w').write('locked')
                    time.sleep(0.35)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    os.close(fd)
                    """
                ]
            )
        }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: readyFile.path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let waitStart = Date()
        _ = try await service.activateAsDefaultFileManager(installCLI: false, allowQuitFinder: false, hideFinderDesktop: false)
        let elapsed = Date().timeIntervalSince(waitStart)
        _ = try await holderTask.value
        #expect(elapsed >= 0.20)
        _ = try await service.restoreAppleFinder()

        // 3. Corrupt existing backup snapshot MUST fail integrity check and NEVER be overwritten!
        let corruptBackupURL = sandbox.url("corrupt-backup.json")
        try Data("{corrupt-json".utf8).write(to: corruptBackupURL)
        let corruptService = SystemIntegrationService(
            backupFileURL: corruptBackupURL,
            cliDirectories: [cliDir],
            defaultExecutableURL: fakeExec,
            backend: FaultySystemIntegrationBackend()
        )
        await #expect(throws: FinderPlusError.self) {
            _ = try await corruptService.activateAsDefaultFileManager(installCLI: false, allowQuitFinder: false, hideFinderDesktop: false)
        }
        #expect(try sandbox.readText(at: corruptBackupURL) == "{corrupt-json")

        // 4. Partial activation failure rolls back earlier mutations AND cleans up newly created backup snapshot!
        let rbBackupURL = sandbox.url("rollback-backup.json")
        let rbBackend = FaultySystemIntegrationBackend(
            nsFileViewer: "com.original.viewer",
            folderHandler: "com.original.folder",
            finderBools: ["CreateDesktop": true, "QuitMenuItem": false]
        )
        await rbBackend.configure(failOnWriteFolderHandler: true)
        let rbService = SystemIntegrationService(
            backupFileURL: rbBackupURL,
            cliDirectories: [cliDir],
            defaultExecutableURL: fakeExec,
            backend: rbBackend
        )
        await #expect(throws: FinderPlusError.self) {
            _ = try await rbService.activateAsDefaultFileManager(installCLI: false, allowQuitFinder: true, hideFinderDesktop: true)
        }
        // `NSFileViewer` was mutated before `writeDefaultFolderHandler` threw -> MUST be rolled back!
        #expect(await rbBackend.nsFileViewer == "com.original.viewer")
        #expect(await rbBackend.folderHandler == "com.original.folder")
        #expect(!FileManager.default.fileExists(atPath: rbBackupURL.path))

        // 5. Partial failure during CreateDesktop rolls back NSFileViewer, folderHandler, and QuitMenuItem!
        await rbBackend.configure(failOnWriteFolderHandler: false, failOnWriteCreateDesktop: true)
        await #expect(throws: FinderPlusError.self) {
            _ = try await rbService.activateAsDefaultFileManager(installCLI: false, allowQuitFinder: true, hideFinderDesktop: true)
        }
        #expect(await rbBackend.nsFileViewer == "com.original.viewer")
        #expect(await rbBackend.folderHandler == "com.original.folder")
        #expect(await rbBackend.finderBools["QuitMenuItem"] == false)
        #expect(!FileManager.default.fileExists(atPath: rbBackupURL.path))

        // 6. If compensation rollback itself fails, backup snapshot MUST be preserved for user recovery!
        await rbBackend.configure(failOnWriteFolderHandler: true, failOnRollbackViewer: true)
        await #expect(throws: FinderPlusError.self) {
            _ = try await rbService.activateAsDefaultFileManager(installCLI: false, allowQuitFinder: false, hideFinderDesktop: false)
        }
        #expect(FileManager.default.fileExists(atPath: rbBackupURL.path))
    }

    // MARK: - P1-27: NSWorkspace Error Propagation, Effective Handler Verification, Strict Plist Checks & Backup Preservation

    @Test("P1-27: LiveSystemIntegrationBackend propagates NSWorkspace/lsregister errors, verifies effective handler, enforces strict plist types, and restore preserves backup on failure")
    func launchServicesVerificationAndStrictPlistChecks() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-27")
        defer { sandbox.cleanup() }

        // Create a minimal mock FinderPlus.app bundle on disk so bundle existence & bundle ID checks pass.
        let mockApp = sandbox.url("Mock/FinderPlus.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: mockApp.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        try sandbox.writeText("#!/bin/sh\nexit 0\n", at: "Mock/FinderPlus.app/Contents/MacOS/FinderPlus")
        _ = Darwin.chmod(mockApp.appendingPathComponent("Contents/MacOS/FinderPlus").path, 0o755)
        try sandbox.writeText("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleIdentifier</key>
            <string>com.finderplus.app</string>
            <key>CFBundleExecutable</key>
            <string>FinderPlus</string>
        </dict>
        </plist>
        """, at: "Mock/FinderPlus.app/Contents/Info.plist")

        let okLSRegister = try sandbox.writeText("#!/bin/sh\nexit 0\n", at: "bin/lsregister-ok")
        _ = Darwin.chmod(okLSRegister.path, 0o755)
        let failLSRegister = try sandbox.writeText("#!/bin/sh\necho ls-err >&2; exit 2\n", at: "bin/lsregister-fail")
        _ = Darwin.chmod(failLSRegister.path, 0o755)

        let plistURL = sandbox.url("ls.plist")

        // 1. `NSWorkspace.setDefaultApplication` error MUST NOT be swallowed!
        let throwingWSBackend = LiveSystemIntegrationBackend(
            launchServicesPlistURL: plistURL,
            lsregisterExecutableURL: okLSRegister,
            setDefaultFolderHandlerAction: { _ in
                throw NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSLocalizedDescriptionKey: "LS denied"])
            },
            readEffectiveFolderHandlerAction: { "com.finderplus.app" }
        )
        await #expect(throws: FinderPlusError.self) {
            try await throwingWSBackend.writeDefaultFolderHandler(bundleID: "com.finderplus.app", appBundleURL: mockApp)
        }

        // 2. `lsregister` non-zero exit MUST NOT be swallowed!
        let failingLSRegBackend = LiveSystemIntegrationBackend(
            launchServicesPlistURL: plistURL,
            lsregisterExecutableURL: failLSRegister,
            setDefaultFolderHandlerAction: { _ in },
            readEffectiveFolderHandlerAction: { "com.finderplus.app" }
        )
        await #expect(throws: FinderPlusError.self) {
            try await failingLSRegBackend.writeDefaultFolderHandler(bundleID: "com.finderplus.app", appBundleURL: mockApp)
        }

        // 3. Even if plist write succeeds, if effective `NSWorkspace` handler disagrees (`com.apple.finder`),
        //    `writeDefaultFolderHandler` MUST throw AND `readDefaultFolderHandlerBundleID` MUST trust `NSWorkspace`!
        let mismatchedWSBackend = LiveSystemIntegrationBackend(
            launchServicesPlistURL: plistURL,
            lsregisterExecutableURL: okLSRegister,
            setDefaultFolderHandlerAction: { _ in },
            readEffectiveFolderHandlerAction: { "com.apple.finder" }
        )
        await #expect(throws: FinderPlusError.self) {
            try await mismatchedWSBackend.writeDefaultFolderHandler(bundleID: "com.finderplus.app", appBundleURL: mockApp)
        }
        #expect(await mismatchedWSBackend.readDefaultFolderHandlerBundleID() == "com.apple.finder")

        // 4. When `lsregister`, `NSWorkspace.setDefaultApplication`, plist write, and `NSWorkspace` effective readback ALL agree -> succeeds!
        let healthyWSBackend = LiveSystemIntegrationBackend(
            launchServicesPlistURL: plistURL,
            lsregisterExecutableURL: okLSRegister,
            setDefaultFolderHandlerAction: { _ in },
            readEffectiveFolderHandlerAction: { "com.finderplus.app" }
        )
        try await healthyWSBackend.writeDefaultFolderHandler(bundleID: "com.finderplus.app", appBundleURL: mockApp)
        #expect(await healthyWSBackend.readDefaultFolderHandlerBundleID() == "com.finderplus.app")

        // 5. Strict plist type checking rejects non-array `LSHandlers` and non-dict elements without clobbering!
        let badArrayPlist = sandbox.url("bad-array.plist")
        let badArrayData = try PropertyListSerialization.data(
            fromPropertyList: ["LSHandlers": "not-an-array"],
            format: .binary,
            options: 0
        )
        try badArrayData.write(to: badArrayPlist)
        #expect(throws: FinderPlusError.self) {
            try LiveSystemIntegrationBackend.updateLSHandlersPlist(bundleID: "com.finderplus.app", at: badArrayPlist)
        }
        #expect(try Data(contentsOf: badArrayPlist) == badArrayData)

        let badElemPlist = sandbox.url("bad-elem.plist")
        let badElemData = try PropertyListSerialization.data(
            fromPropertyList: ["LSHandlers": ["not-a-dict"]],
            format: .binary,
            options: 0
        )
        try badElemData.write(to: badElemPlist)
        #expect(throws: FinderPlusError.self) {
            try LiveSystemIntegrationBackend.updateLSHandlersPlist(bundleID: "com.finderplus.app", at: badElemPlist)
        }
        #expect(try Data(contentsOf: badElemPlist) == badElemData)

        // 6. `restoreAppleFinder()` MUST keep backup snapshot intact if post-restore verification fails!
        let restoreBackupURL = sandbox.url("restore-verify-backup.json")
        let restoreBackend = FaultySystemIntegrationBackend(
            nsFileViewer: nil,
            folderHandler: "com.apple.finder",
            finderBools: ["CreateDesktop": true]
        )
        let restoreService = SystemIntegrationService(
            backupFileURL: restoreBackupURL,
            cliDirectories: [sandbox.url("cli", isDirectory: true)],
            backend: restoreBackend
        )
        _ = try await restoreService.activateAsDefaultFileManager(installCLI: false, allowQuitFinder: false, hideFinderDesktop: false)
        #expect(FileManager.default.fileExists(atPath: restoreBackupURL.path))

        // Simulate LaunchServices refusing to switch effective handler back from FinderPlus:
        await restoreBackend.configure(tamperFolderHandlerReadback: "com.finderplus.app")
        await #expect(throws: FinderPlusError.self) {
            _ = try await restoreService.restoreAppleFinder()
        }
        // Backup snapshot MUST STILL EXIST!
        #expect(FileManager.default.fileExists(atPath: restoreBackupURL.path))

        // Once effective handler actually matches, restore succeeds and THEN removes backup!
        await restoreBackend.configure(tamperFolderHandlerReadback: nil)
        let finalRestored = try await restoreService.restoreAppleFinder()
        #expect(finalRestored.currentFolderHandlerBundleID == "com.apple.finder")
        #expect(!FileManager.default.fileExists(atPath: restoreBackupURL.path))

        // 7. `scripts/restore-apple-finder.sh`: syntax check (`bash -n`) + fails strictly on malformed plist BEFORE mutating defaults & preserves backup!
        let restoreScript = HardeningSandbox.repoRootURL.appendingPathComponent("scripts/restore-apple-finder.sh")
        let bashCheck = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: ["-n", restoreScript.path]
        )
        #expect(bashCheck.terminationStatus == 0)

        let scriptBackup = try sandbox.writeText(
            #"{"capturedAt":"2026-12-30T00:00:00Z","previousFolderHandlerBundleID":"com.apple.finder"}"#,
            at: "script-test/backup.json"
        )
        let scriptBadPlist = sandbox.url("script-test/bad.plist")
        try badElemData.write(to: scriptBadPlist)
        let scriptRun = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [restoreScript.path, "--no-relaunch"],
            extraEnvironment: [
                "FP_BACKUP_JSON": scriptBackup.path,
                "FP_LS_PLIST": scriptBadPlist.path,
                "FP_LOCK_FILE": sandbox.url("script-test/.backup.lock").path
            ]
        )
        #expect(scriptRun.terminationStatus != 0)
        // Backup snapshot MUST remain untouched when restore script fails!
        #expect(FileManager.default.fileExists(atPath: scriptBackup.path))
        #expect(try Data(contentsOf: scriptBadPlist) == badElemData)
    }

    // MARK: - P1-28 & P2-07: Atomic Bundle Swap / Rollback, `mktemp` CLI Update & `--search <query>` Parity

    @Test("P1-28 & P2-07: build-app-bundle.sh verifies & atomically swaps bundles with rollback, uses mktemp, and matches SystemIntegrationService --search <query> launcher parsing")
    func atomicBundleInstallRollbackAndSearchFlagParity() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-28-p2-07")
        defer { sandbox.cleanup() }

        let buildScript = HardeningSandbox.repoRootURL.appendingPathComponent("scripts/build-app-bundle.sh")
        let bashCheck = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: ["-n", buildScript.path]
        )
        #expect(bashCheck.terminationStatus == 0)

        let buildScriptText = try String(contentsOf: buildScript, encoding: .utf8)
        #expect(!buildScriptText.contains(".tmp.$$"))
        #expect(buildScriptText.contains("/usr/bin/mktemp"))

        // Helper to build a real ad-hoc signed mini `.app` bundle with a version marker.
        func makeSignedMiniBundle(relativePath: String, versionMarker: String, sign: Bool) async throws -> URL {
            let bundle = sandbox.url(relativePath, isDirectory: true)
            let execURL = bundle.appendingPathComponent("Contents/MacOS/FinderPlus")
            try FileManager.default.createDirectory(
                at: execURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("#!/bin/sh\necho \(versionMarker)\n".utf8).write(to: execURL)
            _ = Darwin.chmod(execURL.path, 0o755)
            try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>CFBundleIdentifier</key>
                <string>com.finderplus.app</string>
                <key>CFBundleExecutable</key>
                <string>FinderPlus</string>
                <key>CFBundlePackageType</key>
                <string>APPL</string>
            </dict>
            </plist>
            """.utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            try Data(versionMarker.utf8).write(to: bundle.appendingPathComponent("Contents/version.txt"))

            if sign {
                let signOut = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/codesign"),
                    arguments: ["--force", "--deep", "--sign", "-", bundle.path]
                )
                #expect(signOut.terminationStatus == 0)
            }
            return bundle
        }

        let v1Bundle = try await makeSignedMiniBundle(relativePath: "Src/V1/FinderPlus.app", versionMarker: "VERSION_1", sign: true)
        let v2Bundle = try await makeSignedMiniBundle(relativePath: "Src/V2/FinderPlus.app", versionMarker: "VERSION_2", sign: true)
        let unsignedBadBundle = try await makeSignedMiniBundle(relativePath: "Src/Bad/FinderPlus.app", versionMarker: "BAD_UNSIGNED", sign: false)

        let appsDir = sandbox.url("Apps", isDirectory: true)
        let destApp = appsDir.appendingPathComponent("FinderPlus.app", isDirectory: true)
        let cliDir = sandbox.url("cli-bin", isDirectory: true)

        // 1. Fresh install v1 + `fp` CLI launcher.
        let installV1 = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [buildScript.path, "--install-bundle", v1Bundle.path, destApp.path, cliDir.path],
            extraEnvironment: ["FP_SKIP_LSREGISTER": "1"]
        )
        #expect(installV1.terminationStatus == 0)
        #expect(try sandbox.readText(at: destApp.appendingPathComponent("Contents/version.txt")) == "VERSION_1")
        let installedFP = cliDir.appendingPathComponent("fp")
        #expect(FileManager.default.fileExists(atPath: installedFP.path))

        // 2. Installing an unsigned/invalid bundle MUST fail BEFORE touching v1!
        let installBad = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [buildScript.path, "--install-bundle", unsignedBadBundle.path, destApp.path],
            extraEnvironment: ["FP_SKIP_LSREGISTER": "1"]
        )
        #expect(installBad.terminationStatus != 0)
        #expect(try sandbox.readText(at: destApp.appendingPathComponent("Contents/version.txt")) == "VERSION_1")

        // 3. Post-swap failure MUST atomically roll back to v1 intact!
        let installV2Rollback = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [buildScript.path, "--install-bundle", v2Bundle.path, destApp.path],
            extraEnvironment: ["FP_SKIP_LSREGISTER": "1", "FP_TEST_FAIL_POST_SWAP": "1"]
        )
        #expect(installV2Rollback.terminationStatus != 0)
        #expect(try sandbox.readText(at: destApp.appendingPathComponent("Contents/version.txt")) == "VERSION_1")

        // 4. Clean atomic swap upgrade v1 -> v2 succeeds and leaves zero staging/backup dirs!
        let installV2 = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [buildScript.path, "--install-bundle", v2Bundle.path, destApp.path, cliDir.path],
            extraEnvironment: ["FP_SKIP_LSREGISTER": "1"]
        )
        #expect(installV2.terminationStatus == 0)
        #expect(try sandbox.readText(at: destApp.appendingPathComponent("Contents/version.txt")) == "VERSION_2")
        let appsEntries = try FileManager.default.contentsOfDirectory(atPath: appsDir.path)
        #expect(appsEntries == ["FinderPlus.app"])

        // 5. P2-07: Byte-for-byte parity between `build-app-bundle.sh` `fp` launcher and `SystemIntegrationService.generateCLILauncherScript`!
        let destExecPath = destApp.appendingPathComponent("Contents/MacOS/FinderPlus").path
        let shellGeneratedFP = try sandbox.readText(at: installedFP)
        let swiftGeneratedFP = SystemIntegrationService.generateCLILauncherScript(targetExecutablePath: destExecPath)
        #expect(shellGeneratedFP == swiftGeneratedFP)

        // 6. P2-07: End-to-end execution checks on `--search <query>` (with spaces, flags-like query, `--search=`, `--window-size`, and `--` terminator)!
        let echoWrapper = sandbox.url("test-fp-search-echo")
        // Replace `/usr/bin/open` with a small python argv dumper so each argv element is printed on its own line cleanly!
        let argvPrinter = try sandbox.writeText(
            "#!/usr/bin/env python3\nimport sys\nfor a in sys.argv[1:]: print('ARG:' + a)\n",
            at: "argv-printer.py"
        )
        _ = Darwin.chmod(argvPrinter.path, 0o755)
        let testScript = shellGeneratedFP.replacingOccurrences(of: "/usr/bin/open", with: argvPrinter.path)
        try Data(testScript.utf8).write(to: echoWrapper)
        _ = Darwin.chmod(echoWrapper.path, 0o755)

        let workDir = sandbox.url("WorkDir", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let resolvedWorkDirPath: String
        if let realPtr = Darwin.realpath(workDir.path, nil) {
            resolvedWorkDirPath = String(cString: realPtr)
            free(realPtr)
        } else {
            resolvedWorkDirPath = workDir.resolvingSymlinksInPath().standardizedFileURL.path
        }

        // Case A: `fp --search "FolderSize" .`
        let outA = try await ProcessRunner.run(
            executableURL: echoWrapper,
            arguments: ["--search", "FolderSize", "."],
            currentDirectoryURL: workDir
        )
        let linesA = outA.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
        #expect(linesA == [
            "ARG:-a",
            "ARG:\(destApp.path)",
            "ARG:\(resolvedWorkDirPath)",
            "ARG:--args",
            "ARG:--search",
            "ARG:FolderSize"
        ])

        // Case B: `fp --search "hello world" .` (spaces preserved)
        let outB = try await ProcessRunner.run(
            executableURL: echoWrapper,
            arguments: ["--search", "hello world", "."],
            currentDirectoryURL: workDir
        )
        let linesB = outB.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
        #expect(linesB == [
            "ARG:-a",
            "ARG:\(destApp.path)",
            "ARG:\(resolvedWorkDirPath)",
            "ARG:--args",
            "ARG:--search",
            "ARG:hello world"
        ])

        // Case C: `fp --search "--restore-finder" .` MUST NOT trigger headless rollback!
        let outC = try await ProcessRunner.run(
            executableURL: echoWrapper,
            arguments: ["--search", "--restore-finder", "."],
            currentDirectoryURL: workDir
        )
        let linesC = outC.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
        #expect(linesC == [
            "ARG:-a",
            "ARG:\(destApp.path)",
            "ARG:\(resolvedWorkDirPath)",
            "ARG:--args",
            "ARG:--search",
            "ARG:--restore-finder"
        ])

        // Case D: `fp --window-size 1440x900 --search="-dash" .`
        let outD = try await ProcessRunner.run(
            executableURL: echoWrapper,
            arguments: ["--window-size", "1440x900", "--search=-dash", "."],
            currentDirectoryURL: workDir
        )
        let linesD = outD.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
        #expect(linesD == [
            "ARG:-a",
            "ARG:\(destApp.path)",
            "ARG:\(resolvedWorkDirPath)",
            "ARG:--args",
            "ARG:--window-size",
            "ARG:1440x900",
            "ARG:--search=-dash"
        ])

        // Case E: `fp -- --search FolderSize` treats both as literal paths after `--`!
        let outE = try await ProcessRunner.run(
            executableURL: echoWrapper,
            arguments: ["--", "--search", "FolderSize"],
            currentDirectoryURL: workDir
        )
        let linesE = outE.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
        #expect(linesE == [
            "ARG:-a",
            "ARG:\(destApp.path)",
            "ARG:\(resolvedWorkDirPath)/--search",
            "ARG:\(resolvedWorkDirPath)/FolderSize"
        ])
    }
}
