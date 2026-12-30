import CoreServices
import Darwin
import Foundation
import Synchronization
import Testing
import FinderPlusCore
@testable import FinderPlusEngine

// MARK: - Sendable Copyable Lock Box for Async Test Synchronization

private final class LockedBox<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    init(_ initial: Value) {
        self.mutex = Mutex(initial)
    }

    var value: Value {
        get { mutex.withLock { $0 } }
        set { mutex.withLock { $0 = newValue } }
    }

    @discardableResult
    func withValue<R: Sendable>(_ body: (inout Value) -> R) -> R {
        mutex.withLock { body(&$0) }
    }
}

// MARK: - Ephemeral Sandbox Helper

private struct RegressionSandbox {
    let url: URL

    init(prefix: String = "fp-reg") throws {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        self.url = raw
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    func makeDir(_ rel: String) throws -> URL {
        let dir = url.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    func writeFile(_ rel: String, data: Data) throws -> URL {
        let file = url.appendingPathComponent(rel).standardizedFileURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    @discardableResult
    func writeText(_ rel: String, _ text: String) throws -> URL {
        try writeFile(rel, data: Data(text.utf8))
    }
}

private func runGitCommand(_ args: [String], in directory: URL) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    proc.arguments = ["-C", directory.path] + args
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    var env = ProcessInfo.processInfo.environment
    env["GIT_AUTHOR_NAME"] = "FinderPlus Regression"
    env["GIT_AUTHOR_EMAIL"] = "regression@finderplus.local"
    env["GIT_COMMITTER_NAME"] = "FinderPlus Regression"
    env["GIT_COMMITTER_EMAIL"] = "regression@finderplus.local"
    proc.environment = env
    try proc.run()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)
}

@Suite("FinderPlusEngine Hardening & Concurrency Regression Suite", .serialized)
struct EngineHardeningRegressionTests {

    // MARK: - P2-01: CloudStorage Boundary Independent of getfsstat

    @Test("CloudStorage descendant boundary is registered even when getfsstat fails or returns empty")
    func cloudStorageBoundaryIndependentOfGetfsstat() {
        let home = NSHomeDirectory()
        let homeLibrary = home + "/Library"
        let cloudStorage = homeLibrary + "/CloudStorage"

        // Simulate getfsstat failing (nil)
        let boundariesOnNil = DarwinFolderSizeService.childMountPointPaths(
            under: homeLibrary,
            mountPathsProvider: { nil }
        )
        #expect(boundariesOnNil.contains(cloudStorage))

        // Simulate getfsstat returning empty list
        let boundariesOnEmpty = DarwinFolderSizeService.childMountPointPaths(
            under: home,
            mountPathsProvider: { [] }
        )
        #expect(boundariesOnEmpty.contains(cloudStorage))

        // Explicit walk rooted at CloudStorage itself must NOT exclude itself
        let selfBoundaries = DarwinFolderSizeService.childMountPointPaths(
            under: cloudStorage,
            mountPathsProvider: { nil }
        )
        #expect(!selfBoundaries.contains(cloudStorage))
    }

    // MARK: - P1-01: Partial Completeness, Non-Caching of Partial Results, Root Errors Throw

    @Test("Non-root subdirectory permission/I/O errors return partial results, never populate full LRU cache, while root errors throw")
    func folderSizePartialErrorHandlingAndCacheSafety() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-partial")
        defer { sandbox.cleanup() }

        let parent = try sandbox.makeDir("Project")
        try sandbox.writeFile("Project/Healthy/a.bin", data: Data(repeating: 0x11, count: 12_000))
        let brokenSub = try sandbox.makeDir("Project/Faulty")
        try sandbox.writeFile("Project/Faulty/b.bin", data: Data(repeating: 0x22, count: 50_000))

        // 1. Fault-injected mid-walk `EIO` on `Project/Faulty` via `getattrlistbulk` hook
        let injectedFail = LockedBox(true)
        let faultyPath = brokenSub.path
        let hooks = FolderSizeWalkHooks(
            onBulkReadError: { path, isRoot, _ in
                if !isRoot && path == faultyPath && injectedFail.value {
                    return EIO
                }
                return nil
            }
        )
        let sizer = DarwinFolderSizeService(walkHooks: hooks)

        let partialInfo = try await sizer.calculateFolderSize(at: parent, forceRefresh: false)
        #expect(partialInfo.logicalBytes == 12_000)
        #expect(partialInfo.isPartial)
        #expect(partialInfo.skippedSubdirectoryCount == 1)

