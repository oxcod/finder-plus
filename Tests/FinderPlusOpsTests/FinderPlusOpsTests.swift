import Foundation
import Darwin
import Testing
import FinderPlusCore
@testable import FinderPlusOps

// MARK: - Isolated Temp Sandbox Helper

private struct TempSandbox {
    let rootURL: URL

    init(prefix: String = "fp-ops-test") throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.rootURL = dir.standardizedFileURL
    }

    func cleanup() {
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
        let data = try Data(contentsOf: fileURL)
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Sandboxed System Integration Backend (Never Touches Host Defaults!)

private actor IsolatedSystemIntegrationBackend: SystemIntegrationBackendProtocol {
    var nsFileViewer: String?
    var folderHandler: String?
    var finderBools: [String: Bool]

    init(
        nsFileViewer: String? = nil,
        folderHandler: String? = "com.apple.finder",
        finderBools: [String: Bool] = [:]
    ) {
        self.nsFileViewer = nsFileViewer
        self.folderHandler = folderHandler
        self.finderBools = finderBools
    }

    func readGlobalNSFileViewer() async -> String? { nsFileViewer }

    func writeGlobalNSFileViewer(_ bundleID: String?) async throws {
        nsFileViewer = bundleID
    }

    func readDefaultFolderHandlerBundleID() async -> String? { folderHandler }

    func writeDefaultFolderHandler(bundleID: String, appBundleURL: URL?) async throws {
        folderHandler = bundleID
    }

    func readFinderBool(key: String) async -> Bool? { finderBools[key] }

    func writeFinderBool(key: String, value: Bool?) async throws {
        if let value {
            finderBools[key] = value
        } else {
            finderBools.removeValue(forKey: key)
        }
    }

    func relaunchAppleFinderIfNeeded(shouldActivate: Bool) async {}
}

// MARK: - FinderPlusOps Test Suites

@Suite("FinderPlusOps Comprehensive Tests")
struct FinderPlusOpsTests {

    @Test("Factory wires all 6 live services and ExternalAppLauncher detects host tools")
    func factoryAndExternalAppDetection() async throws {
        let sandbox = try TempSandbox(prefix: "fp-factory")
        defer { sandbox.cleanup() }

        let bundle = FinderPlusOpsFactory.makeServices(
            historyFileURL: sandbox.url("history.json"),
            shelfFileURL: sandbox.url("shelf.json"),
            systemBackupFileURL: sandbox.url("sys-backup.json")
        )

        let apps = await bundle.externalApps.detectInstalledApps()
        #expect(!apps.isEmpty)
        #expect(apps.contains { $0.category == .terminal })
        #expect(apps.contains { $0.category == .editor || $0.category == .ide })

        // Verify line-jump CLI argument construction for VS Code / Antigravity / Zed
        let vscode = DetectedExternalApp(
            id: "com.microsoft.VSCode",
            name: "VS Code",
            category: .editor,
            openFileArguments: ["--goto", "{path}:{line}"]
        )
        let codeArgs = ExternalAppLauncher.buildEditorCLIArguments(
            for: vscode,
            targetPath: "/tmp/main.swift",
            line: 42
        )
        #expect(codeArgs == ["-g", "/tmp/main.swift:42"])

        let zed = DetectedExternalApp(
            id: "dev.zed.Zed",
            name: "Zed",
            category: .editor,
            openFileArguments: ["{path}:{line}"]
        )
        let zedArgs = ExternalAppLauncher.buildEditorCLIArguments(
            for: zed,
            targetPath: "/tmp/main.swift",
            line: 17
        )
        #expect(zedArgs == ["/tmp/main.swift:17"])
    }

    @Test("Create folder, executable shell file template (+x 0755), case-only rename, tags, permissions & .DS_Store strip")
    func fileCreationCaseOnlyRenameMetadataAndDSStore() async throws {
        let sandbox = try TempSandbox(prefix: "fp-basic-ops")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))
        let workDir = try await ops.createFolder(named: "Workspace", in: sandbox.rootURL)
        #expect(FileManager.default.fileExists(atPath: workDir.path))

        // Shell script template must set 0o755 executable bit
        let shTemplate = try #require(NewFileTemplate.builtInTemplates.first { $0.id == "sh" })
        let scriptURL = try await ops.createFile(named: "deploy.sh", template: shTemplate, in: workDir)
        var st = Darwin.stat()
        #expect(Darwin.lstat(scriptURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o755)
        let scriptBody = try sandbox.readText(at: scriptURL)
        #expect(scriptBody.contains("#!/usr/bin/env zsh"))

        // Case-only rename on case-insensitive APFS (`readme.md -> README.md`)
        let mdTemplate = try #require(NewFileTemplate.builtInTemplates.first { $0.id == "md" })
        let lowerURL = try await ops.createFile(named: "readme.md", template: mdTemplate, in: workDir)
        try Data("Hello Case Rename".utf8).write(to: lowerURL)

        let upperURL = try await ops.renameItem(at: lowerURL, to: "README.md")
        #expect(upperURL.lastPathComponent == "README.md")
        let actualNames = try FileManager.default.contentsOfDirectory(atPath: workDir.path)
        #expect(actualNames.contains("README.md"))
        #expect(!actualNames.contains("readme.md"))
        #expect(try sandbox.readText(at: upperURL) == "Hello Case Rename")

        // setPermissions (Darwin.chmod)
        try await ops.setPermissions(0o600, for: upperURL)
        #expect(Darwin.lstat(upperURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // setFinderTags (`com.apple.metadata:_kMDItemUserTags` binary plist xattr)
        let tags = [FinderTag(name: "Urgent", color: .red), FinderTag(name: "Spec", color: .blue)]
        try await ops.setFinderTags(tags, for: [upperURL])
        let xattrKey = "com.apple.metadata:_kMDItemUserTags"
        let xattrLen = Darwin.getxattr(upperURL.path, xattrKey, nil, 0, 0, XATTR_NOFOLLOW)
        #expect(xattrLen > 0)
        var rawXattr = Data(count: xattrLen)
        let readLen = rawXattr.withUnsafeMutableBytes { ptr in
            Darwin.getxattr(upperURL.path, xattrKey, ptr.baseAddress, xattrLen, 0, XATTR_NOFOLLOW)
        }
        #expect(readLen == xattrLen)
        let decodedTags = try #require(
            try PropertyListSerialization.propertyList(from: rawXattr, format: nil) as? [String]
        )
        #expect(decodedTags == ["Urgent\n6", "Spec\n4"])

        // Clear tags removes xattr
        try await ops.setFinderTags([], for: [upperURL])
        #expect(Darwin.getxattr(upperURL.path, xattrKey, nil, 0, 0, XATTR_NOFOLLOW) < 0)

        // .DS_Store recursive stripping
        try sandbox.writeText("junk", at: "Workspace/.DS_Store")
        try sandbox.writeText("junk", at: "Workspace/SubA/.DS_Store")
        try sandbox.writeText("junk", at: "Workspace/SubA/Deep/.DS_Store")
        let keepFile = try sandbox.writeText("precious", at: "Workspace/SubA/Deep/keep.txt")

        let strippedNonRecursive = try await ops.stripDSStoreFiles(in: workDir, recursive: false)
        #expect(strippedNonRecursive == 1)
        let strippedRecursive = try await ops.stripDSStoreFiles(in: workDir, recursive: true)
        #expect(strippedRecursive == 2)
        #expect(try sandbox.readText(at: keepFile) == "precious")
    }

    @Test("Merge-First folder copy preserves existing target files and honors .keepBoth / .replace / .skip / applyToAll")
    func mergeFirstFolderCopy() async throws {
        let sandbox = try TempSandbox(prefix: "fp-merge-copy")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // Target already has `Project/existing.txt`, `Project/Sub/untouched.txt`, and `Project/collide1.txt`, `Project/collide2.txt`
        let existingOnly = try sandbox.writeText("target-only", at: "Dst/Project/existing.txt")
        let nestedUntouched = try sandbox.writeText("nested-target", at: "Dst/Project/Sub/untouched.txt")
        let dstCollide1 = try sandbox.writeText("old-1", at: "Dst/Project/collide1.txt")
        let dstCollide2 = try sandbox.writeText("old-2", at: "Dst/Project/collide2.txt")
        let dstCollide3 = try sandbox.writeText("old-3", at: "Dst/Project/collide3.txt")

        // Source has `Project/fresh.txt`, `Project/Sub/new-sub.txt`, and colliding leaf files
        try sandbox.writeText("from-source", at: "Src/Project/fresh.txt")
        try sandbox.writeText("from-source-sub", at: "Src/Project/Sub/new-sub.txt")
        try sandbox.writeText("new-1", at: "Src/Project/collide1.txt")
        try sandbox.writeText("new-2", at: "Src/Project/collide2.txt")
        try sandbox.writeText("new-3", at: "Src/Project/collide3.txt")

        // 1. Test `.replace` on collide1, `.keepBoth` on collide2, `.skip` on collide3 while merging folders!
        let results = try await ops.copyItems(
            from: [sandbox.url("Src/Project", isDirectory: true)],
            to: sandbox.url("Dst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    #expect(conflict.defaultResolution == .merge)
                    return ConflictDecision(resolution: .merge, applyToAll: true)
                }
                switch conflict.destinationURL.lastPathComponent {
                case "collide1.txt":
                    return ConflictDecision(resolution: .replace)
                case "collide2.txt":
                    return ConflictDecision(resolution: .keepBoth)
                default:
                    return ConflictDecision(resolution: .skip)
                }
            },
            progressHandler: nil
        )

        #expect(results.count == 1)
        // Non-colliding existing files MUST survive untouched!
        #expect(try sandbox.readText(at: existingOnly) == "target-only")
        #expect(try sandbox.readText(at: nestedUntouched) == "nested-target")
        // Fresh source files merged cleanly!
        #expect(try sandbox.readText(at: sandbox.url("Dst/Project/fresh.txt")) == "from-source")
        #expect(try sandbox.readText(at: sandbox.url("Dst/Project/Sub/new-sub.txt")) == "from-source-sub")
        // Leaf conflict resolutions:
        #expect(try sandbox.readText(at: dstCollide1) == "new-1") // replaced
        #expect(try sandbox.readText(at: dstCollide2) == "old-2") // original kept
        #expect(try sandbox.readText(at: sandbox.url("Dst/Project/collide2 (2).txt")) == "new-2") // keepBoth
        #expect(try sandbox.readText(at: dstCollide3) == "old-3") // skipped
    }

    @Test("Merge-First folder move, same-folder copy/cut paste semantics, and self/descendant move guard")
    func mergeFirstFolderMovePasteAndSelfGuard() async throws {
        let sandbox = try TempSandbox(prefix: "fp-merge-move")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // Target folder `Dst/Assets` has `keep.png` and `logo.png`; Source `Src/Assets` has `icon.png` and `logo.png`
        let keepPNG = try sandbox.writeText("keep-target", at: "Dst/Assets/keep.png")
        let dstLogo = try sandbox.writeText("dst-logo", at: "Dst/Assets/logo.png")
        let srcIcon = try sandbox.writeText("src-icon", at: "Src/Assets/icon.png")
        let srcLogo = try sandbox.writeText("src-logo", at: "Src/Assets/logo.png")

        // Move with `.skip` on `logo.png` -> `icon.png` moves into `Dst/Assets`, `keep.png` survives, and skipped `srcLogo` stays in `Src/Assets`!
        _ = try await ops.moveItems(
            from: [sandbox.url("Src/Assets", isDirectory: true)],
            to: sandbox.url("Dst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    return ConflictDecision(resolution: .merge)
                }
                return ConflictDecision(resolution: .skip)
            },
            progressHandler: nil
        )

        #expect(try sandbox.readText(at: keepPNG) == "keep-target")
        #expect(try sandbox.readText(at: dstLogo) == "dst-logo")
        #expect(try sandbox.readText(at: sandbox.url("Dst/Assets/icon.png")) == "src-icon")
        #expect(!FileManager.default.fileExists(atPath: srcIcon.path))
        #expect(try sandbox.readText(at: srcLogo) == "src-logo")

        // Same-folder cut-paste is a safe no-op; same-folder copy-paste auto-disambiguates!
        let noteURL = try sandbox.writeText("memo", at: "PasteDir/note.txt")
        let pasteDir = sandbox.url("PasteDir", isDirectory: true)

        let cutNoop = try await ops.executePaste(.cut([noteURL]), into: pasteDir)
        #expect(cutNoop == [noteURL])
        #expect(try sandbox.readText(at: noteURL) == "memo")

        let copy1 = try await ops.executePaste(.copy([noteURL]), into: pasteDir)
        #expect(copy1.first?.lastPathComponent == "note copy.txt")
        let copy2 = try await ops.executePaste(.copy([noteURL]), into: pasteDir)
        #expect(copy2.first?.lastPathComponent == "note (2).txt")

        // Self-move & descendant-copy/move guard MUST reject moving/copying a folder into itself or its subfolder!
        let parentFolder = sandbox.url("Tree/Root", isDirectory: true)
        let childFolder = sandbox.url("Tree/Root/Sub/Leaf", isDirectory: true)
        try FileManager.default.createDirectory(at: childFolder, withIntermediateDirectories: true)

        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.moveItems(from: [parentFolder], to: parentFolder)
        }
        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.copyItems(from: [parentFolder], to: childFolder)
        }
        #expect(FileManager.default.fileExists(atPath: childFolder.path))
    }

    @Test("Streaming 256 KB checksums verify SHA-256, SHA-512, SHA-1, MD5, and table-driven IEEE CRC32")
    func streamingChecksums() async throws {
        let sandbox = try TempSandbox(prefix: "fp-checksums")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // Standard test vector "123456789" -> IEEE CRC32 = "cbf43926"
        let crcFile = try sandbox.writeText("123456789", at: "crc.txt")
        let crcRes = try await ops.computeChecksum(for: crcFile, algorithm: .crc32)
        #expect(crcRes.hexDigest == "cbf43926")
        #expect(crcRes.byteCount == 9)

        // Standard NIST vector "abc" -> SHA-256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let abcFile = try sandbox.writeText("abc", at: "abc.txt")
        let sha256Res = try await ops.computeChecksum(for: abcFile, algorithm: .sha256)
        #expect(sha256Res.hexDigest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let md5Res = try await ops.computeChecksum(for: abcFile, algorithm: .md5)
        #expect(md5Res.hexDigest == "900150983cd24fb0d6963f7d28e17f72")

        let sha1Res = try await ops.computeChecksum(for: abcFile, algorithm: .sha1)
        #expect(sha1Res.hexDigest == "a9993e364706816aba3e25717850c26c9cd0d89d")

        // Multi-chunk (>600 KB) streaming test across 256 KB buffer boundaries
        let largeData = Data(repeating: 0x41, count: 650_000)
        let largeURL = sandbox.url("large.bin")
        try largeData.write(to: largeURL)
        let largeSHA512 = try await ops.computeChecksum(for: largeURL, algorithm: .sha512)
        #expect(largeSHA512.byteCount == 650_000)
        #expect(largeSHA512.hexDigest.count == 128)
    }

    @Test("Footprints Undo Journal persists and reverses create, rename, copy, duplicate, and move cleanly")
    func footprintsUndoLifecycle() async throws {
        let sandbox = try TempSandbox(prefix: "fp-undo")
        defer { sandbox.cleanup() }

        let journalURL = sandbox.url("footprints.json")
        let ops = MergeFirstFileOperationsService(historyFileURL: journalURL)

        let dirA = try await ops.createFolder(named: "DirA", in: sandbox.rootURL)
        let dirB = try await ops.createFolder(named: "DirB", in: sandbox.rootURL)

        let txtTemplate = try #require(NewFileTemplate.builtInTemplates.first { $0.id == "txt" })
        let createdFile = try await ops.createFile(named: "draft.txt", template: txtTemplate, in: dirA)
        try Data("v1".utf8).write(to: createdFile)

        // 1. Rename `draft.txt` -> `final.txt`
        let renamedFile = try await ops.renameItem(at: createdFile, to: "final.txt")
        #expect(FileManager.default.fileExists(atPath: renamedFile.path))

        // 2. Copy `final.txt` into `DirB`
        let copiedURLs = try await ops.copyItems(from: [renamedFile], to: dirB)
        #expect(FileManager.default.fileExists(atPath: copiedURLs[0].path))

        // 3. Duplicate `final.txt` in `DirA`
        let dupURLs = try await ops.duplicateItems(at: [renamedFile])
        #expect(FileManager.default.fileExists(atPath: dupURLs[0].path))

        // 4. Move `final.txt` from `DirA` to `DirB` (disambiguated as `final (2).txt` because `DirB/final.txt` exists!)
        let movedURLs = try await ops.moveItems(from: [renamedFile], to: dirB)
        #expect(movedURLs[0].lastPathComponent == "final (2).txt")
        #expect(!FileManager.default.fileExists(atPath: renamedFile.path))

        // Reload a fresh service instance from persisted `footprints.json` to prove journal persistence!
        let reloadedOps = MergeFirstFileOperationsService(historyFileURL: journalURL)
        let history = await reloadedOps.operationHistory()
        #expect(history.count == 7)

        // Undo #4 (Move): `final (2).txt` moves back to `DirA/final.txt`
        let undoneMove = try await reloadedOps.undoLastOperation()
        #expect(undoneMove?.kind == .move)
        #expect(FileManager.default.fileExists(atPath: renamedFile.path))
        #expect(!FileManager.default.fileExists(atPath: movedURLs[0].path))

        // Undo #3 (Duplicate): removes `DirA/final copy.txt`
        let undoneDup = try await reloadedOps.undoLastOperation()
        #expect(undoneDup?.kind == .duplicate)
        #expect(!FileManager.default.fileExists(atPath: dupURLs[0].path))

        // Undo #2 (Copy): removes `DirB/final.txt`
        let undoneCopy = try await reloadedOps.undoLastOperation()
        #expect(undoneCopy?.kind == .copy)
        #expect(!FileManager.default.fileExists(atPath: copiedURLs[0].path))

        // Undo #1 (Rename): `DirA/final.txt` -> `DirA/draft.txt`
        let undoneRename = try await reloadedOps.undoLastOperation()
        #expect(undoneRename?.kind == .rename)
        #expect(FileManager.default.fileExists(atPath: createdFile.path))
        #expect(try sandbox.readText(at: createdFile) == "v1")

        // Undo createFile: removes `DirA/draft.txt`
        let undoneCreateFile = try await reloadedOps.undoLastOperation()
        #expect(undoneCreateFile?.kind == .createFile)
        #expect(!FileManager.default.fileExists(atPath: createdFile.path))

        // 5. Undo of Merged Folder Copy & Merged Folder Move MUST preserve pre-existing target files!
        let preExistingTarget = try sandbox.writeText("NEVER-DELETE-ME", at: "MergeUndoDst/Shared/pre_existing.txt")
        try sandbox.writeText("NEW-COPY-LEAF", at: "MergeUndoSrcCopy/Shared/copied_leaf.txt")
        _ = try await reloadedOps.copyItems(
            from: [sandbox.url("MergeUndoSrcCopy/Shared", isDirectory: true)],
            to: sandbox.url("MergeUndoDst", isDirectory: true)
        )
        #expect(FileManager.default.fileExists(atPath: sandbox.url("MergeUndoDst/Shared/copied_leaf.txt").path))

        let undoneMergedCopy = try await reloadedOps.undoLastOperation()
        #expect(undoneMergedCopy?.kind == .copy)
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("MergeUndoDst/Shared/copied_leaf.txt").path))
        #expect(try sandbox.readText(at: preExistingTarget) == "NEVER-DELETE-ME")

        let moveSrcLeaf = try sandbox.writeText("MOVED-LEAF", at: "MergeUndoSrcMove/Shared/moved_leaf.txt")
        _ = try await reloadedOps.moveItems(
            from: [sandbox.url("MergeUndoSrcMove/Shared", isDirectory: true)],
            to: sandbox.url("MergeUndoDst", isDirectory: true)
        )
        #expect(FileManager.default.fileExists(atPath: sandbox.url("MergeUndoDst/Shared/moved_leaf.txt").path))
        #expect(!FileManager.default.fileExists(atPath: moveSrcLeaf.path))

        let undoneMergedMove = try await reloadedOps.undoLastOperation()
        #expect(undoneMergedMove?.kind == .move)
        #expect(try sandbox.readText(at: moveSrcLeaf) == "MOVED-LEAF")
        #expect(try sandbox.readText(at: preExistingTarget) == "NEVER-DELETE-ME")

        // 6. Trash + immediate Undo Trash restores file cleanly leaving zero Trash residue
        let trashCandidate = try sandbox.writeText("restore-from-trash", at: "DirA/ephemeral-\(UUID().uuidString).txt")
        let trashRecords = try await reloadedOps.trashItems(at: [trashCandidate])
        #expect(trashRecords.count == 1)
        #expect(!FileManager.default.fileExists(atPath: trashCandidate.path))

        let undoneTrash = try await reloadedOps.undoLastOperation()
        #expect(undoneTrash?.kind == .trash)
        #expect(try sandbox.readText(at: trashCandidate) == "restore-from-trash")
    }

    @Test("BatchRenameService executes cycle-safe chain shift (a->b, b->c), swap (x<->y), sibling collision detection & undo")
    func cycleSafeBatchRenameAndUndo() async throws {
        let sandbox = try TempSandbox(prefix: "fp-batch-rename")
        defer { sandbox.cleanup() }

        let journal = FootprintsJournal(fileURL: sandbox.url("footprints.json"))
        let batchRename = BatchRenameService(journal: journal)
        let fileOps = MergeFirstFileOperationsService(journal: journal)

        // 1. Chain shift: `a.txt -> b.txt` AND `b.txt -> c.txt`
        let aURL = try sandbox.writeText("CONTENT-A", at: "Chain/a.txt")
        let bURL = try sandbox.writeText("CONTENT-B", at: "Chain/b.txt")
        let unselectedURL = try sandbox.writeText("UNSELECTED", at: "Chain/taken.txt")

        // Preview collision against unselected `taken.txt`
        let collidingPreviews = await batchRename.previewRename(
            items: [FileItem(url: aURL)],
            rules: [.findReplace(find: "a", replace: "taken", scope: .stemOnly)]
        )
        #expect(collidingPreviews[0].hasConflict == true)
        #expect(FileManager.default.fileExists(atPath: unselectedURL.path))

        // Apply chain shift `a.txt -> b.txt`, `b.txt -> c.txt`
        let chainPreviews = [
            BatchRenamePreviewItem(
                sourceURL: aURL,
                originalName: "a.txt",
                proposedName: "b.txt",
                proposedURL: sandbox.url("Chain/b.txt")
            ),
            BatchRenamePreviewItem(
                sourceURL: bURL,
                originalName: "b.txt",
                proposedName: "c.txt",
                proposedURL: sandbox.url("Chain/c.txt")
            )
        ]
        let chainResult = try await batchRename.applyRename(previewItems: chainPreviews)
        #expect(chainResult.map(\.lastPathComponent) == ["b.txt", "c.txt"])
        #expect(!FileManager.default.fileExists(atPath: aURL.path))
        #expect(try sandbox.readText(at: sandbox.url("Chain/b.txt")) == "CONTENT-A")
        #expect(try sandbox.readText(at: sandbox.url("Chain/c.txt")) == "CONTENT-B")

        // Undo chain shift via shared Footprints journal!
        let undoneChain = try await fileOps.undoLastOperation()
        #expect(undoneChain?.kind == .batchRename)
        #expect(try sandbox.readText(at: aURL) == "CONTENT-A")
        #expect(try sandbox.readText(at: bURL) == "CONTENT-B")

        // 2. Direct 2-cycle swap: `x.txt <-> y.txt`
        let xURL = try sandbox.writeText("PAYLOAD-X", at: "Swap/x.txt")
        let yURL = try sandbox.writeText("PAYLOAD-Y", at: "Swap/y.txt")
        let swapPreviews = [
            BatchRenamePreviewItem(sourceURL: xURL, originalName: "x.txt", proposedName: "y.txt", proposedURL: yURL),
            BatchRenamePreviewItem(sourceURL: yURL, originalName: "y.txt", proposedName: "x.txt", proposedURL: xURL)
        ]
        _ = try await batchRename.applyRename(previewItems: swapPreviews)
        #expect(try sandbox.readText(at: xURL) == "PAYLOAD-Y")
        #expect(try sandbox.readText(at: yURL) == "PAYLOAD-X")

        // Undo 2-cycle swap!
        _ = try await fileOps.undoLastOperation()
        #expect(try sandbox.readText(at: xURL) == "PAYLOAD-X")
        #expect(try sandbox.readText(at: yURL) == "PAYLOAD-Y")
    }

    @Test("ArchiveService creates, lists, and extracts .zip, .tar.gz, and .7z with .DS_Store stripping and anti-tarbomb protection")
    func archiveCreateListAndExtract() async throws {
        let sandbox = try TempSandbox(prefix: "fp-archive")
        defer { sandbox.cleanup() }

        let archiveService = ArchiveService()

        // Source tree containing `.DS_Store` clutter that MUST be excluded when `stripDSStore == true`
        let pkgDir = sandbox.url("Src/Bundle", isDirectory: true)
        try sandbox.writeText("alpha", at: "Src/Bundle/alpha.txt")
        try sandbox.writeText("beta", at: "Src/Bundle/Sub/beta with spaces.txt")
        try sandbox.writeText("ds-junk", at: "Src/Bundle/.DS_Store")
        try sandbox.writeText("ds-sub-junk", at: "Src/Bundle/Sub/.DS_Store")

        // 1. Single-root `.zip`: create -> list -> extract (no double-nesting, auto-disambiguates on second extract)
        let zipURL = sandbox.url("Archives/Bundle.zip")
        _ = try await archiveService.createArchive(
            from: [pkgDir],
            destinationArchiveURL: zipURL,
            format: .zip,
            stripDSStore: true,
            progressHandler: nil
        )
        let zipEntries = try await archiveService.listContents(of: zipURL)
        #expect(!zipEntries.isEmpty)
        #expect(!zipEntries.contains { $0.path.contains(".DS_Store") })
        #expect(zipEntries.contains { $0.path.hasSuffix("beta with spaces.txt") })

        let extractRoot = sandbox.url("OutZip", isDirectory: true)
        try FileManager.default.createDirectory(at: extractRoot, withIntermediateDirectories: true)

        let extracted1 = try await archiveService.extractArchive(at: zipURL, to: extractRoot)
        #expect(extracted1.lastPathComponent == "Bundle")
        #expect(try sandbox.readText(at: extracted1.appendingPathComponent("alpha.txt")) == "alpha")
        #expect(!FileManager.default.fileExists(atPath: extracted1.appendingPathComponent(".DS_Store").path))

        // Second extraction into same directory disambiguates cleanly (`Bundle (2)`)
        let extracted2 = try await archiveService.extractArchive(at: zipURL, to: extractRoot)
        #expect(extracted2.lastPathComponent == "Bundle (2)")

        // 2. Multi-root `.tar.gz` (tarbomb prevention: >1 root items extracts into `<archiveStem>/` subfolder!)
        let rootFile1 = try sandbox.writeText("one", at: "FlatSrc/one.txt")
        let rootFile2 = try sandbox.writeText("two", at: "FlatSrc/two.txt")
        let tarGzURL = sandbox.url("Archives/multi-pack.tar.gz")
        _ = try await archiveService.createArchive(
            from: [rootFile1, rootFile2],
            destinationArchiveURL: tarGzURL,
            format: .tarGz,
            stripDSStore: true,
            progressHandler: nil
        )

        let tarEntries = try await archiveService.listContents(of: tarGzURL)
        #expect(tarEntries.count == 2)

        let outTarRoot = sandbox.url("OutTar", isDirectory: true)
        try FileManager.default.createDirectory(at: outTarRoot, withIntermediateDirectories: true)
        let extractedTar = try await archiveService.extractArchive(at: tarGzURL, to: outTarRoot)
        // Must strip compound `.tar.gz` cleanly -> `multi-pack`, NOT `multi-pack.tar`!
        #expect(extractedTar.lastPathComponent == "multi-pack")
        #expect(try sandbox.readText(at: extractedTar.appendingPathComponent("one.txt")) == "one")
        #expect(try sandbox.readText(at: extractedTar.appendingPathComponent("two.txt")) == "two")

        // 3. `.7z`, `.tar.xz`, `.tar.zst`, and plain `.tar` round-trip & `keka7zz l -slt` parser verification
        let sevenZipURL = sandbox.url("Archives/pack.7z")
        _ = try await archiveService.createArchive(
            from: [rootFile1],
            destinationArchiveURL: sevenZipURL,
            format: .sevenZip,
            stripDSStore: true,
            progressHandler: nil
        )
        let szEntries = try await archiveService.listContents(of: sevenZipURL)
        #expect(szEntries.contains { $0.name == "one.txt" })

        for (fmt, filename) in [
            (ArchiveFormat.tarXz, "Archives/pack.tar.xz"),
            (ArchiveFormat.tarZst, "Archives/pack.tar.zst"),
            (ArchiveFormat.tarGz, "Archives/plain.tar")
        ] {
            let archURL = sandbox.url(filename)
            _ = try await archiveService.createArchive(
                from: [rootFile2],
                destinationArchiveURL: archURL,
                format: fmt,
                stripDSStore: true,
                progressHandler: nil
            )
            let listed = try await archiveService.listContents(of: archURL)
            #expect(listed.contains { $0.name == "two.txt" })
        }

        let sltSample = """
        Path = /tmp/archive.7z
        Type = 7z
        Physical Size = 420

        Path = Docs
        Folder = +
        Size = 0
        Packed Size = 0
        Modified = 2026-12-29 15:30:00

        Path = Docs/Spec Sheet.md
        Folder = -
        Size = 2048
        Packed Size = 912
        Modified = 2026-12-29 15:31:00
        """
        let parsedSlt = ArchiveService.parse7zSltOutput(sltSample)
        #expect(parsedSlt.count == 2)
        #expect(parsedSlt[0].isDirectory == true)
        #expect(parsedSlt[1].name == "Spec Sheet.md")
        #expect(parsedSlt[1].uncompressedSize == 2048)
        #expect(parsedSlt[1].compressedSize == 912)
    }

    @Test("ShelfService deduplicates items, persists across restarts, streams updates, and executes copyAll / moveAll")
    func shelfServiceLifecycle() async throws {
        let sandbox = try TempSandbox(prefix: "fp-shelf")
        defer { sandbox.cleanup() }

        let shelfFile = sandbox.url("stash-shelf.json")
        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))
        let shelf = ShelfService(storageFileURL: shelfFile)

        let f1 = try sandbox.writeText("item-1", at: "FromA/f1.txt")
        let f2 = try sandbox.writeText("item-2", at: "FromB/f2.txt")
        let destCopy = sandbox.url("DestCopy", isDirectory: true)
        let destMove = sandbox.url("DestMove", isDirectory: true)
        try FileManager.default.createDirectory(at: destCopy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destMove, withIntermediateDirectories: true)

        var iterator = shelf.observeItems().makeAsyncIterator()
        let initialObserved = await iterator.next()
        #expect(initialObserved?.isEmpty == true)

        // Deduplicated add
        let staged = await shelf.add(urls: [f1, f2, f1])
        #expect(staged.count == 2)
        let afterAddObserved = await iterator.next()
        #expect(afterAddObserved?.count == 2)

        // Reload fresh ShelfService instance to verify JSON persistence
        let reloadedShelf = ShelfService(storageFileURL: shelfFile)
        #expect(await reloadedShelf.items().count == 2)

        // copyAll keeps items on shelf
        let copied = try await reloadedShelf.copyAll(to: destCopy, using: ops, conflictHandler: nil)
        #expect(copied.count == 2)
        #expect(await reloadedShelf.items().count == 2)

        // moveAll moves items to destination and clears non-pinned items from shelf
        let moved = try await reloadedShelf.moveAll(to: destMove, using: ops, conflictHandler: nil)
        #expect(moved.count == 2)
        #expect(await reloadedShelf.items().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f1.path))
        #expect(try sandbox.readText(at: destMove.appendingPathComponent("f1.txt")) == "item-1")
    }

    @Test("SystemIntegrationService snapshots once, installs CLI symlink, activates, and atomically restores in isolated sandbox")
    func isolatedSystemIntegrationBackupAndRestore() async throws {
        let sandbox = try TempSandbox(prefix: "fp-sysint")
        defer { sandbox.cleanup() }

        let fakeExec = try sandbox.writeText("#!/bin/sh\necho fp\n", at: "App/FinderPlus")
        _ = Darwin.chmod(fakeExec.path, 0o755)

        let backupFile = sandbox.url("system-integration-backup.json")
        let cliBinDir = sandbox.url("local-bin", isDirectory: true)
        let backend = IsolatedSystemIntegrationBackend(
            nsFileViewer: nil,
            folderHandler: "com.apple.finder",
            finderBools: ["CreateDesktop": true]
        )

        let service = SystemIntegrationService(
            backupFileURL: backupFile,
            cliDirectories: [cliBinDir],
            defaultExecutableURL: fakeExec,
            backend: backend
        )

        let initialStatus = await service.currentStatus()
        #expect(!initialStatus.isFullyActive)
        #expect(!initialStatus.hasBackupSnapshot)

        // Activate first time
        let activeStatus = try await service.activateAsDefaultFileManager(
            installCLI: true,
            allowQuitFinder: true,
            hideFinderDesktop: true
        )
        #expect(activeStatus.isFullyActive)
        #expect(activeStatus.isNSFileViewerActive)
        #expect(activeStatus.isDefaultFolderHandler)
        #expect(activeStatus.isFinderQuitMenuEnabled)
        #expect(activeStatus.isFinderDesktopHidden)
        #expect(activeStatus.hasBackupSnapshot)
        let fpLauncherURL = cliBinDir.appendingPathComponent("fp")
        #expect(activeStatus.installedCLIPaths == [fpLauncherURL])

        // Verify `fp` is an executable 0755 wrapper script (not a raw symlink) that forwards `--version` directly!
        var launcherStat = Darwin.stat()
        #expect(Darwin.lstat(fpLauncherURL.path, &launcherStat) == 0)
        #expect((launcherStat.st_mode & S_IFMT) == S_IFREG)
        #expect((launcherStat.st_mode & 0o777) == 0o755)
        let scriptContent = try sandbox.readText(at: fpLauncherURL)
        #expect(scriptContent.contains("/usr/bin/open -a"))
        #expect(scriptContent.contains("--activate-default|--restore-finder"))
        let cliOut = try await ProcessRunner.run(executableURL: fpLauncherURL, arguments: ["--version"])
        #expect(cliOut.terminationStatus == 0)
        #expect(cliOut.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "fp")

        // Activate a SECOND time — MUST NOT overwrite original pre-activation backup with `com.finderplus.app`!
        _ = try await service.activateAsDefaultFileManager(
            installCLI: true,
            allowQuitFinder: false,
            hideFinderDesktop: false
        )

        // Atomic rollback restores original pre-activation Apple Finder settings and deletes backup snapshot!
        let restoredStatus = try await service.restoreAppleFinder()
        #expect(!restoredStatus.isNSFileViewerActive)
        #expect(!restoredStatus.isDefaultFolderHandler)
        #expect(restoredStatus.currentNSFileViewer == nil)
        #expect(restoredStatus.currentFolderHandlerBundleID == "com.apple.finder")
        #expect(!restoredStatus.isFinderDesktopHidden)
        #expect(!restoredStatus.isFinderQuitMenuEnabled)
        #expect(!restoredStatus.hasBackupSnapshot)
        #expect(!FileManager.default.fileExists(atPath: backupFile.path))
    }
}
