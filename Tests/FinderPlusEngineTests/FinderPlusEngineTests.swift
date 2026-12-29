import Darwin
import Foundation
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

// MARK: - FinderPlusEngine Test Suites

@Suite("FinderPlusEngine Complete Verification Suite")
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

        // 1. Nested directory with 3 immediate children (`ATTR_DIR_ENTRYCOUNT`)
        let nestedDir = try sandbox.makeDir("NestedFolder")
        try sandbox.writeText("NestedFolder/a.txt", "a")
        try sandbox.writeText("NestedFolder/b.txt", "b")
        try sandbox.makeDir("NestedFolder/sub")

        // 2. Exact file size & POSIX permissions
        let payload = Data(repeating: 0x5A, count: 7_321)
        let exactFile = try sandbox.writeFile("script.sh", data: payload, posixMode: 0o751)

        // 3. Empty file & key file (regular file named `.key` must NOT be treated as a package!)
        let emptyFile = try sandbox.writeFile("empty.dat", data: Data(), posixMode: 0o600)
        let pemKeyFile = try sandbox.writeText("server.key", "PRIVATE KEY")

        // 4. Hidden dotfile & UF_HIDDEN non-dotfile
        let dotFile = try sandbox.writeText(".env.local", "SECRET=1")
        let ufHiddenFile = try sandbox.writeText("InvisibleFlagged.txt", "flagged hidden")
        let chflagsRC = ufHiddenFile.path.withCString { Darwin.chflags($0, UInt32(UF_HIDDEN)) }
        #expect(chflagsRC == 0)

        // 5. `.app` and `.xcodeproj` packages
        let appPkg = try sandbox.makeDir("DemoApp.app")
        try sandbox.writeText("DemoApp.app/Info.plist", "<plist/>")
        let projPkg = try sandbox.makeDir("FinderPlus.xcodeproj")

        // 6. Symlinks: symlink to file, symlink to directory, and broken symlink
        let linkToFile = sandbox.url.appendingPathComponent("link_to_script.sh")
        let linkToDir = sandbox.url.appendingPathComponent("link_to_nested")
        let brokenLink = sandbox.url.appendingPathComponent("broken_link")
        #expect(Darwin.symlink(exactFile.path, linkToFile.path) == 0)
        #expect(Darwin.symlink(nestedDir.path, linkToDir.path) == 0)
        #expect(Darwin.symlink(sandbox.url.appendingPathComponent("nonexistent_target").path, brokenLink.path) == 0)

        // 7. Finder tags (`com.apple.metadata:_kMDItemUserTags` binary plist)
        let taggedFile = try sandbox.writeText("TaggedDoc.md", "# Architecture")
        let plistBytes = try PropertyListSerialization.data(
            fromPropertyList: ["Urgent\n6", "Design\n4", "PlainLabel"],
            format: .binary,
            options: 0
        )
        let setxattrRC = plistBytes.withUnsafeBytes { rawBuf in
            Darwin.setxattr(
                taggedFile.path,
                DarwinDirectoryScanner.finderTagsXattrName,
                rawBuf.baseAddress,
                rawBuf.count,
                0,
                XATTR_NOFOLLOW
            )
        }
        #expect(setxattrRC == 0)

        let scanner = DarwinDirectoryScanner()

        // Scan including hidden items
        let allSnapshot = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
        let byName = Dictionary(uniqueKeysWithValues: allSnapshot.items.map { ($0.name, $0) })
        #expect(byName.count == 12)

        // Verify nested folder & ATTR_DIR_ENTRYCOUNT
        let nestedItem = try #require(byName["NestedFolder"])
        #expect(nestedItem.isDirectory)
        #expect(!nestedItem.isPackage)
        #expect(!nestedItem.isSymlink)
        #expect(nestedItem.childCount == 3)
        #expect(nestedItem.inode > 0)

        // Verify exact sizes, allocated size, permissions, and inode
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

        // Regular file with `.key` extension is NOT a directory bundle package
        let keyFileItem = try #require(byName["server.key"])
        #expect(!keyFileItem.isDirectory)
        #expect(!keyFileItem.isPackage)
        #expect(keyFileItem.url == pemKeyFile)

        // Hidden dotfile & UF_HIDDEN detection
        let dotItem = try #require(byName[".env.local"])
        #expect(dotItem.isHidden)
        #expect(dotItem.url == dotFile)

        let ufHiddenItem = try #require(byName["InvisibleFlagged.txt"])
        #expect(ufHiddenItem.isHidden)

        // Exclude hidden scan must filter out BOTH dotfile and UF_HIDDEN file
        let visibleSnapshot = try await scanner.scanDirectory(at: sandbox.url, includeHidden: false)
        let visibleNames = Set(visibleSnapshot.items.map(\.name))
        #expect(!visibleNames.contains(".env.local"))
        #expect(!visibleNames.contains("InvisibleFlagged.txt"))
        #expect(visibleNames.count == 10)

        // Package bundle detection
        let appItem = try #require(byName["DemoApp.app"])
        #expect(appItem.isDirectory)
        #expect(appItem.isPackage)
        #expect(appItem.iconDescriptor.customBundleURL == appPkg)
        #expect(appItem.contentTypeIdentifier == "com.apple.application-bundle")

        let projItem = try #require(byName["FinderPlus.xcodeproj"])
        #expect(projItem.isDirectory)
        #expect(projItem.isPackage)
        #expect(projItem.url == projPkg)

        // Symlink resolution
        let fileSymlinkItem = try #require(byName["link_to_script.sh"])
        #expect(fileSymlinkItem.isSymlink)
        #expect(!fileSymlinkItem.isDirectory)

        let dirSymlinkItem = try #require(byName["link_to_nested"])
        #expect(dirSymlinkItem.isSymlink)
        #expect(dirSymlinkItem.isDirectory)

        let brokenSymlinkItem = try #require(byName["broken_link"])
        #expect(brokenSymlinkItem.isSymlink)
        #expect(!brokenSymlinkItem.isDirectory)

        // Finder tags decoding
        let taggedItem = try #require(byName["TaggedDoc.md"])
        #expect(taggedItem.finderTags.count == 3)
        #expect(taggedItem.finderTags[0] == FinderTag(name: "Urgent", color: .red))
        #expect(taggedItem.finderTags[1] == FinderTag(name: "Design", color: .blue))
        #expect(taggedItem.finderTags[2] == FinderTag(name: "PlainLabel", color: .none))

        // Single-item `statItem(at:)` parity & missing item error
        let stattedTagged = try await scanner.statItem(at: taggedFile)
        #expect(stattedTagged.finderTags == taggedItem.finderTags)
        #expect(stattedTagged.logicalSize == taggedItem.logicalSize)

        let stattedEmpty = try await scanner.statItem(at: emptyFile)
        #expect(stattedEmpty.posixPermissions == 0o600)

        await #expect(throws: FinderPlusError.self) {
            _ = try await scanner.statItem(at: sandbox.url.appendingPathComponent("does-not-exist.xyz"))
        }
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
        // Warmup pass so APFS dentry cache is hot
        let warmup = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
        #expect(warmup.items.count == 5_000)

        // Timed 3-run median benchmark
        var durationsMs: [Double] = []
        for _ in 0..<3 {
            let snap = try await scanner.scanDirectory(at: sandbox.url, includeHidden: true)
            #expect(snap.items.count == 5_000)
            durationsMs.append(Double(snap.scanDurationMicroseconds) / 1_000.0)
        }
        durationsMs.sort()
        let medianMs = durationsMs[1]
        print("[Benchmark] DarwinDirectoryScanner 5,000-file scan median latency: \(String(format: "%.3f", medianMs)) ms (runs: \(durationsMs))")
        // Generous ceiling for Debug (-Onone) CI/parallel swarm load while logging exact ms
        #expect(medianMs < 50.0)
    }

    // MARK: 2. DarwinFolderSizeService

    @Test("DarwinFolderSizeService computes exact sizes, skips symlinks, caches/invalidates, and normalizes stream proportions")
    func folderSizeAccuracyCachingAndStreaming() async throws {
        let sandbox = try TempSandbox(prefix: "fp-foldersize")
        defer { sandbox.cleanup() }

        // External target that symlinks point to (MUST NOT be counted!)
        let outsideDir = try sandbox.makeDir("OutsideHuge")
        let outsideBigFile = try sandbox.writeFile("OutsideHuge/giant.bin", data: Data(repeating: 0xAA, count: 200_000))

        // Folder A: 10,000 bytes across nested directories + symlinks (including circular symlink!)
        let folderA = try sandbox.makeDir("Workspace/FolderA")
        try sandbox.writeFile("Workspace/FolderA/part1.bin", data: Data(repeating: 0x01, count: 4_000))
        try sandbox.writeFile("Workspace/FolderA/Sub1/part2.bin", data: Data(repeating: 0x02, count: 6_000))
        #expect(Darwin.symlink(outsideDir.path, folderA.appendingPathComponent("ext_dir_link").path) == 0)
        #expect(Darwin.symlink(outsideBigFile.path, folderA.appendingPathComponent("ext_file_link").path) == 0)
        #expect(Darwin.symlink(folderA.path, folderA.appendingPathComponent("Sub1/circular_loop").path) == 0)

        // Folder B: 25,000 bytes
        let folderB = try sandbox.makeDir("Workspace/FolderB")
        try sandbox.writeFile("Workspace/FolderB/data.bin", data: Data(repeating: 0x03, count: 25_000))

        // Folder C: 50,000 bytes
        let folderC = try sandbox.makeDir("Workspace/FolderC")
        try sandbox.writeFile("Workspace/FolderC/chunk1.bin", data: Data(repeating: 0x04, count: 30_000))
        try sandbox.writeFile("Workspace/FolderC/Deep/chunk2.bin", data: Data(repeating: 0x05, count: 20_000))

        let sizer = DarwinFolderSizeService()

        // Initially uncalculated
        let initialCached = await sizer.cachedSize(for: folderA)
        #expect(initialCached == .uncalculated)

        // Verify exact size & symlink non-traversal on Folder A
        let infoA = try await sizer.calculateFolderSize(at: folderA, forceRefresh: false)
        #expect(infoA.logicalBytes == 10_000)
        #expect(infoA.allocatedBytes >= 10_000)
        #expect(infoA.fileCount == 2)
        #expect(infoA.directoryCount == 1)

        // Verify LRU cache hit even after writing a new file before invalidation
        let extraFile = try sandbox.writeFile("Workspace/FolderA/Sub1/added.bin", data: Data(repeating: 0x09, count: 5_000))
        let cachedInfoA = try await sizer.calculateFolderSize(at: folderA, forceRefresh: false)
        #expect(cachedInfoA.logicalBytes == 10_000)

        // Invalidating child path must evict ancestor FolderA cache!
        await sizer.invalidate(at: extraFile)
        let afterInvalidateState = await sizer.cachedSize(for: folderA)
        #expect(afterInvalidateState == .uncalculated)

        // Remove extra file so FolderA is back to 10,000 bytes for sibling proportion test
        try FileManager.default.removeItem(at: extraFile)

        // Stream all 3 siblings and verify final proportions (10k / 50k = 0.2, 25k / 50k = 0.5, 50k / 50k = 1.0)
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

    // MARK: 3. FSEventsDirectoryWatcher

    @Test("FSEventsDirectoryWatcher detects live file creation and deletion")
    func fsEventsWatcherDetectsCreateAndDelete() async throws {
        let sandbox = try TempSandbox(prefix: "fp-fsevents")
        defer { sandbox.cleanup() }

        let watcher = FSEventsDirectoryWatcher(latency: 0.05)
        let stream = watcher.watch(directory: sandbox.url)
        let targetFile = sandbox.url.appendingPathComponent("live_watched.txt").standardizedFileURL

        // Give FSEventStreamStart a brief moment to attach to the kernel dispatch queue
        try await Task.sleep(nanoseconds: 120_000_000)

        let collector = Task<[DirectoryChangeEvent], Never> {
            var events: [DirectoryChangeEvent] = []
            for await event in stream {
                events.append(event)
                let touchedTarget = event.affectedURLs.contains(targetFile)
                if touchedTarget && events.count >= 2 {
                    break
                }
            }
            return events
        }

        // Trigger creation
        try Data("created!".utf8).write(to: targetFile)
        try await Task.sleep(nanoseconds: 180_000_000)

        // Trigger deletion
        try FileManager.default.removeItem(at: targetFile)

        // Allow coalesced FSEvents window (50ms) to flush deletion event, then stop watching
        try await Task.sleep(nanoseconds: 350_000_000)
        await watcher.stopWatching(directory: sandbox.url)

        let received = await collector.value
        #expect(!received.isEmpty)

        let allAffected = Set(received.flatMap(\.affectedURLs))
        #expect(allAffected.contains(targetFile))

        var combinedFlags: DirectoryChangeFlags = []
        for ev in received {
            #expect(ev.watchedDirectoryURL == sandbox.url)
            combinedFlags.formUnion(ev.flags)
        }
        #expect(combinedFlags.contains(.created) || combinedFlags.contains(.modified))
        #expect(combinedFlags.contains(.removed) || combinedFlags.contains(.renamed) || combinedFlags.contains(.modified))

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

        // Verify BOTH primary (`fd` + `rg`) and native Swift (`getattrlistbulk` BFS + file reader) engines!
        let engines: [HybridSearchEngine] = [
            HybridSearchEngine(preferNativeFallbacks: false),
            HybridSearchEngine(preferNativeFallbacks: true)
        ]

        for engine in engines {
            // 1. Everything `ext:swift` + `size:>1kb`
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

            // 2. Regex filename search `/^report_[0-9]+\.json$/`
            let regexQuery = SearchQuery.parseEverythingSyntax(
                "/^report_[0-9]+\\.json$/",
                rootURL: sandbox.url,
                mode: .filename,
                scope: .currentSubtree
            )
            let regexHits = try await engine.searchAll(regexQuery)
            let regexURLs = Set(regexHits.map(\.item.url))
            #expect(regexURLs == Set([jsonReport1, jsonReport2]))

            // 3. Hidden toggle check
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

            // 4. Content search with exact line numbers & matched line preview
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

    // MARK: 5. GitStatusService

    @Test("GitStatusService detects branch, modified, staged, untracked files, and propagates ancestor folder badges")
    func gitStatusPorcelainV2AndAncestorPropagation() async throws {
        let nonRepo = try TempSandbox(prefix: "fp-nongit")
        defer { nonRepo.cleanup() }

        let gitService = GitStatusService(cacheTTLSeconds: 30.0)
        #expect(await gitService.repositoryRoot(for: nonRepo.url) == nil)
        #expect(await gitService.statusSummary(for: nonRepo.url) == nil)

        let repo = try TempSandbox(prefix: "fp-gitrepo")
        defer { repo.cleanup() }

        try runGit(["init", "-b", "main"], in: repo.url)
        let trackedModified = try repo.writeText("Sources/Core/Engine.swift", "let v = 1\n")
        let trackedClean = try repo.writeText("README.md", "# FinderPlus\n")
        try runGit(["add", "."], in: repo.url)
        try runGit(["commit", "-m", "Initial commit"], in: repo.url)

        // 1. Modify tracked file in worktree
        try repo.writeText("Sources/Core/Engine.swift", "let v = 2\n")
        // 2. Stage a newly added file
        let stagedNewFile = try repo.writeText("Sources/StagedFeature.swift", "struct Feature {}\n")
        try runGit(["add", "Sources/StagedFeature.swift"], in: repo.url)
        // 3. Create a deeply nested untracked file
        let untrackedNested = try repo.writeText("Docs/Guides/QuickStart.md", "Quick start\n")

        let nestedLookupDir = repo.url.appendingPathComponent("Sources/Core", isDirectory: true)
        let detectedRoot = await gitService.repositoryRoot(for: nestedLookupDir)
        #expect(detectedRoot == repo.url)

        let summary = try #require(await gitService.statusSummary(for: nestedLookupDir))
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

        // Verify dirty badge propagation to ancestor folders (`Sources/Core`, `Sources`, `Docs/Guides`, `Docs`)
        let sourcesCoreDir = repo.url.appendingPathComponent("Sources/Core", isDirectory: true).standardizedFileURL
        let sourcesDir = repo.url.appendingPathComponent("Sources", isDirectory: true).standardizedFileURL
        let docsGuidesDir = repo.url.appendingPathComponent("Docs/Guides", isDirectory: true).standardizedFileURL
        let docsDir = repo.url.appendingPathComponent("Docs", isDirectory: true).standardizedFileURL

        #expect(summary.fileStatuses[sourcesCoreDir] == .modified)
        // `Sources` contains both `.modified` (rank 1) and `.added` (rank 3) -> highest priority `.modified` wins!
        #expect(summary.fileStatuses[sourcesDir] == .modified)
        #expect(summary.fileStatuses[docsGuidesDir] == .untracked)
        #expect(summary.fileStatuses[docsDir] == .untracked)

        // Verify `invalidate(for:)` refreshes cached repository state after committing changes
        try runGit(["add", "."], in: repo.url)
        try runGit(["commit", "-m", "Clean tree"], in: repo.url)

        // Before invalidation, 30s TTL cache still reports dirty
        let cachedDirty = try #require(await gitService.statusSummary(for: repo.url))
        #expect(cachedDirty.isDirty)

        await gitService.invalidate(for: repo.url)
        let refreshedClean = try #require(await gitService.statusSummary(for: repo.url))
        #expect(!refreshedClean.isDirty)
        #expect(refreshedClean.fileStatuses.isEmpty)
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

        // Verify `observeVolumes()` yields initial volume list promptly
        var iterator = manager.observeVolumes().makeAsyncIterator()
        let firstObserved = await iterator.next()
        #expect(firstObserved?.contains(where: { $0.mountPoint.path == "/" }) == true)

        // Safety check: attempting to eject `/` throws `volumeEjectFailed`
        await #expect(throws: FinderPlusError.self) {
            try await manager.ejectVolume(at: URL(fileURLWithPath: "/", isDirectory: true))
        }
    }
}