        // Partial result MUST NOT be stored in the permanent full LRU cache!
        let cachedAfterPartial = await sizer.cachedSize(for: parent)
        #expect(cachedAfterPartial == .uncalculated)

        // Once the transient I/O error clears, a normal (non-forced) call retries and caches the complete total!
        injectedFail.value = false
        let completeInfo = try await sizer.calculateFolderSize(at: parent, forceRefresh: false)
        #expect(completeInfo.logicalBytes == 62_000)
        #expect(!completeInfo.isPartial)
        #expect(completeInfo.skippedSubdirectoryCount == 0)

        let cachedAfterComplete = await sizer.cachedSize(for: parent)
        #expect(cachedAfterComplete.logicalBytes == 62_000)

        // 2. Real unreadable subdirectory (`chmod 0o000`) when not running as root
        if Darwin.geteuid() != 0 {
            let realSizer = DarwinFolderSizeService()
            _ = brokenSub.path.withCString { Darwin.chmod($0, 0o000) }
            defer { _ = brokenSub.path.withCString { Darwin.chmod($0, 0o755) } }

            let chmodPartial = try await realSizer.calculateFolderSize(at: parent, forceRefresh: false)
            #expect(chmodPartial.logicalBytes == 12_000)
            #expect(chmodPartial.isPartial)
            #expect(chmodPartial.skippedSubdirectoryCount == 1)
            #expect(await realSizer.cachedSize(for: parent) == .uncalculated)
        }

