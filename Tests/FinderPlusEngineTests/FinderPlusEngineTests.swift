import Darwin
import Foundation
import Synchronization
import Testing
import FinderPlusCore
@testable import FinderPlusEngine

// MARK: - Ephemeral Sandbox Helper

private struct TempSandbox {
    let url: URL

    init(prefix: String = "fp-engine-test") throws {
        let dirName = "\(prefix)-\(UUID().uuidString)"
        let rawURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(dirName, isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: rawURL, withIntermediateDirectories: true)
        self.url = rawURL
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    func writeFile(_ relativePath: String, data: Data, posixMode: UInt16? = nil) throws -> URL {
        let target = url.appendingPathComponent(relativePath).standardizedFileURL
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try data.write(to: target)
        if let posixMode {
            _ = target.path.withCString { Darwin.chmod($0, mode_t(posixMode)) }
        }
        return target
    }

    @discardableResult
    func writeText(_ relativePath: String, _ content: String, posixMode: UInt16? = nil) throws -> URL {
        try writeFile(relativePath, data: Data(content.utf8), posixMode: posixMode)
    }

    @discardableResult
    func makeDir(_ relativePath: String) throws -> URL {
        let target = url.appendingPathComponent(relativePath, isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }
}

private func runGit(_ args: [String], in directory: URL) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    proc.arguments = ["-C", directory.path] + args
    proc.standardInput = FileHandle.nullDevice
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    var env = ProcessInfo.processInfo.environment
    env["GIT_AUTHOR_NAME"] = "FinderPlus Test"
    env["GIT_AUTHOR_EMAIL"] = "test@finderplus.local"
    env["GIT_COMMITTER_NAME"] = "FinderPlus Test"
    env["GIT_COMMITTER_EMAIL"] = "test@finderplus.local"
    proc.environment = env
    try proc.run()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)
}

private func writeFinderTagsXattr(_ rawLabels: [String], to fileURL: URL) throws {
    let plistBytes = try PropertyListSerialization.data(
        fromPropertyList: rawLabels,
        format: .binary,
        options: 0
    )
    let rc = plistBytes.withUnsafeBytes { rawBuf in
        Darwin.setxattr(
            fileURL.path,
            DarwinDirectoryScanner.finderTagsXattrName,
            rawBuf.baseAddress,
            rawBuf.count,
            0,
            XATTR_NOFOLLOW
        )
    }
    #expect(rc == 0)
}

// MARK: - FinderPlusEngine Test Suites

@Suite("FinderPlusEngine Complete Verification Suite", .serialized)
struct FinderPlusEngineTests {

    // MARK: 0. Factory Wiring

    @Test("FinderPlusEngineFactory wires all 6 live engine services")
    func factoryConstructsLiveServices() async throws {
        let bundle = FinderPlusEngineFactory.makeServices()
        #expect(bundle.scanner is DarwinDirectoryScanner)
        #expect(bundle.folderSizes is DarwinFolderSizeService)
        #expect(bundle.watcher is FSEventsDirectoryWatcher)
        #expect(bundle.search is HybridSearchEngine)
        #expect(bundle.gitStatus is GitStatusService)
        #expect(bundle.volumes is MacVolumeManager)

        let volumes = await bundle.volumes.listVolumes()
        #expect(!volumes.isEmpty)
    }

    // MARK: 1. DarwinDirectoryScanner

    @Test("DarwinDirectoryScanner accurately parses binary getattrlistbulk attributes")
    func scannerBinaryAttributeAccuracy() async throws {
        let sandbox = try TempSandbox(prefix: "fp-scanner")
        defer { sandbox.cleanup() }

        let nestedDir = try sandbox.makeDir("NestedFolder")
        try sandbox.writeText("NestedFolder/a.txt", "a")
        try sandbox.writeText("NestedFolder/b.txt", "b")
        try sandbox.makeDir("NestedFolder/sub")

        let payload = Data(repeating: 0x5A, count: 7_321)
        let exactFile = try sandbox.writeFile("script.sh", data: payload, posixMode: 0o751)

        let emptyFile = try sandbox.writeFile("empty.dat", data: Data(), posixMode: 0o600)
        let pemKeyFile = try sandbox.writeText("server.key", "PRIVATE KEY")

        let dotFile = try sandbox.writeText(".env.local", "SECRET=1")
        let ufHiddenFile = try sandbox.writeText("InvisibleFlagged.txt", "flagged hidden")
        let chflagsRC = ufHiddenFile.path.withCString { Darwin.chflags($0, UInt32(UF_HIDDEN)) }
        #expect(chflagsRC == 0)

        let appPkg = try sandbox.makeDir("DemoApp.app")
        try sandbox.writeText("DemoApp.app/Info.plist", "<plist/>")
        let projPkg = try sandbox.makeDir("FinderPlus.xcodeproj")

        let linkToFile = sandbox.url.appendingPathComponent("link_to_script.sh")
        let linkToDir = sandbox.url.appendingPathComponent("link_to_nested")
        let brokenLink = sandbox.url.appendingPathComponent("broken_link")
        #expect(Darwin.symlink(exactFile.path, linkToFile.path) == 0)
        #expect(Darwin.symlink(nestedDir.path, linkToDir.path) == 0)
        #expect(Darwin.symlink(sandbox.url.appendingPathComponent("nonexistent_target").path, brokenLink.path) == 0)

        let taggedFile = try sandbox.writeText("TaggedDoc.md", "# Architecture")
        try writeFinderTagsXattr(["Urgent\n6", "Design\n4", "PlainLabel"], to: taggedFile)

        let scanner = DarwinDirectoryScanner()

        let allSnapshot = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
        let byName = Dictionary(uniqueKeysWithValues: allSnapshot.items.map { ($0.name, $0) })
        #expect(byName.count == 12)

        let nestedItem = try #require(byName["NestedFolder"])
        #expect(nestedItem.isDirectory)
        #expect(!nestedItem.isPackage)
        #expect(!nestedItem.isSymlink)
        #expect(nestedItem.childCount == 3)
        #expect(nestedItem.inode > 0)

        let scriptItem = try #require(byName["script.sh"])
        #expect(!scriptItem.isDirectory)
        #expect(scriptItem.logicalSize == 7_321)
        #expect(scriptItem.size == 7_321)
        #expect(scriptItem.allocatedSize >= 7_321)
        #expect(scriptItem.posixPermissions == 0o751)
        #expect(scriptItem.permissions.octalString == "751")
        #expect(scriptItem.permissions.isReadable)
        #expect(scriptItem.permissions.isWritable)
        #expect(scriptItem.permissions.isExecutable)
        #expect(scriptItem.permissions.ownerID == Darwin.getuid())
        #expect(scriptItem.inode > 0)

        let emptyItem = try #require(byName["empty.dat"])
        #expect(emptyItem.logicalSize == 0)
        #expect(emptyItem.posixPermissions == 0o600)
        #expect(!emptyItem.permissions.isExecutable)

        let keyFileItem = try #require(byName["server.key"])
        #expect(!keyFileItem.isDirectory)
        #expect(!keyFileItem.isPackage)
        #expect(keyFileItem.url == pemKeyFile)

        let dotItem = try #require(byName[".env.local"])
        #expect(dotItem.isHidden)
        #expect(dotItem.url == dotFile)

        let ufHiddenItem = try #require(byName["InvisibleFlagged.txt"])
        #expect(ufHiddenItem.isHidden)

        let visibleSnapshot = try await scanner.scanDirectory(at: sandbox.url, includeHidden: false)
        let visibleNames = Set(visibleSnapshot.items.map(\.name))
        #expect(!visibleNames.contains(".env.local"))
        #expect(!visibleNames.contains("InvisibleFlagged.txt"))
        #expect(visibleNames.count == 10)

        let appItem = try #require(byName["DemoApp.app"])
        #expect(appItem.isDirectory)
        #expect(appItem.isPackage)
        #expect(appItem.iconDescriptor.customBundleURL == appPkg)
        #expect(appItem.contentTypeIdentifier == "com.apple.application-bundle")

        let projItem = try #require(byName["FinderPlus.xcodeproj"])
        #expect(projItem.isDirectory)
        #expect(projItem.isPackage)
        #expect(projItem.url == projPkg)

        let fileSymlinkItem = try #require(byName["link_to_script.sh"])
        #expect(fileSymlinkItem.isSymlink)
        #expect(!fileSymlinkItem.isDirectory)

        let dirSymlinkItem = try #require(byName["link_to_nested"])
        #expect(dirSymlinkItem.isSymlink)
        #expect(dirSymlinkItem.isDirectory)

        let brokenSymlinkItem = try #require(byName["broken_link"])
        #expect(brokenSymlinkItem.isSymlink)
        #expect(!brokenSymlinkItem.isDirectory)

        let taggedItem = try #require(byName["TaggedDoc.md"])
        #expect(taggedItem.finderTags.count == 3)
        #expect(taggedItem.finderTags[0] == FinderTag(name: "Urgent", color: .red))
        #expect(taggedItem.finderTags[1] == FinderTag(name: "Design", color: .blue))
        #expect(taggedItem.finderTags[2] == FinderTag(name: "PlainLabel", color: .none))

        let stattedTagged = try await scanner.statItem(at: taggedFile)
        #expect(stattedTagged.finderTags == taggedItem.finderTags)
        #expect(stattedTagged.logicalSize == taggedItem.logicalSize)

        let stattedEmpty = try await scanner.statItem(at: emptyFile)
        #expect(stattedEmpty.posixPermissions == 0o600)

        await #expect(throws: FinderPlusError.self) {
            _ = try await scanner.statItem(at: sandbox.url.appendingPathComponent("does-not-exist.xyz"))
        }
    }

    @Test("DarwinDirectoryScanner enriches Finder tags in large (>600 items) folders with no entry cutoff")
    func scannerLargeDirectoryFinderTagsOver600Items() async throws {
        let sandbox = try TempSandbox(prefix: "fp-tags-650")
        defer { sandbox.cleanup() }

        let dirPath = sandbox.url.path
        for idx in 0..<650 {
            let p = "\(dirPath)/doc_\(String(format: "%04d", idx)).txt"
            let fd = p.withCString { Darwin.open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
            if fd >= 0 { _ = Darwin.close(fd) }
        }

        let earlyTaggedURL = sandbox.url.appendingPathComponent("doc_0017.txt")
        let lateTaggedURL = sandbox.url.appendingPathComponent("doc_0638.txt")
        try writeFinderTagsXattr(["Core\n4"], to: earlyTaggedURL)
        try writeFinderTagsXattr(["Release\n2", "Priority\n6"], to: lateTaggedURL)

        let scanner = DarwinDirectoryScanner()
        let snapshot = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
        #expect(snapshot.items.count == 650)

        let byName = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.name, $0) })
        let early = try #require(byName["doc_0017.txt"])
        let late = try #require(byName["doc_0638.txt"])
        let untagged = try #require(byName["doc_0600.txt"])

        #expect(early.finderTags == [FinderTag(name: "Core", color: .blue)])
        #expect(late.finderTags == [
            FinderTag(name: "Release", color: .green),
            FinderTag(name: "Priority", color: .red)
        ])
        #expect(untagged.finderTags.isEmpty)
    }

    @Test("getattrlistbulk parsers safely reject truncated, out-of-bounds, and non-NUL-terminated records")
    func scannerMalformedAndUnterminatedRecordsSafety() throws {
        let scratchCap = 1_024
        let scratch = UnsafeMutablePointer<CChar>.allocate(capacity: scratchCap)
        defer { scratch.deallocate() }
        let prefix = "/tmp/"
        let prefixBytes = Array(prefix.utf8CString.dropLast())
        _ = prefixBytes.withUnsafeBufferPointer { memcpy(scratch, $0.baseAddress!, prefixBytes.count) }

        var localCTI: [String: String] = [:]
        var parsedItems: [FileItem] = []

        // Case 1: Buffer smaller than 4-byte length header
        let tinyBuf: [UInt8] = [0x10, 0x00]
        tinyBuf.withUnsafeBytes { raw in
            DarwinDirectoryScanner.parseRecordsFromBuffer(
                buffer: raw.baseAddress!,
                bufferByteLength: raw.count,
                entryCount: 5,
                includeHidden: true,
                scratchBase: scratch,
                scratchCapacity: scratchCap,
                prefixLen: prefixBytes.count,
                currentUID: 501,
                currentGID: 20,
                localCTI: &localCTI,
                into: &parsedItems
            )
        }
        #expect(parsedItems.isEmpty)

        // Case 2: Record claiming length 500 inside a 64-byte buffer (truncated record)
        var truncatedBuf = [UInt8](repeating: 0, count: 64)
        truncatedBuf.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(500), toByteOffset: 0, as: UInt32.self)
            DarwinDirectoryScanner.parseRecordsFromBuffer(
                buffer: raw.baseAddress!,
                bufferByteLength: raw.count,
                entryCount: 1,
                includeHidden: true,
                scratchBase: scratch,
                scratchCapacity: scratchCap,
                prefixLen: prefixBytes.count,
                currentUID: 501,
                currentGID: 20,
                localCTI: &localCTI,
                into: &parsedItems
            )
        }
        #expect(parsedItems.isEmpty)

        // Case 3: Record with out-of-record `attr_dataoffset` AND record with unterminated (non-NUL) name slice
        // Record size = 128 bytes; fill name region [112..<128] with non-zero '.' / 'A' bytes (NO NUL byte!)
        var nonNulBuf = [UInt8](repeating: 0x41, count: 128)
        nonNulBuf.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(128), toByteOffset: 0, as: UInt32.self)
            var ret = attribute_set_t()
            ret.commonattr = ATTR_CMN_RETURNED_ATTRS | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
            raw.storeBytes(of: ret, toByteOffset: 4, as: attribute_set_t.self)
            raw.storeBytes(of: UInt32(0), toByteOffset: 24, as: UInt32.self) // error = 0
            // nameRef is at offset 28; point dataoffset to 84 -> nameStart = 112, length = 16 (112+16 == 128), filled with '.' (0x2E) & NO NUL
            let nameRef = attrreference_t(attr_dataoffset: 84, attr_length: 16)
            raw.storeBytes(of: nameRef, toByteOffset: 28, as: attrreference_t.self)
            raw.storeBytes(of: fsobj_type_t(VREG.rawValue), toByteOffset: 36, as: fsobj_type_t.self)
            for pos in 112..<128 {
                raw[pos] = 0x2E // '.' without NUL terminator!
            }

            DarwinDirectoryScanner.parseRecordsFromBuffer(
                buffer: raw.baseAddress!,
                bufferByteLength: raw.count,
                entryCount: 1,
                includeHidden: true,
                scratchBase: scratch,
                scratchCapacity: scratchCap,
                prefixLen: prefixBytes.count,
                currentUID: 501,
                currentGID: 20,
                localCTI: &localCTI,
                into: &parsedItems
            )

            // Also verify minimal folder-size parser rejects the same non-NUL record cleanly
            var subdirs: [String] = []
            var logical: Int64 = 0
            var alloc: Int64 = 0
            var files = 0
            var dirs = 0
            var nextThresh = 4_096
            DarwinFolderSizeService.parseMinimalRecordsFromBuffer(
                buffer: raw.baseAddress!,
                bufferByteLength: raw.count,
                entryCount: 1,
                dirPrefix: "/tmp/",
                discoveredSubdirs: &subdirs,
                totalLogicalBytes: &logical,
                totalAllocatedBytes: &alloc,
                totalFiles: &files,
                totalDirectories: &dirs,
                nextProgressThreshold: &nextThresh,
                onProgress: { _, _ in }
            )
            #expect(subdirs.isEmpty)
            #expect(files == 0)
            #expect(dirs == 0)
        }
        #expect(parsedItems.isEmpty)
    }

    @Test("DarwinDirectoryScanner 5,000-file scan benchmark")
    func scannerFiveThousandFileBenchmark() async throws {
        let sandbox = try TempSandbox(prefix: "fp-bench-5k")
        defer { sandbox.cleanup() }

        let dirPath = sandbox.url.path
        for i in 0..<5_000 {
            let filePath = "\(dirPath)/item_\(i).swift"
            let fd = filePath.withCString { Darwin.open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
            if fd >= 0 {
                _ = Darwin.close(fd)
            }
        }

        let scanner = DarwinDirectoryScanner()
        let warmup = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
        #expect(warmup.items.count == 5_000)

        var durationsMs: [Double] = []
        for _ in 0..<3 {
            let snap = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
            #expect(snap.items.count == 5_000)
            durationsMs.append(Double(snap.scanDurationMicroseconds) / 1_000.0)
        }
        durationsMs.sort()
        let medianMs = durationsMs[1]
        print("[Benchmark] DarwinDirectoryScanner 5,000-file scan median latency: \(String(format: "%.3f", medianMs)) ms (runs: \(durationsMs))")
        #expect(medianMs < 150.0)
    }

    // MARK: 2. DarwinFolderSizeService

    @Test("DarwinFolderSizeService computes exact sizes, skips symlinks, caches/invalidates, and normalizes stream proportions")
    func folderSizeAccuracyCachingAndStreaming() async throws {
        let sandbox = try TempSandbox(prefix: "fp-foldersize")
        defer { sandbox.cleanup() }

        let outsideDir = try sandbox.makeDir("OutsideHuge")
        let outsideBigFile = try sandbox.writeFile("OutsideHuge/giant.bin", data: Data(repeating: 0xAA, count: 200_000))

        let folderA = try sandbox.makeDir("Workspace/FolderA")
        try sandbox.writeFile("Workspace/FolderA/part1.bin", data: Data(repeating: 0x01, count: 4_000))
        try sandbox.writeFile("Workspace/FolderA/Sub1/part2.bin", data: Data(repeating: 0x02, count: 6_000))
        #expect(Darwin.symlink(outsideDir.path, folderA.appendingPathComponent("ext_dir_link").path) == 0)
        #expect(Darwin.symlink(outsideBigFile.path, folderA.appendingPathComponent("ext_file_link").path) == 0)
        #expect(Darwin.symlink(folderA.path, folderA.appendingPathComponent("Sub1/circular_loop").path) == 0)

        let folderB = try sandbox.makeDir("Workspace/FolderB")
        try sandbox.writeFile("Workspace/FolderB/data.bin", data: Data(repeating: 0x03, count: 25_000))

        let folderC = try sandbox.makeDir("Workspace/FolderC")
        try sandbox.writeFile("Workspace/FolderC/chunk1.bin", data: Data(repeating: 0x04, count: 30_000))
        try sandbox.writeFile("Workspace/FolderC/Deep/chunk2.bin", data: Data(repeating: 0x05, count: 20_000))

        let sizer = DarwinFolderSizeService()

        let initialCached = await sizer.cachedSize(for: folderA)
        #expect(initialCached == .uncalculated)

        let infoA = try await sizer.calculateFolderSize(at: folderA, forceRefresh: false)
        #expect(infoA.logicalBytes == 10_000)
        #expect(infoA.allocatedBytes >= 10_000)
        #expect(infoA.fileCount == 2)
        #expect(infoA.directoryCount == 1)

        let extraFile = try sandbox.writeFile("Workspace/FolderA/Sub1/added.bin", data: Data(repeating: 0x09, count: 5_000))
        let cachedInfoA = try await sizer.calculateFolderSize(at: folderA, forceRefresh: false)
        #expect(cachedInfoA.logicalBytes == 10_000)

        await sizer.invalidate(at: extraFile)
        let afterInvalidateState = await sizer.cachedSize(for: folderA)
        #expect(afterInvalidateState == .uncalculated)

        try FileManager.default.removeItem(at: extraFile)

        var latestStates: [URL: FolderSizeState] = [:]
        var sawCalculating = false
        for await (dirURL, state) in sizer.streamFolderSizes(for: [folderA, folderB, folderC], maxSiblingHint: 0) {
            if state.isCalculating {
                sawCalculating = true
            }
            latestStates[dirURL] = state
        }
        #expect(sawCalculating)

        guard case .ready(let bytesA, _, _, _, let propA) = try #require(latestStates[folderA]),
              case .ready(let bytesB, _, _, _, let propB) = try #require(latestStates[folderB]),
              case .ready(let bytesC, _, _, _, let propC) = try #require(latestStates[folderC]) else {
            Issue.record("Expected all streamed sibling folders to finish in .ready state")
            return
        }

        #expect(bytesA == 10_000)
        #expect(bytesB == 25_000)
        #expect(bytesC == 50_000)
        #expect(abs(propA - 0.2) < 1e-6)
        #expect(abs(propB - 0.5) < 1e-6)
        #expect(abs(propC - 1.0) < 1e-6)
    }

    @Test("DarwinFolderSizeService refuses root-symlink traversal and survives single-pane subscriber cancellation")
    func folderSizeRootSymlinkAndSharedSubscriberCancellation() async throws {
        let sandbox = try TempSandbox(prefix: "fp-foldersize-multi")
        defer { sandbox.cleanup() }

        // 1. Root symlink pointing to a real directory MUST NOT be traversed
        let realTarget = try sandbox.makeDir("RealTarget")
        try sandbox.writeFile("RealTarget/payload.bin", data: Data(repeating: 0xEE, count: 64_000))
        let rootSymlink = sandbox.url.appendingPathComponent("RootSymlinkDir")
        #expect(Darwin.symlink(realTarget.path, rootSymlink.path) == 0)

        let sizer = DarwinFolderSizeService()
        let symlinkInfo = try await sizer.calculateFolderSize(at: rootSymlink, forceRefresh: true)
        #expect(symlinkInfo.logicalBytes == 0)
        #expect(symlinkInfo.fileCount == 0)
        #expect(symlinkInfo.directoryCount == 0)

        // 2. Shared-subscriber survival when one pane's `streamFolderSizes` cancels mid-flight
        let sharedDir = try sandbox.makeDir("SharedHeavy")
        let payload100 = Data(repeating: 0x42, count: 100)
        for sub in 0..<8 {
            _ = try sandbox.makeDir("SharedHeavy/Sub_\(sub)")
            for f in 0..<40 {
                try sandbox.writeFile("SharedHeavy/Sub_\(sub)/file_\(f).dat", data: payload100)
            }
        }
        // Expected: 8 * 40 * 100 = 32,000 bytes across 320 files

        let pane1Task = Task<Void, Never> {
            for await (_, state) in sizer.streamFolderSizes(for: [sharedDir], maxSiblingHint: 0) {
                if state.isCalculating {
                    // Simulate Pane 1 navigating away and terminating its AsyncStream early!
                    break
                }
            }
        }

        let pane2Task = Task<FolderSizeState?, Never> {
            var finalState: FolderSizeState?
            for await (_, state) in sizer.streamFolderSizes(for: [sharedDir], maxSiblingHint: 0) {
                finalState = state
            }
            return finalState
        }

        await pane1Task.value
        let pane2Final = try #require(await pane2Task.value)
        guard case .ready(let logical, _, let files, let dirs, _) = pane2Final else {
            Issue.record("Expected surviving second subscriber to complete with .ready, got \(pane2Final)")
            return
        }
        #expect(logical == 32_000)
        #expect(files == 320)
        #expect(dirs == 8)
    }

    // MARK: 3. FSEventsDirectoryWatcher

    @Test("FSEventsDirectoryWatcher explicitly detects file creation & deletion and isolates concurrent subscriptions")
    func fsEventsWatcherDetectsCreateAndDelete() async throws {
        let sandbox = try TempSandbox(prefix: "fp-fsevents")
        defer { sandbox.cleanup() }

        let watcher = FSEventsDirectoryWatcher(latency: 0.05)
        let earlyCancelledStream = watcher.watch(directory: sandbox.url)
        let survivingStream = watcher.watch(directory: sandbox.url)

        // Terminate the first stream consumer and verify the second subscription continues working
        let shortConsumer = Task {
            for await _ in earlyCancelledStream { break }
        }
        shortConsumer.cancel()

        let targetFile = sandbox.url.appendingPathComponent("live_watched.txt").standardizedFileURL
        try await Task.sleep(nanoseconds: 150_000_000)

        let observedFlags = Mutex<(created: Bool, removed: Bool)>((false, false))
        let collector = Task<Void, Never> {
            for await ev in survivingStream {
                #expect(ev.watchedDirectoryURL == sandbox.url)
                if ev.affectedURLs.contains(targetFile) {
                    let hasCreate = ev.flags.contains(.created)
                    let hasRemove = ev.flags.contains(.removed)
                    let done = observedFlags.withLock { state -> Bool in
                        if hasCreate { state.created = true }
                        if hasRemove { state.removed = true }
                        return state.created && state.removed
                    }
                    if done {
                        break
                    }
                }
            }
        }

        // Step 1: Create file and wait until FSEvents delivers explicit `.created` before deleting
        try Data("hello fsevents".utf8).write(to: targetFile)
        for _ in 0..<120 {
            if observedFlags.withLock({ $0.created }) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // Step 2: Delete file and wait until FSEvents delivers explicit `.removed` before stopping watcher
        try FileManager.default.removeItem(at: targetFile)
        for _ in 0..<120 {
            if observedFlags.withLock({ $0.removed }) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        await watcher.stopWatching(directory: sandbox.url)
        await collector.value
        let outcome = observedFlags.withLock { $0 }
        #expect(outcome.created)
        #expect(outcome.removed)

        await watcher.stopAll()
    }

    // MARK: 4. HybridSearchEngine

    @Test("HybridSearchEngine supports Everything syntax (ext:, size:, /regex/) and content line matches across CLI and native fallbacks")
    func hybridSearchFilenameAndContent() async throws {
        let sandbox = try TempSandbox(prefix: "fp-search")
        defer { sandbox.cleanup() }

        let smallSwift = try sandbox.writeText(
            "Sources/AlphaScanner.swift",
            """
            import Foundation
            // line 2
            let magicToken = "FINDER_PLUS_NEEDLE_42"
            """
        )
        let bigSwiftPayload = String(repeating: "// padding line for large swift file\n", count: 80)
            + "func runTurboEngine() { print(\"FINDER_PLUS_NEEDLE_42\") }\n"
        let largeSwift = try sandbox.writeText("Sources/Nested/BetaTurboScanner.swift", bigSwiftPayload)
        let jsonReport1 = try sandbox.writeText("Data/report_01.json", "{\"needle\": \"FINDER_PLUS_NEEDLE_42\"}")
        let jsonReport2 = try sandbox.writeText("Data/report_99.json", "{\"ok\": true}")
        _ = try sandbox.writeText("Notes/readme.md", "No matches here")
        let hiddenFile = try sandbox.writeText(".secret_config.swift", "let hidden = \"FINDER_PLUS_NEEDLE_42\"")

        let engines: [HybridSearchEngine] = [
            HybridSearchEngine(preferNativeFallbacks: false),
            HybridSearchEngine(preferNativeFallbacks: true)
        ]

        for engine in engines {
            var extSizeQuery = SearchQuery.parseEverythingSyntax(
                "Scanner ext:swift size:>1kb",
                rootURL: sandbox.url,
                mode: .filename,
                scope: .currentSubtree
            )
            extSizeQuery.includeHidden = false
            let largeSwiftHits = try await engine.searchAll(extSizeQuery)
            #expect(largeSwiftHits.map(\.item.url) == [largeSwift])
            #expect(!largeSwiftHits.map(\.item.url).contains(smallSwift))

            let regexQuery = SearchQuery.parseEverythingSyntax(
                "/^report_[0-9]+\\.json$/",
                rootURL: sandbox.url,
                mode: .filename,
                scope: .currentSubtree
            )
            let regexHits = try await engine.searchAll(regexQuery)
            let regexURLs = Set(regexHits.map(\.item.url))
            #expect(regexURLs == Set([jsonReport1, jsonReport2]))

            var hiddenOff = SearchQuery(
                text: "secret_config",
                mode: .filename,
                scope: .currentSubtree,
                rootURL: sandbox.url,
                includeHidden: false
            )
            #expect(try await engine.searchAll(hiddenOff).isEmpty)
            hiddenOff.includeHidden = true
            #expect(try await engine.searchAll(hiddenOff).map(\.item.url) == [hiddenFile])

            var contentQuery = SearchQuery.parseEverythingSyntax(
                "FINDER_PLUS_NEEDLE_42 ext:swift",
                rootURL: sandbox.url,
                mode: .content,
                scope: .currentSubtree
            )
            contentQuery.includeHidden = false
            let contentHits = try await engine.searchAll(contentQuery)
            #expect(contentHits.count == 2)

            let alphaHit = try #require(contentHits.first(where: { $0.item.url == smallSwift }))
            #expect(alphaHit.matchedLineNumber == 3)
            #expect(alphaHit.matchedLinePreview?.contains("FINDER_PLUS_NEEDLE_42") == true)

            let betaHit = try #require(contentHits.first(where: { $0.item.url == largeSwift }))
            #expect(betaHit.matchedLineNumber == 81)
            #expect(betaHit.matchedLinePreview?.contains("runTurboEngine") == true)

            await engine.cancelActiveSearches()
        }
    }

    @Test("HybridSearchEngine constructs deterministic multi-extension OR Spotlight predicates")
    func spotlightMultiExtensionPredicateConstruction() async throws {
        let sandbox = try TempSandbox(prefix: "fp-spotlight")
        defer { sandbox.cleanup() }
        try sandbox.writeText("Sample.swift", "let x = 1")

        let multiExtQuery = SearchQuery.parseEverythingSyntax(
            "ext:swift,md,json",
            rootURL: sandbox.url,
            mode: .spotlight,
            scope: .currentSubtree
        )
        let predicate = HybridSearchEngine.buildSpotlightQueryPredicate(for: multiExtQuery)
        #expect(predicate == "(kMDItemFSName == '*.json'c || kMDItemFSName == '*.md'c || kMDItemFSName == '*.swift'c)")

        let singleExtQuery = SearchQuery.parseEverythingSyntax(
            "ext:.SWIFT",
            rootURL: sandbox.url,
            mode: .spotlight
        )
        #expect(HybridSearchEngine.buildSpotlightQueryPredicate(for: singleExtQuery) == "kMDItemFSName == '*.swift'c")

        let textAndMultiExt = SearchQuery.parseEverythingSyntax(
            "Scanner ext:swift,md",
            rootURL: sandbox.url,
            mode: .spotlight
        )
        let combinedPred = HybridSearchEngine.buildSpotlightQueryPredicate(for: textAndMultiExt)
        #expect(combinedPred.contains("kMDItemFSName == '*.md'c || kMDItemFSName == '*.swift'c"))
        #expect(combinedPred.contains("*Scanner*"))

        // Execute live Spotlight mode query against sandbox to ensure valid mdfind CLI invocation
        let engine = HybridSearchEngine()
        _ = try await engine.searchAll(multiExtQuery)
    }

    // MARK: 5. GitStatusService

    @Test("GitStatusService detects branch, modified, staged, untracked files, propagates ancestor folder badges, and neutralizes untrusted fsmonitor/hooks")
    func gitStatusPorcelainV2AndSecurityHardening() async throws {
        let nonRepo = try TempSandbox(prefix: "fp-nongit")
        defer { nonRepo.cleanup() }

        let gitService = GitStatusService(cacheTTLSeconds: 30.0)
        #expect(await gitService.repositoryRoot(for: nonRepo.url) == nil)
        #expect(await gitService.statusSummary(for: nonRepo.url) == nil)

        // Verify hardened CLI flags & sanitized environment
        let hardenedArgs = GitStatusService.buildHardenedGitArguments(repoRootPath: "/tmp/repo")
        #expect(hardenedArgs.contains("core.fsmonitor=false"))
        #expect(hardenedArgs.contains("core.hooksPath=/dev/null"))
        #expect(hardenedArgs.contains("protocol.file.allow=never"))

        let sanitizedEnv = GitStatusService.buildSanitizedGitEnvironment()
        #expect(sanitizedEnv["PATH"] == "/usr/bin:/bin")
        #expect(sanitizedEnv["GIT_OPTIONAL_LOCKS"] == "0")
        #expect(sanitizedEnv["GIT_TERMINAL_PROMPT"] == "0")
        #expect(sanitizedEnv["GIT_CONFIG_NOSYSTEM"] == "1")

        let repo = try TempSandbox(prefix: "fp-gitrepo")
        defer { repo.cleanup() }

        try runGit(["init", "-b", "main"], in: repo.url)

        let trackedModified = try repo.writeText("Sources/Core/Engine.swift", "let v = 1\n")
        let trackedClean = try repo.writeText("README.md", "# FinderPlus\n")
        try runGit(["add", "."], in: repo.url)
        try runGit(["commit", "-m", "Initial commit"], in: repo.url)

        try repo.writeText("Sources/Core/Engine.swift", "let v = 2\n")
        let stagedNewFile = try repo.writeText("Sources/StagedFeature.swift", "struct Feature {}\n")
        try runGit(["add", "Sources/StagedFeature.swift"], in: repo.url)
        let untrackedNested = try repo.writeText("Docs/Guides/QuickStart.md", "Quick start\n")

        // Inject malicious `core.fsmonitor` in `.git/config` AFTER test fixture setup and prove
        // `GitStatusService` NEVER executes it on `statusSummary`!
        let exploitMarker = repo.url.appendingPathComponent("fsmonitor_pwned_marker")
        try runGit(["config", "core.fsmonitor", "touch '\(exploitMarker.path)'"], in: repo.url)
        #expect(!FileManager.default.fileExists(atPath: exploitMarker.path))

        let nestedLookupDir = repo.url.appendingPathComponent("Sources/Core", isDirectory: true)
        let detectedRoot = await gitService.repositoryRoot(for: nestedLookupDir)
        #expect(detectedRoot == repo.url)

        let summary = try #require(await gitService.statusSummary(for: nestedLookupDir))
        // Security assertion: malicious `core.fsmonitor` command MUST NOT have executed!
        #expect(!FileManager.default.fileExists(atPath: exploitMarker.path))

        #expect(summary.rootURL == repo.url)
        #expect(summary.branchName == "main")
        #expect(summary.isDirty)
        #expect(summary.modifiedCount == 1)
        #expect(summary.stagedCount == 1)
        #expect(summary.untrackedCount == 1)
        #expect(summary.conflictedCount == 0)

        #expect(summary.fileStatuses[trackedModified] == .modified)
        #expect(summary.fileStatuses[stagedNewFile] == .added)
        #expect(summary.fileStatuses[untrackedNested] == .untracked)
        #expect(summary.fileStatuses[trackedClean] == nil)

        let sourcesCoreDir = repo.url.appendingPathComponent("Sources/Core", isDirectory: true).standardizedFileURL
        let sourcesDir = repo.url.appendingPathComponent("Sources", isDirectory: true).standardizedFileURL
        let docsGuidesDir = repo.url.appendingPathComponent("Docs/Guides", isDirectory: true).standardizedFileURL
        let docsDir = repo.url.appendingPathComponent("Docs", isDirectory: true).standardizedFileURL

        #expect(summary.fileStatuses[sourcesCoreDir] == .modified)
        #expect(summary.fileStatuses[sourcesDir] == .modified)
        #expect(summary.fileStatuses[docsGuidesDir] == .untracked)
        #expect(summary.fileStatuses[docsDir] == .untracked)

        // Commit fixture cleanup bypassing fsmonitor so `core.fsmonitor` stays armed in `.git/config`
        try runGit(["-c", "core.fsmonitor=false", "add", "."], in: repo.url)
        try runGit(["-c", "core.fsmonitor=false", "commit", "-m", "Clean tree"], in: repo.url)

        let cachedDirty = try #require(await gitService.statusSummary(for: repo.url))
        #expect(cachedDirty.isDirty)

        await gitService.invalidate(for: repo.url)
        let refreshedClean = try #require(await gitService.statusSummary(for: repo.url))
        #expect(!refreshedClean.isDirty)
        #expect(refreshedClean.fileStatuses.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: exploitMarker.path))
    }

    // MARK: 6. MacVolumeManager

    @Test("MacVolumeManager enumerates root volume capacities and constructs complete sidebar sections")
    func volumeManagerAndSidebarItems() async throws {
        let manager = MacVolumeManager()
        let volumes = await manager.listVolumes()
        #expect(!volumes.isEmpty)

        let rootVolume = try #require(volumes.first(where: { $0.mountPoint.path == "/" }))
        #expect(!rootVolume.name.isEmpty)
        #expect(!rootVolume.fileSystemType.isEmpty)
        #expect(rootVolume.totalCapacityBytes > 0)
        #expect(rootVolume.availableCapacityBytes > 0)
        #expect(rootVolume.availableCapacityBytes <= rootVolume.totalCapacityBytes)
        #expect(rootVolume.isInternal)
        #expect(!rootVolume.isEjectable)
        #expect(rootVolume.usageFraction > 0.0 && rootVolume.usageFraction <= 1.0)

        let withTags = await manager.sidebarItems(includeTags: true)
        let favTitles = Set(withTags.filter { $0.section == .favorites }.map(\.title))
        #expect(favTitles.contains("Home"))
        #expect(favTitles.contains("Desktop"))
        #expect(favTitles.contains("Documents"))
        #expect(favTitles.contains("Downloads"))
        #expect(favTitles.contains("Applications"))
        #expect(favTitles.contains("projects"))

        let projectsItem = try #require(withTags.first(where: { $0.section == .favorites && $0.title == "projects" }))
        #expect(projectsItem.url?.standardizedFileURL.path == "/Users/pkq/projects")

        let volumeSidebarItems = withTags.filter { $0.section == .volumes }
        #expect(volumeSidebarItems.contains(where: { $0.url?.path == "/" }))

        let tagItems = withTags.filter { $0.section == .tags }
        #expect(tagItems.count == 7)

        let withoutTags = await manager.sidebarItems(includeTags: false)
        #expect(withoutTags.filter { $0.section == .tags }.isEmpty)

        var iterator = manager.observeVolumes().makeAsyncIterator()
        let firstObserved = await iterator.next()
        #expect(firstObserved?.contains(where: { $0.mountPoint.path == "/" }) == true)

        await #expect(throws: FinderPlusError.self) {
            try await manager.ejectVolume(at: URL(fileURLWithPath: "/", isDirectory: true))
        }
    }

    // MARK: 7. Shallow-First Search Priority & Excluded Scan Directories Regression Suite

    @Test("subhub vs 600 node_modules & .cache files: subhub ranks #1, subhub.tar.gz ranks #2, and excluded dirs produce 0 noise across fd and native BFS")
    func subhubVsNodeModulesShallowFirstAndExclusions() async throws {
        let sandbox = try TempSandbox(prefix: "fp-subhub-regression")
        defer { sandbox.cleanup() }

        let projectsDir = try sandbox.makeDir("projects")
        let nodeModulesDir = try sandbox.makeDir("projects/alpha/node_modules")
        let nmPath = nodeModulesDir.path
        let jsPayload = Array("export const token = 'SUB_CONTENT_NEEDLE';\n".utf8)
        for idx in 0..<600 {
            let filePath = "\(nmPath)/sub_pkg_\(String(format: "%03d", idx)).js"
            let fd = filePath.withCString { Darwin.open($0, O_CREAT | O_WRONLY | O_TRUNC, 0o644) }
            #expect(fd >= 0)
            if fd >= 0 {
                _ = jsPayload.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                _ = Darwin.close(fd)
            }
        }

        let cacheFile = try sandbox.writeText("projects/beta/.cache/sub_cache.bin", "SUB_CONTENT_NEEDLE")
        let subhubDir = try sandbox.makeDir("projects/subhub")
        let subhubReadme = try sandbox.writeText("projects/subhub/README.md", "# subhub\nSUB_CONTENT_NEEDLE\n")
        let subhubArchive = try sandbox.writeFile("projects/subhub.tar.gz", data: Data(repeating: 0x1F, count: 512))

        let engines: [HybridSearchEngine] = [
            HybridSearchEngine(preferNativeFallbacks: false),
            HybridSearchEngine(preferNativeFallbacks: true)
        ]

        for engine in engines {
            // 1. Default exclusions active: `subhub` MUST be Result #1, `subhub.tar.gz` Result #2, and 0 hits from `node_modules` / `.cache`
            let defaultQuery = SearchQuery(
                text: "sub",
                mode: .filename,
                scope: .currentSubtree,
                rootURL: projectsDir,
                includeHidden: true
            )
            let hits = try await engine.searchAll(defaultQuery)
            #expect(hits.count == 2)
            #expect(hits[0].item.url == subhubDir)
            #expect(hits[1].item.url == subhubArchive)
            #expect(hits[0].score > 100.0)
            #expect(hits[0].score > hits[1].score)
            #expect(!hits.contains { $0.item.url.path.contains("/node_modules/") })
            #expect(!hits.contains { $0.item.url == cacheFile })

            // 2. Clearing `excludedDirectoryNames: []` includes all 600 `node_modules` files + `.cache` file,
            //    with zero duplicates AND still ranks `subhub` #1 and `subhub.tar.gz` #2!
            let unexcludedQuery = SearchQuery(
                text: "sub",
                mode: .filename,
                scope: .currentSubtree,
                rootURL: projectsDir,
                includeHidden: true,
                maxResults: 2_000,
                excludedDirectoryNames: []
            )
            let allHits = try await engine.searchAll(unexcludedQuery)
            #expect(allHits.count == 603)
            #expect(Set(allHits.map(\.item.url)).count == 603)
            #expect(allHits[0].item.url == subhubDir)
            #expect(allHits[1].item.url == subhubArchive)
            #expect(allHits.contains { $0.item.url.path.contains("/node_modules/sub_pkg_000.js") })
            #expect(allHits.contains { $0.item.url == cacheFile })
            let maxDeepScore = allHits.dropFirst(2).map(\.score).max() ?? 0.0
            #expect(allHits[0].score > maxDeepScore)
            #expect(allHits[1].score > maxDeepScore)

            // 3. Searching `"node_mod"` directly inside `projects/alpha` still finds Depth-1 `./node_modules` itself without descending
            let alphaDir = projectsDir.appendingPathComponent("alpha", isDirectory: true).standardizedFileURL
            let directExcludedNameQuery = SearchQuery(
                text: "node_mod",
                mode: .filename,
                scope: .currentSubtree,
                rootURL: alphaDir,
                includeHidden: true
            )
            let directHits = try await engine.searchAll(directExcludedNameQuery)
            #expect(directHits.map(\.item.url) == [nodeModulesDir])

            // 4. Content search (`rg` and native fallback) also prunes `node_modules` and `.cache`
            let contentQuery = SearchQuery(
                text: "SUB_CONTENT_NEEDLE",
                mode: .content,
                scope: .currentSubtree,
                rootURL: projectsDir,
                includeHidden: true
            )
            let contentHits = try await engine.searchAll(contentQuery)
            #expect(contentHits.map(\.item.url) == [subhubReadme])
        }

        // 5. Live verification against `/Users/pkq/projects` when `/Users/pkq/projects/subhub` exists on host:
        let realProjectsURL = URL(fileURLWithPath: "/Users/pkq/projects", isDirectory: true)
        let realSubhubURL = realProjectsURL.appendingPathComponent("subhub", isDirectory: true).standardizedFileURL
        if FileManager.default.fileExists(atPath: realSubhubURL.path) {
            let liveEngine = HybridSearchEngine(preferNativeFallbacks: false)
            let liveQuery = SearchQuery(
                text: "sub",
                mode: .filename,
                scope: .currentSubtree,
                rootURL: realProjectsURL,
                includeHidden: true,
                maxResults: 200
            )
            let t0 = DispatchTime.now().uptimeNanoseconds
            var firstBatchLatencyMs: Double?
            var firstBatchTopURL: URL?
            var collected: [SearchResult] = []
            for try await batch in liveEngine.search(liveQuery) {
                if firstBatchLatencyMs == nil, !batch.isEmpty {
                    firstBatchLatencyMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
                    firstBatchTopURL = batch.first?.item.url.standardizedFileURL
                }
                collected.append(contentsOf: batch)
                if collected.count >= liveQuery.maxResults {
                    break
                }
            }
            let totalLatencyMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            print("[Live Verification ~/projects 'sub'] firstBatch=\(String(format: "%.2f", firstBatchLatencyMs ?? -1))ms, total=\(String(format: "%.2f", totalLatencyMs))ms, top=\(firstBatchTopURL?.path ?? "nil"), count=\(collected.count)")
            #expect(firstBatchTopURL == realSubhubURL)
            #expect(collected.first?.item.url.standardizedFileURL == realSubhubURL)
            #expect(!collected.contains { $0.item.url.path.contains("/node_modules/") })
        }
    }

    @Test("DarwinFolderSizeService skips excluded directories in recursive walks and sibling streams, and updates dynamically via setExcludedDirectories")
    func folderSizeExclusionsAndDynamicUpdate() async throws {
        let sandbox = try TempSandbox(prefix: "fp-sizer-exclusions")
        defer { sandbox.cleanup() }

        let projectDir = try sandbox.makeDir("my-project")
        let srcDir = try sandbox.makeDir("my-project/src")
        try sandbox.writeFile("my-project/src/main.swift", data: Data(repeating: 0x41, count: 6_000))
        try sandbox.writeFile("my-project/src/helper.swift", data: Data(repeating: 0x42, count: 4_000))

        let nodeModulesDir = try sandbox.makeDir("my-project/node_modules")
        try sandbox.writeFile("my-project/node_modules/pkg_a/index.js", data: Data(repeating: 0x43, count: 250_000))
        try sandbox.writeFile("my-project/node_modules/pkg_b/bundle.js", data: Data(repeating: 0x44, count: 250_000))

        let sizer = DarwinFolderSizeService()

        // 1. With default exclusions (`node_modules` excluded), `my-project` reports `10_000` bytes (10 KB)
        let excludedInfo = try await sizer.calculateFolderSize(at: projectDir, forceRefresh: false)
        #expect(excludedInfo.logicalBytes == 10_000)
        #expect(excludedInfo.fileCount == 2)

        // 2. Streaming sibling folders inside `my-project` yields `.uncalculated` immediately for `node_modules` (0 disk I/O)
        //    and `.ready(10_000)` for `src`
        var siblingStates: [URL: FolderSizeState] = [:]
        var nodeModulesWasCalculating = false
        for await (url, state) in sizer.streamFolderSizes(for: [srcDir, nodeModulesDir], maxSiblingHint: 0) {
            if url == nodeModulesDir && state.isCalculating {
                nodeModulesWasCalculating = true
            }
            siblingStates[url] = state
        }
        #expect(!nodeModulesWasCalculating)
        #expect(siblingStates[nodeModulesDir] == .uncalculated)
        #expect(siblingStates[srcDir]?.logicalBytes == 10_000)

        // 3. Explicit forced Get Info (`forceRefresh: true`) directly on `node_modules` walks it on demand
        let explicitNodeModulesInfo = try await sizer.calculateFolderSize(at: nodeModulesDir, forceRefresh: true)
        #expect(explicitNodeModulesInfo.logicalBytes == 500_000)

        // 4. Clearing exclusions (`setExcludedDirectories([])`) invalidates cache and updates `my-project` to `510_000` bytes (510 KB)
        await sizer.setExcludedDirectories([])
        #expect(await sizer.cachedSize(for: projectDir) == .uncalculated)

        let fullInfo = try await sizer.calculateFolderSize(at: projectDir, forceRefresh: false)
        #expect(fullInfo.logicalBytes == 510_000)
        #expect(fullInfo.fileCount == 4)
    }

    @Test("Regular files sharing excluded names (target/dist) remain searchable and glob metacharacter dirs (build[1], foo*) behave identically across CLI and native search")
    func regularFilesNamedTargetAndGlobMetacharacterExcludedDirectories() async throws {
        let sandbox = try TempSandbox(prefix: "fp-glob-dir-only")
        defer { sandbox.cleanup() }

        // Regular files named `target` at Depth 1 and Depth 4 MUST remain searchable!
        let rootTargetFile = try sandbox.writeText("target", "GLOB_DIR_ONLY_NEEDLE root target file\n")
        let deepTargetFile = try sandbox.writeText("app/src/deep/target", "GLOB_DIR_ONLY_NEEDLE deep target file\n")

        // Directory named `target` and its contents MUST be excluded!
        _ = try sandbox.writeText("app/target/buried_target_artifact.txt", "GLOB_DIR_ONLY_NEEDLE buried in target dir\n")

        // Literal glob-metacharacter excluded directories `build[1]` and `foo*` MUST be excluded,
        // while non-excluded siblings `build1` and `foobar` MUST NOT be falsely matched by unescaped globs!
        _ = try sandbox.writeText("app/src/build[1]/buried_target_bracket.txt", "GLOB_DIR_ONLY_NEEDLE inside build[1]\n")
        let keptBuild1File = try sandbox.writeText("app/src/build1/kept_target_one.txt", "GLOB_DIR_ONLY_NEEDLE inside build1\n")
        _ = try sandbox.writeText("app/src/foo*/buried_target_star.txt", "GLOB_DIR_ONLY_NEEDLE inside foo*\n")
        let keptFoobarFile = try sandbox.writeText("app/src/foobar/kept_target_bar.txt", "GLOB_DIR_ONLY_NEEDLE inside foobar\n")

        var customExclusions = Set(AppSettings.defaultExcludedDirectoryNames)
        customExclusions.insert("build[1]")
        customExclusions.insert("foo*")

        let expectedURLs: Set<URL> = [
            rootTargetFile,
            deepTargetFile,
            keptBuild1File,
            keptFoobarFile
        ]

        let cliEngine = HybridSearchEngine(preferNativeFallbacks: false)
        let nativeEngine = HybridSearchEngine(preferNativeFallbacks: true)

        // 1. `.filename` parity between `fd` and native BFS
        let filenameQuery = SearchQuery(
            text: "target",
            mode: .filename,
            scope: .currentSubtree,
            rootURL: sandbox.url,
            includeHidden: true,
            excludedDirectoryNames: customExclusions
        )
        let cliFilenameHits = try await cliEngine.searchAll(filenameQuery)
        let nativeFilenameHits = try await nativeEngine.searchAll(filenameQuery)
        #expect(Set(cliFilenameHits.map(\.item.url)) == expectedURLs)
        #expect(Set(nativeFilenameHits.map(\.item.url)) == expectedURLs)

        // 2. `.content` parity between `rg` and native file reader
        let contentQuery = SearchQuery(
            text: "GLOB_DIR_ONLY_NEEDLE",
            mode: .content,
            scope: .currentSubtree,
            rootURL: sandbox.url,
            includeHidden: true,
            excludedDirectoryNames: customExclusions
        )
        let cliContentHits = try await cliEngine.searchAll(contentQuery)
        let nativeContentHits = try await nativeEngine.searchAll(contentQuery)
        #expect(Set(cliContentHits.map(\.item.url)) == expectedURLs)
        #expect(Set(nativeContentHits.map(\.item.url)) == expectedURLs)

        // 3. Searching when `rootURL` itself sits BELOW an excluded ancestor component (`<sandbox>/rust_workspace/target/src`)
        //    MUST find descendants under `rootURL` while still excluding nested `<sandbox>/rust_workspace/target/src/target/**`!
        let rootedInsideExcludedAncestor = try sandbox.makeDir("rust_workspace/target/src")
        let insideRootEngine = try sandbox.writeText("rust_workspace/target/src/engine_core.rs", "ANCESTOR_ROOT_NEEDLE top\n")
        let insideRootNested = try sandbox.writeText("rust_workspace/target/src/nested/engine_sub.rs", "ANCESTOR_ROOT_NEEDLE nested\n")
        _ = try sandbox.writeText("rust_workspace/target/src/target/engine_buried.rs", "ANCESTOR_ROOT_NEEDLE excluded below root\n")

        let expectedRootedURLs: Set<URL> = [insideRootEngine, insideRootNested]

        let rootedFilenameQuery = SearchQuery(
            text: "engine_",
            mode: .filename,
            scope: .currentSubtree,
            rootURL: rootedInsideExcludedAncestor,
            includeHidden: true,
            excludedDirectoryNames: customExclusions
        )
        #expect(Set(try await cliEngine.searchAll(rootedFilenameQuery).map(\.item.url)) == expectedRootedURLs)
        #expect(Set(try await nativeEngine.searchAll(rootedFilenameQuery).map(\.item.url)) == expectedRootedURLs)

        let rootedContentQuery = SearchQuery(
            text: "ANCESTOR_ROOT_NEEDLE",
            mode: .content,
            scope: .currentSubtree,
            rootURL: rootedInsideExcludedAncestor,
            includeHidden: true,
            excludedDirectoryNames: customExclusions
        )
        #expect(Set(try await cliEngine.searchAll(rootedContentQuery).map(\.item.url)) == expectedRootedURLs)
        #expect(Set(try await nativeEngine.searchAll(rootedContentQuery).map(\.item.url)) == expectedRootedURLs)

        // Direct regular-file root (`0o644`, no `+x` bit, situated inside `rust_workspace/target/src/`)
        let singleFileRootContentQuery = SearchQuery(
            text: "ANCESTOR_ROOT_NEEDLE",
            mode: .content,
            scope: .customRoots([insideRootEngine]),
            rootURL: rootedInsideExcludedAncestor,
            includeHidden: true,
            excludedDirectoryNames: customExclusions
        )
        #expect(try await nativeEngine.searchAll(singleFileRootContentQuery).map(\.item.url) == [insideRootEngine])
        if cliEngine.rgExecutableURL != nil {
            #expect(try await cliEngine.searchAll(singleFileRootContentQuery).map(\.item.url) == [insideRootEngine])
        }

        // 4. Multi-root `.content` search with an inaccessible root (`0o000` direct root AND child under `0o000` parent)
        //    continues searching remaining healthy roots, flushes their matches, and surfaces `FinderPlusError.permissionDenied`
        //    across both `nativeEngine` (independent of `rg` installation) and `cliEngine` (when `rg` is installed).
        if Darwin.geteuid() != 0 {
            let lockedRoot = try sandbox.makeDir("locked_root")
            let lockedChildUnderParent = try sandbox.makeDir("locked_root/inaccessible_child")
            _ = try sandbox.writeText("locked_root/inaccessible_child/secret.txt", "ANCESTOR_ROOT_NEEDLE locked\n")
            _ = lockedRoot.path.withCString { Darwin.chmod($0, 0o000) }
            defer {
                _ = lockedRoot.path.withCString { Darwin.chmod($0, 0o755) }
            }

            var enginesToVerify: [HybridSearchEngine] = [nativeEngine]
            if cliEngine.rgExecutableURL != nil {
                enginesToVerify.append(cliEngine)
            }

            for badRoot in [lockedRoot, lockedChildUnderParent] {
                let multiRootQuery = SearchQuery(
                    text: "ANCESTOR_ROOT_NEEDLE",
                    mode: .content,
                    scope: .customRoots([badRoot, rootedInsideExcludedAncestor]),
                    rootURL: rootedInsideExcludedAncestor,
                    includeHidden: true,
                    excludedDirectoryNames: customExclusions
                )
                for engineUnderTest in enginesToVerify {
                    var streamedBeforeThrow: [URL] = []
                    var caughtError: Error?
                    do {
                        for try await batch in engineUnderTest.search(multiRootQuery) {
                            streamedBeforeThrow.append(contentsOf: batch.map(\.item.url))
                        }
                    } catch {
                        caughtError = error
                    }
                    #expect(Set(streamedBeforeThrow) == expectedRootedURLs)
                    #expect((caughtError as? FinderPlusError) == .permissionDenied(badRoot))
                }
            }
        }
    }

    @Test("DarwinFolderSizeService discovers child mount-point boundaries and excludes them from recursive walks")
    func folderSizeSkipsNestedMountPointBoundaries() throws {
        let systemMounts = DarwinFolderSizeService.childMountPointPaths(under: "/System")
        #expect(systemMounts.contains("/System/Volumes/Data"))
        #expect(systemMounts.contains("/System/Volumes/VM"))
        #expect(!systemMounts.contains("/System"))

        let dataVolumeMounts = DarwinFolderSizeService.childMountPointPaths(under: "/System/Volumes/Data")
        #expect(!dataVolumeMounts.contains("/System/Volumes/Data"))

        let rootMounts = DarwinFolderSizeService.childMountPointPaths(under: "/")
        #expect(rootMounts.contains("/dev"))
        #expect(!rootMounts.contains("/"))

        // Verify `parseMinimalRecordsFromBuffer` skips directories matching `excludedMountPaths`
        // Layout: length(4) + returned(20) + error(4) + nameRef(8 @ +28) + objType(4 @ +36) + name("Data\0" @ +40)
        var dirBuf = [UInt8](repeating: 0, count: 64)
        dirBuf.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(64), toByteOffset: 0, as: UInt32.self)
            var ret = attribute_set_t()
            ret.commonattr = ATTR_CMN_RETURNED_ATTRS | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
            raw.storeBytes(of: ret, toByteOffset: 4, as: attribute_set_t.self)
            raw.storeBytes(of: UInt32(0), toByteOffset: 24, as: UInt32.self)
            let nameRef = attrreference_t(attr_dataoffset: 12, attr_length: 5)
            raw.storeBytes(of: nameRef, toByteOffset: 28, as: attrreference_t.self)
            raw.storeBytes(of: fsobj_type_t(VDIR.rawValue), toByteOffset: 36, as: fsobj_type_t.self)
            let nameBytes: [UInt8] = Array("Data".utf8) + [0]
            for (idx, b) in nameBytes.enumerated() {
                raw[40 + idx] = b
            }

            var subdirsSkipped: [String] = []
            var logical: Int64 = 0
            var alloc: Int64 = 0
            var files = 0
            var dirsSkipped = 0
            var nextThresh = 4_096
            DarwinFolderSizeService.parseMinimalRecordsFromBuffer(
                buffer: raw.baseAddress!,
                bufferByteLength: raw.count,
                entryCount: 1,
                dirPrefix: "/System/Volumes/",
                excludedMountPaths: ["/System/Volumes/Data"],
                discoveredSubdirs: &subdirsSkipped,
                totalLogicalBytes: &logical,
                totalAllocatedBytes: &alloc,
                totalFiles: &files,
                totalDirectories: &dirsSkipped,
                nextProgressThreshold: &nextThresh,
                onProgress: { _, _ in }
            )
            #expect(subdirsSkipped.isEmpty)
            #expect(dirsSkipped == 0)

            var subdirsIncluded: [String] = []
            var dirsIncluded = 0
            DarwinFolderSizeService.parseMinimalRecordsFromBuffer(
                buffer: raw.baseAddress!,
                bufferByteLength: raw.count,
                entryCount: 1,
                dirPrefix: "/System/Volumes/",
                excludedMountPaths: [],
                discoveredSubdirs: &subdirsIncluded,
                totalLogicalBytes: &logical,
                totalAllocatedBytes: &alloc,
                totalFiles: &files,
                totalDirectories: &dirsIncluded,
                nextProgressThreshold: &nextThresh,
                onProgress: { _, _ in }
            )
            #expect(subdirsIncluded == ["/System/Volumes/Data"])
            #expect(dirsIncluded == 1)
        }
    }
}