        // 3. Root-level `EIO` MUST still throw
        let rootErrorHooks = FolderSizeWalkHooks(
            onBulkReadError: { _, isRoot, _ in
                isRoot ? EIO : nil
            }
        )
        let rootErrorSizer = DarwinFolderSizeService(walkHooks: rootErrorHooks)
        await #expect(throws: FinderPlusError.self) {
            _ = try await rootErrorSizer.calculateFolderSize(at: parent, forceRefresh: true)
        }
    }

    // MARK: - P1-06: forceRefresh Never Strands Other Subscribers in .calculating

    @Test("forceRefresh reuses same-generation active walks and migrates subscribers when superseding")
    func folderSizeForceRefreshDoesNotStrandSubscribers() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-force-refresh")
        defer { sandbox.cleanup() }

        let targetDir = try sandbox.makeDir("Target")
        let otherDir = try sandbox.makeDir("Other")
        try sandbox.writeFile("Target/data.bin", data: Data(repeating: 0x33, count: 16_384))

        // Case A: Same generation -> `forceRefresh: true` reuses the active walk (only 1 disk walk!)
        let walkCountA = LockedBox(0)
        let enteredWalkA = LockedBox(false)
        let releaseWalkA = DispatchSemaphore(value: 0)

        let sizerA = DarwinFolderSizeService(
            walkHooks: FolderSizeWalkHooks(
                onWalkEntered: { path in
                    if path == targetDir.path {
                        walkCountA.withValue { $0 += 1 }
                        enteredWalkA.value = true
                        _ = releaseWalkA.wait(timeout: .now() + .seconds(5))
                    }
                }
            )
        )

        let streamTaskA = Task<FolderSizeState?, Never> {
            var latest: FolderSizeState?
            for await (_, state) in sizerA.streamFolderSizes(for: [targetDir], maxSiblingHint: 0) {
                latest = state
            }
            return latest
        }

        for _ in 0..<200 {
            if enteredWalkA.value { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(enteredWalkA.value)

        let forcedTaskA = Task<FolderSizeInfo, Error> {
            try await sizerA.calculateFolderSize(at: targetDir, forceRefresh: true)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        releaseWalkA.signal()

        let forcedResultA = try await forcedTaskA.value
        let streamFinalA = try #require(await streamTaskA.value)
        #expect(forcedResultA.logicalBytes == 16_384)
        #expect(streamFinalA.logicalBytes == 16_384)
        #expect(streamFinalA.isReady)
        #expect(walkCountA.value == 1)

        // Case B: Different generation (bumped by unrelated `invalidate(at: otherDir)`) ->
        // `forceRefresh: true` supersedes job 1 and migrates subscriber 1 so it NEVER stays `.calculating`!
        let walkSeqB = LockedBox(0)
        let firstEnteredB = LockedBox(false)
        let releaseFirstB = DispatchSemaphore(value: 0)

        let sizerB = DarwinFolderSizeService(
            walkHooks: FolderSizeWalkHooks(
                onWalkEntered: { path in
                    if path == targetDir.path {
                        let seq = walkSeqB.withValue { count -> Int in
                            count += 1
                            return count
                        }
                        if seq == 1 {
                            firstEnteredB.value = true
                            _ = releaseFirstB.wait(timeout: .now() + .seconds(5))
                        }
                    }
                }
            )
        )

        let streamTaskB = Task<FolderSizeState?, Never> {
            var latest: FolderSizeState?
            for await (_, state) in sizerB.streamFolderSizes(for: [targetDir], maxSiblingHint: 0) {
                latest = state
            }
            return latest
        }

        for _ in 0..<200 {
            if firstEnteredB.value { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(firstEnteredB.value)

        // Bump `currentGeneration` via unrelated directory so `targetDir`'s job stays in-flight
        // with an older `startGeneration`, forcing `forceRefresh` to supersede it!
        await sizerB.invalidate(at: otherDir)

        let forcedTaskB = Task<FolderSizeInfo, Error> {
            try await sizerB.calculateFolderSize(at: targetDir, forceRefresh: true)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        releaseFirstB.signal()

        let forcedResultB = try await forcedTaskB.value
        let streamFinalB = try #require(await streamTaskB.value)
        #expect(forcedResultB.logicalBytes == 16_384)
        #expect(streamFinalB.isReady)
        #expect(streamFinalB.logicalBytes == 16_384)
        #expect(walkSeqB.value == 2)
    }

    // MARK: - P1-07 & P1-08: Bounded Window Concurrency, Cancellation, and O(N) Proportion Emissions

    @Test("runStreamingBatch enforces bounded concurrency window, stops promptly on cancel, and avoids O(N^2) proportion storms")
    func folderSizeBoundedConcurrencyCancellationAndLinearEmissions() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-batch-window")
        defer { sandbox.cleanup() }

        // 1. Bounded concurrency window check (maxConcurrentWalks = 3 over 18 directories)
        var dirs: [URL] = []
        for idx in 1...18 {
            let d = try sandbox.makeDir("Dir_\(String(format: "%02d", idx))")
            try sandbox.writeFile("Dir_\(String(format: "%02d", idx))/f.bin", data: Data(repeating: 0x01, count: idx * 1_000))
            dirs.append(d)
        }

        let concurrencyStats = LockedBox((active: 0, peak: 0))
        let boundedSizer = DarwinFolderSizeService(
            maxConcurrentWalks: 3,
            walkHooks: FolderSizeWalkHooks(
                onWalkEntered: { _ in
                    concurrencyStats.withValue { st in
                        st.active += 1
                        if st.active > st.peak { st.peak = st.active }
                    }
                    usleep(10_000) // 10ms to force overlap across workers
                },
                onWalkExited: { _ in
                    concurrencyStats.withValue { st in
                        st.active -= 1
                    }
                }
            )
        )

        var readyMap: [URL: FolderSizeState] = [:]
        for await (u, st) in boundedSizer.streamFolderSizes(for: dirs, maxSiblingHint: 0) {
            readyMap[u] = st
        }
        #expect(concurrencyStats.value.peak <= 3)
        #expect(readyMap.count == 18)

        // 2. Cancellation of a large batch with fixed window (`maxConcurrentWalks = 2`) must NOT start all 30 walks
        var manyDirs: [URL] = []
        for idx in 1...30 {
            let d = try sandbox.makeDir("CancelBatch/D_\(idx)")
            try sandbox.writeFile("CancelBatch/D_\(idx)/f.bin", data: Data(repeating: 0x02, count: 512))
            manyDirs.append(d)
        }
        let startedCount = LockedBox(0)
        let cancelSizer = DarwinFolderSizeService(
            maxConcurrentWalks: 2,
            walkHooks: FolderSizeWalkHooks(
                onWalkEntered: { _ in
                    startedCount.withValue { $0 += 1 }
                    usleep(25_000)
                }
            )
        )

        let cancelTask = Task {
            for await (_, state) in cancelSizer.streamFolderSizes(for: manyDirs, maxSiblingHint: 0) {
                if state.isReady {
                    break
                }
            }
        }
        await cancelTask.value
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(startedCount.value < 12)

        // 3. O(N) proportion reconciliation test (20 folders of strictly increasing size with concurrency = 1)
        let linearSizer = DarwinFolderSizeService(maxConcurrentWalks: 1)
        var readyEmissionsCount = 0
        var finalStates: [URL: FolderSizeState] = [:]
        for await (u, st) in linearSizer.streamFolderSizes(for: dirs, maxSiblingHint: 0) {
            if st.isReady {
                readyEmissionsCount += 1
            }
            finalStates[u] = st
        }
        // O(N^2) would emit 18*19/2 = 171 `.ready` events; O(N) emits at most 2*18 - 1 = 35!
        #expect(readyEmissionsCount <= dirs.count * 2)

        // Final proportions are still exact!
        let maxBytes = Double(18 * 1_000)
        for (idx, dirURL) in dirs.enumerated() {
            let expectedProp = Double((idx + 1) * 1_000) / maxBytes
            guard case .ready(let bytes, _, _, _, let prop) = try #require(finalStates[dirURL]) else {
                Issue.record("Expected .ready state for \(dirURL.lastPathComponent)")
                continue
            }
            #expect(bytes == Int64((idx + 1) * 1_000))
            #expect(abs(prop - expectedProp) < 1e-6)
        }
    }

    // MARK: - P1-21: Mid-Walk Symlink Swap Protection (`openat(..., O_DIRECTORY | O_NOFOLLOW)`)

    @Test("DarwinFolderSizeService blocks mid-walk subdirectory symlink swaps via openat O_NOFOLLOW")
    func folderSizeBlocksMidWalkSymlinkSwap() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-symlink-swap")
        defer { sandbox.cleanup() }

        let outside = try sandbox.makeDir("OutsideSecret")
        try sandbox.writeFile("OutsideSecret/huge.bin", data: Data(repeating: 0xAA, count: 250_000))

        let root = try sandbox.makeDir("WalkRoot")
        try sandbox.writeFile("WalkRoot/local.bin", data: Data(repeating: 0x11, count: 4_000))
        let swappedSub = try sandbox.makeDir("WalkRoot/RaceSub")
        try sandbox.writeFile("WalkRoot/RaceSub/inner.bin", data: Data(repeating: 0x22, count: 1_000))

        let targetSubPath = swappedSub.path
        let outsidePath = outside.path
        let didSwap = LockedBox(false)

        // Right before `openat` opens `WalkRoot/RaceSub`, atomically swap it with a symlink to `OutsideSecret`!
        let sizer = DarwinFolderSizeService(
            walkHooks: FolderSizeWalkHooks(
                onOpenDirectory: { path, isRoot in
                    if !isRoot && path == targetSubPath {
                        let shouldSwap = didSwap.withValue { flag -> Bool in
                            if flag { return false }
                            flag = true
                            return true
                        }
                        if shouldSwap {
                            try? FileManager.default.removeItem(atPath: targetSubPath)
                            _ = Darwin.symlink(outsidePath, targetSubPath)
                        }
                    }
                    return nil // Let real `openat(..., O_DIRECTORY | O_NOFOLLOW)` run!
                }
            )
        )

        let info = try await sizer.calculateFolderSize(at: root, forceRefresh: true)
        #expect(didSwap.value)
        // `OutsideSecret`'s 250 KB MUST NEVER be counted!
        #expect(info.logicalBytes == 4_000)
        #expect(info.fileCount == 1)
        #expect(info.isPartial)
        #expect(info.skippedSubdirectoryCount == 1)
    }

    // MARK: - P1-11 & P1-17: FSEvents WatchRoot & Non-Blocking Setup

    @Test("FSEventsDirectoryWatcher includes kFSEventStreamCreateFlagWatchRoot and delivers .rootChanged on root rename")
    func fsEventsWatcherWatchRootFlagAndDelivery() async throws {
        let flagBit = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        #expect((FSEventsDirectoryWatcher.streamCreateFlags & flagBit) != 0)

        let sandbox = try RegressionSandbox(prefix: "fp-watchroot")
        defer { sandbox.cleanup() }

        let watchedRoot = try sandbox.makeDir("OriginalRoot")
        let renamedRoot = sandbox.url.appendingPathComponent("RenamedRoot", isDirectory: true).standardizedFileURL

        let watcher = FSEventsDirectoryWatcher(latency: 0.05)
        let stream = watcher.watch(directory: watchedRoot)

        let sawRootChanged = LockedBox(false)
        let collector = Task<Void, Never> {
            for await event in stream {
                if event.flags.contains(.rootChanged) {
                    sawRootChanged.value = true
                    break
                }
            }
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        try FileManager.default.moveItem(at: watchedRoot, to: renamedRoot)

        for _ in 0..<120 {
            if sawRootChanged.value { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        await watcher.stopAll()
        await collector.value
        #expect(sawRootChanged.value)
    }

    // MARK: - P1-13: DarwinDirectoryScanner Cooperative Cancellation & Optional Tag Skipping

    @Test("DarwinDirectoryScanner honors cooperative cancellation and supports readTags toggle")
    func directoryScannerCancellationAndReadTagsOption() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-scan-cancel")
        defer { sandbox.cleanup() }

        for i in 0..<400 {
            let p = sandbox.url.appendingPathComponent("f_\(i).txt").path
            let fd = p.withCString { Darwin.open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
            if fd >= 0 { _ = Darwin.close(fd) }
        }

        // Pre-cancelled token immediately throws CancellationError inside scanDirectorySync
        let token = ScanCancellationToken()
        token.cancel()
        #expect(throws: CancellationError.self) {
            _ = try DarwinDirectoryScanner.scanDirectorySync(
                at: sandbox.url,
                includeHidden: true,
                readTags: true,
                cancelToken: token
            )
        }

        // Cancelled async Task throws CancellationError before performing I/O
        let scanner = DarwinDirectoryScanner()
        let cancelledTask = Task {
            try await Task.sleep(nanoseconds: 50_000_000)
            return try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }

        // `readTags: false` returns all entries cleanly without tag probing
        let fastSnap = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true, readTags: false)
        #expect(fastSnap.items.count == 400)
    }

    // MARK: - P1-14 & P1-15: GitStatusService Coalescing, Scoped Invalidation, Incremental Caps & LRU

    @Test("GitStatusService scopes non-git invalidation, coalesces concurrent requests, bounds LRU cache, and caps porcelain entries")
    func gitStatusScopedInvalidationCoalescingAndCaps() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-git-reg")
        defer { sandbox.cleanup() }

        let repoA = try sandbox.makeDir("RepoA")
        let repoB = try sandbox.makeDir("RepoB")
        let repoC = try sandbox.makeDir("RepoC")
        let unrelated = try sandbox.makeDir("UnrelatedNonGit")

        for repo in [repoA, repoB, repoC] {
            try runGitCommand(["init", "-b", "main"], in: repo)
            try Data("hello\n".utf8).write(to: repo.appendingPathComponent("README.md"))
            try runGitCommand(["add", "."], in: repo)
            try runGitCommand(["commit", "-m", "init"], in: repo)
        }

        // 1. Concurrent calls coalesce into a single git subprocess launch
        let gitService = GitStatusService(cacheTTLSeconds: 60.0, maxCachedRepos: 2)
        await withTaskGroup(of: GitRepositoryStatus?.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    await gitService.statusSummary(for: repoA)
                }
            }
            var nonNilCount = 0
            for await summary in group {
                if summary?.branchName == "main" { nonNilCount += 1 }
            }
            #expect(nonNilCount == 6)
        }
        #expect(await gitService.subprocessLaunchCountForTesting == 1)

        // 2. Invalidating an unrelated non-git directory MUST NOT bump RepoA's generation or evict RepoA's cache
        let genABefore = await gitService.generationForTesting(for: repoA)
        await gitService.invalidate(for: unrelated)
        let genAAfter = await gitService.generationForTesting(for: repoA)
        #expect(genAAfter == genABefore)
        _ = await gitService.statusSummary(for: repoA)
        #expect(await gitService.subprocessLaunchCountForTesting == 1) // Still cache hit!

        // 3. Bounded LRU cache (`maxCachedRepos == 2`) evicts oldest repo when caching 3 repos
        _ = await gitService.statusSummary(for: repoB)
        #expect(await gitService.cachedRepoCountForTesting == 2)
        _ = await gitService.statusSummary(for: repoC)
        #expect(await gitService.cachedRepoCountForTesting == 2)

        // 4. Incremental porcelain v2 parser enforces `maxFileStatusEntries` while keeping accurate counts
        var payload = Data("# branch.head main\0".utf8)
        for i in 0..<150 {
            payload.append(contentsOf: "? untracked_\(i).txt\0".utf8)
        }
        let capped = GitStatusService.parsePorcelainV2NullDelimited(
            Array(payload),
            repoRootURL: repoA,
            maxFileStatusEntries: 25
        )
        #expect(capped.branchName == "main")
        #expect(capped.untrackedCount == 150)
        #expect(capped.fileStatuses.count <= 25)
    }

    // MARK: - P1-18 & P1-19: HybridSearchEngine Bounded Streaming & Per-Search-ID Cancellation

    @Test("HybridSearchEngine handles oversized single-line files with bounded memory and supports per-search-ID cancellation")
    func hybridSearchBoundedLinesAndPerIDCancellation() async throws {
        let sandbox = try RegressionSandbox(prefix: "fp-search-reg")
        defer { sandbox.cleanup() }

        // 200 KB single-line file with needle past the 64 KB buffer boundary
        let longLine = String(repeating: "a", count: 140_000)
            + "LONG_LINE_NEEDLE_XYZ"
            + String(repeating: "b", count: 60_000)
        let hugeLineFile = try sandbox.writeText("minified.json", longLine)

        // Many short lines file
        let manyLines = (1...3_000).map { "line_\($0)_MANY_NEEDLE_TOKEN" }.joined(separator: "\n") + "\n"
        _ = try sandbox.writeText("many_lines.txt", manyLines)

        let nativeEngine = HybridSearchEngine(preferNativeFallbacks: true)
        let cliEngine = HybridSearchEngine(preferNativeFallbacks: false)

        // 1. Long single-line search succeeds cleanly with bounded preview (<= 240 chars)
        let longQuery = SearchQuery(
            text: "LONG_LINE_NEEDLE_XYZ",
            mode: .content,
            scope: .currentSubtree,
            rootURL: sandbox.url,
            includeHidden: true
        )
        let nativeLongHits = try await nativeEngine.searchAll(longQuery)
        #expect(nativeLongHits.count == 1)
        #expect(nativeLongHits[0].item.url == hugeLineFile)
        #expect(nativeLongHits[0].matchedLineNumber == 1)
        #expect((nativeLongHits[0].matchedLinePreview?.count ?? 0) <= 240)
        #expect(nativeLongHits[0].matchedLinePreview?.contains("LONG_LINE_NEEDLE_XYZ") == true)

        if cliEngine.rgExecutableURL != nil {
            let rgLongHits = try await cliEngine.searchAll(longQuery)
            #expect(rgLongHits.count == 1)
            #expect(rgLongHits[0].item.url == hugeLineFile)
            #expect((rgLongHits[0].matchedLinePreview?.count ?? 0) <= 240)
        }

        // 2. Many short lines with tight `maxResults: 5` stops early cleanly
        let cappedQuery = SearchQuery(
            text: "MANY_NEEDLE_TOKEN",
            mode: .content,
            scope: .currentSubtree,
            rootURL: sandbox.url,
            includeHidden: true,
            maxResults: 5
        )
        let nativeCapped = try await nativeEngine.searchAll(cappedQuery)
        #expect(nativeCapped.count == 5)
        #expect(nativeCapped.map(\.matchedLineNumber) == [1, 2, 3, 4, 5])

        // 3. Per-search-ID cancellation cancels ONLY the targeted search and leaves concurrent search intact
        let started1 = nativeEngine.startSearch(cappedQuery)
        let started2 = nativeEngine.startSearch(longQuery)

        await nativeEngine.cancelSearch(id: started1.id)

        var results2: [SearchResult] = []
        for try await batch in started2.stream {
            results2.append(contentsOf: batch)
        }
        #expect(results2.count == 1)
        #expect(results2[0].item.url == hugeLineFile)

        // 4. Stale already-cancelled task calling `cancelActiveSearches()` MUST NOT cancel a newly registered search
        let activeStarted = nativeEngine.startSearch(longQuery)
        let staleTask = Task {
            // Wait until cancelled, then call cancelActiveSearches() while Task.isCancelled == true
            try? await Task.sleep(nanoseconds: 50_000_000)
            await nativeEngine.cancelActiveSearches()
        }
        staleTask.cancel()
        await staleTask.value

        var survivingResults: [SearchResult] = []
        for try await batch in activeStarted.stream {
            survivingResults.append(contentsOf: batch)
        }
        #expect(survivingResults.count == 1)
        #expect(survivingResults[0].item.url == hugeLineFile)
    }
}
