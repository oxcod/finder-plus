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
        // Restore write bits on any 0o555 test directories before cleanup so `removeItem` removes everything cleanly.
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

    @Test("Factory wires all 6 live services and ExternalAppLauncher detects host tools & quotes shell commands safely")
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

        let safeShell = ExternalAppLauncher.buildSafeShellExecCommand(
            directoryPath: "/tmp/dir with 'quote'",
            commandArgs: ["/opt/homebrew/bin/nvim", "+10", "--", "/tmp/dir with 'quote'/a.swift"]
        )
        #expect(safeShell.contains("cd -- '/tmp/dir with '\\''quote'\\'''"))
    }

    @Test("Create folder, executable shell file (+x 0755), case-only rename, lchmod symlink safety, 0555 dir copy, tags & .DS_Store strip")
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

        // setPermissions (`Darwin.chmod` on regular file + `Darwin.lchmod` on symlink NEVER mutating symlink target!)
        try await ops.setPermissions(0o640, for: upperURL)
        #expect(Darwin.lstat(upperURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o640)

        let symlinkURL = workDir.appendingPathComponent("link-to-readme")
        try await ops.createSymlink(at: symlinkURL, pointingTo: upperURL)
        try await ops.setPermissions(0o700, for: symlinkURL)
        // Target `upperURL` MUST still be `0o640`, untouched by symlink `lchmod`!
        #expect(Darwin.lstat(upperURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o640)

        // Copying a restrictive read-only `0o555` directory containing children must succeed cleanly,
        // AND `undoLastOperation()` must unwind the `0o555` cloned directory and its child file without `EACCES`!
        let roSrc = sandbox.url("ReadOnlySrc", isDirectory: true)
        try sandbox.writeText("locked-child", at: "ReadOnlySrc/inside.txt")
        _ = Darwin.chmod(roSrc.path, mode_t(0o555))
        let roCopyDest = try await ops.createFolder(named: "ReadOnlyDest", in: sandbox.rootURL)
        let copiedRO = try await ops.copyItems(from: [roSrc], to: roCopyDest)
        #expect(try sandbox.readText(at: copiedRO[0].appendingPathComponent("inside.txt")) == "locked-child")
        #expect(Darwin.lstat(copiedRO[0].path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o555)

        let undoneROCopy = try await ops.undoLastOperation()
        #expect(undoneROCopy?.kind == .copy)
        #expect(!FileManager.default.fileExists(atPath: copiedRO[0].path))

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

        let existingOnly = try sandbox.writeText("target-only", at: "Dst/Project/existing.txt")
        let nestedUntouched = try sandbox.writeText("nested-target", at: "Dst/Project/Sub/untouched.txt")
        let dstCollide1 = try sandbox.writeText("old-1", at: "Dst/Project/collide1.txt")
        let dstCollide2 = try sandbox.writeText("old-2", at: "Dst/Project/collide2.txt")
        let dstCollide3 = try sandbox.writeText("old-3", at: "Dst/Project/collide3.txt")

        try sandbox.writeText("from-source", at: "Src/Project/fresh.txt")
        try sandbox.writeText("from-source-sub", at: "Src/Project/Sub/new-sub.txt")
        try sandbox.writeText("new-1", at: "Src/Project/collide1.txt")
        try sandbox.writeText("new-2", at: "Src/Project/collide2.txt")
        try sandbox.writeText("new-3", at: "Src/Project/collide3.txt")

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
        #expect(try sandbox.readText(at: existingOnly) == "target-only")
        #expect(try sandbox.readText(at: nestedUntouched) == "nested-target")
        #expect(try sandbox.readText(at: sandbox.url("Dst/Project/fresh.txt")) == "from-source")
        #expect(try sandbox.readText(at: sandbox.url("Dst/Project/Sub/new-sub.txt")) == "from-source-sub")
        #expect(try sandbox.readText(at: dstCollide1) == "new-1")
        #expect(try sandbox.readText(at: dstCollide2) == "old-2")
        #expect(try sandbox.readText(at: sandbox.url("Dst/Project/collide2 (2).txt")) == "new-2")
        #expect(try sandbox.readText(at: dstCollide3) == "old-3")
    }

    @Test("Merge-First folder move, same-folder copy/cut paste semantics, and self/descendant move guard")
    func mergeFirstFolderMovePasteAndSelfGuard() async throws {
        let sandbox = try TempSandbox(prefix: "fp-merge-move")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        let keepPNG = try sandbox.writeText("keep-target", at: "Dst/Assets/keep.png")
        let dstLogo = try sandbox.writeText("dst-logo", at: "Dst/Assets/logo.png")
        let srcIcon = try sandbox.writeText("src-icon", at: "Src/Assets/icon.png")
        let srcLogo = try sandbox.writeText("src-logo", at: "Src/Assets/logo.png")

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

        let noteURL = try sandbox.writeText("memo", at: "PasteDir/note.txt")
        let pasteDir = sandbox.url("PasteDir", isDirectory: true)

        let cutNoop = try await ops.executePaste(.cut([noteURL]), into: pasteDir)
        #expect(cutNoop == [noteURL])
        #expect(try sandbox.readText(at: noteURL) == "memo")

        let copy1 = try await ops.executePaste(.copy([noteURL]), into: pasteDir)
        #expect(copy1.first?.lastPathComponent == "note copy.txt")
        let copy2 = try await ops.executePaste(.copy([noteURL]), into: pasteDir)
        #expect(copy2.first?.lastPathComponent == "note (2).txt")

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

        let crcFile = try sandbox.writeText("123456789", at: "crc.txt")
        let crcRes = try await ops.computeChecksum(for: crcFile, algorithm: .crc32)
        #expect(crcRes.hexDigest == "cbf43926")
        #expect(crcRes.byteCount == 9)

        let abcFile = try sandbox.writeText("abc", at: "abc.txt")
        let sha256Res = try await ops.computeChecksum(for: abcFile, algorithm: .sha256)
        #expect(sha256Res.hexDigest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let md5Res = try await ops.computeChecksum(for: abcFile, algorithm: .md5)
        #expect(md5Res.hexDigest == "900150983cd24fb0d6963f7d28e17f72")

        let sha1Res = try await ops.computeChecksum(for: abcFile, algorithm: .sha1)
        #expect(sha1Res.hexDigest == "a9993e364706816aba3e25717850c26c9cd0d89d")

        let largeData = Data(repeating: 0x41, count: 650_000)
        let largeURL = sandbox.url("large.bin")
        try largeData.write(to: largeURL)
        let largeSHA512 = try await ops.computeChecksum(for: largeURL, algorithm: .sha512)
        #expect(largeSHA512.byteCount == 650_000)
        #expect(largeSHA512.hexDigest.count == 128)
    }

    @Test("Footprints Undo reverses create, rename, copy, duplicate, move, and trash cleanly")
    func footprintsUndoLifecycle() async throws {
        let sandbox = try TempSandbox(prefix: "fp-undo")
        defer { sandbox.cleanup() }

        let journalURL = sandbox.url("footprints.json")
        let ops = MergeFirstFileOperationsService(historyFileURL: journalURL)

        let dirA = try await ops.createFolder(named: "DirA", in: sandbox.rootURL)
        let dirB = try await ops.createFolder(named: "DirB", in: sandbox.rootURL)

        let mdTemplate = try #require(NewFileTemplate.builtInTemplates.first { $0.id == "md" })
        // Keep exact initial template content on `createdFile` so unmodified-file check passes when undoing `createFile`!
        let createdFile = try await ops.createFile(named: "draft.md", template: mdTemplate, in: dirA)

        // 1. Rename `draft.md` -> `final.md`
        let renamedFile = try await ops.renameItem(at: createdFile, to: "final.md")
        #expect(FileManager.default.fileExists(atPath: renamedFile.path))

        // 2. Copy `final.md` into `DirB`
        let copiedURLs = try await ops.copyItems(from: [renamedFile], to: dirB)
        #expect(FileManager.default.fileExists(atPath: copiedURLs[0].path))

        // 3. Duplicate `final.md` in `DirA`
        let dupURLs = try await ops.duplicateItems(at: [renamedFile])
        #expect(FileManager.default.fileExists(atPath: dupURLs[0].path))

        // 4. Move `final.md` from `DirA` to `DirB` -> disambiguated `final (2).md`
        let movedURLs = try await ops.moveItems(from: [renamedFile], to: dirB)
        #expect(movedURLs[0].lastPathComponent == "final (2).md")
        #expect(!FileManager.default.fileExists(atPath: renamedFile.path))

        let reloadedOps = MergeFirstFileOperationsService(historyFileURL: journalURL)
        let history = await reloadedOps.operationHistory()
        #expect(history.count == 7)

        let undoneMove = try await reloadedOps.undoLastOperation()
        #expect(undoneMove?.kind == .move)
        #expect(FileManager.default.fileExists(atPath: renamedFile.path))
        #expect(!FileManager.default.fileExists(atPath: movedURLs[0].path))

        let undoneDup = try await reloadedOps.undoLastOperation()
        #expect(undoneDup?.kind == .duplicate)
        #expect(!FileManager.default.fileExists(atPath: dupURLs[0].path))

        let undoneCopy = try await reloadedOps.undoLastOperation()
        #expect(undoneCopy?.kind == .copy)
        #expect(!FileManager.default.fileExists(atPath: copiedURLs[0].path))

        let undoneRename = try await reloadedOps.undoLastOperation()
        #expect(undoneRename?.kind == .rename)
        #expect(FileManager.default.fileExists(atPath: createdFile.path))

        let undoneCreateFile = try await reloadedOps.undoLastOperation()
        #expect(undoneCreateFile?.kind == .createFile)
        #expect(!FileManager.default.fileExists(atPath: createdFile.path))

        // Merged Copy & Merged Move Undo MUST preserve pre-existing target files!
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
        let undoneMergedMove = try await reloadedOps.undoLastOperation()
        #expect(undoneMergedMove?.kind == .move)
        #expect(try sandbox.readText(at: moveSrcLeaf) == "MOVED-LEAF")
        #expect(try sandbox.readText(at: preExistingTarget) == "NEVER-DELETE-ME")

        // Trash + immediate Undo Trash restores file cleanly leaving zero Trash residue
        let trashCandidate = try sandbox.writeText("restore-from-trash", at: "DirA/ephemeral-\(UUID().uuidString).txt")
        let trashRecords = try await reloadedOps.trashItems(at: [trashCandidate])
        #expect(trashRecords.count == 1)
        #expect(!FileManager.default.fileExists(atPath: trashCandidate.path))

        let undoneTrash = try await reloadedOps.undoLastOperation()
        #expect(undoneTrash?.kind == .trash)
        #expect(try sandbox.readText(at: trashCandidate) == "restore-from-trash")
    }

    @Test("Undo data-loss protection: preserves user-added files in created/copied folders, refuses modified file deletion, and restores .replace backups")
    func undoDataLossProtectionAndJournaledReplace() async throws {
        let sandbox = try TempSandbox(prefix: "fp-undo-safety")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // 1. User adds a file inside a newly created folder -> Undo MUST NOT delete user's file (`ENOTEMPTY` on `rmdir`)!
        let createdFolder = try await ops.createFolder(named: "NewProject", in: sandbox.rootURL)
        #expect(FileManager.default.fileExists(atPath: createdFolder.path))
        let userAddedInCreated = try sandbox.writeText("MY-WORK", at: "NewProject/user_work.swift")
        let undoneFolder = try await ops.undoLastOperation()
        #expect(undoneFolder?.kind == .createFolder)
        #expect(try sandbox.readText(at: userAddedInCreated) == "MY-WORK")

        // 2. User adds a file inside a copied folder -> Undo unlinks ONLY copied artifacts and preserves user's added file!
        try sandbox.writeText("template-a", at: "TemplateSrc/Pack/a.txt")
        let copyDstRoot = try await ops.createFolder(named: "CopyDst", in: sandbox.rootURL)
        _ = try await ops.copyItems(from: [sandbox.url("TemplateSrc/Pack", isDirectory: true)], to: copyDstRoot)
        let userAddedInCopied = try sandbox.writeText("USER-ADDED", at: "CopyDst/Pack/my_notes.md")

        let undoneCopiedFolder = try await ops.undoLastOperation()
        #expect(undoneCopiedFolder?.kind == .copy)
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("CopyDst/Pack/a.txt").path))
        #expect(try sandbox.readText(at: userAddedInCopied) == "USER-ADDED")

        // 3. User modifies a newly created file -> Undo MUST refuse destructive deletion and preserve user edits!
        let txtTemplate = try #require(NewFileTemplate.builtInTemplates.first { $0.id == "txt" })
        let editedFile = try await ops.createFile(named: "important.txt", template: txtTemplate, in: sandbox.rootURL)
        try Data("User wrote 500 lines of new code here!".utf8).write(to: editedFile)

        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.undoLastOperation()
        }
        #expect(try sandbox.readText(at: editedFile) == "User wrote 500 lines of new code here!")

        // 4. Replacement-only `.replace` Copy & `.replace` Move are journaled and restore displaced originals on Undo!
        let replaceOps = MergeFirstFileOperationsService(historyFileURL: sandbox.url("replace-footprints.json"))
        let targetConfig = try sandbox.writeText("ORIGINAL-PRODUCTION-CONFIG", at: "Live/config.json")
        let incomingCopyConfig = try sandbox.writeText("NEW-COPY-CONFIG", at: "IncomingCopy/config.json")

        _ = try await replaceOps.copyItems(
            from: [incomingCopyConfig],
            to: sandbox.url("Live", isDirectory: true),
            conflictHandler: { _ in ConflictDecision(resolution: .replace) },
            progressHandler: nil
        )
        #expect(try sandbox.readText(at: targetConfig) == "NEW-COPY-CONFIG")

        let undoneReplaceCopy = try await replaceOps.undoLastOperation()
        #expect(undoneReplaceCopy?.kind == .copy)
        #expect(try sandbox.readText(at: targetConfig) == "ORIGINAL-PRODUCTION-CONFIG")

        // Now test `.replace` Move -> Undo restores BOTH moved source AND displaced destination original!
        let incomingMoveConfig = try sandbox.writeText("MOVED-OVERWRITE-CONFIG", at: "IncomingMove/config.json")
        _ = try await replaceOps.moveItems(
            from: [incomingMoveConfig],
            to: sandbox.url("Live", isDirectory: true),
            conflictHandler: { _ in ConflictDecision(resolution: .replace) },
            progressHandler: nil
        )
        #expect(!FileManager.default.fileExists(atPath: incomingMoveConfig.path))
        #expect(try sandbox.readText(at: targetConfig) == "MOVED-OVERWRITE-CONFIG")

        let undoneReplaceMove = try await replaceOps.undoLastOperation()
        #expect(undoneReplaceMove?.kind == .move)
        #expect(try sandbox.readText(at: incomingMoveConfig) == "MOVED-OVERWRITE-CONFIG")
        #expect(try sandbox.readText(at: targetConfig) == "ORIGINAL-PRODUCTION-CONFIG")

        // 5. Intra-batch `.replace` (two same-named sources into initially empty destination) deduplicates `createdManifest`
        // so Undo removes the final file without inode mismatch and restores intra-batch moved originals!
        let intraSrc1 = try sandbox.writeText("FIRST-IN-BATCH", at: "IntraCopy1/same.txt")
        let intraSrc2 = try sandbox.writeText("SECOND-IN-BATCH", at: "IntraCopy2/same.txt")
        let intraEmptyDst = try await replaceOps.createFolder(named: "IntraEmptyDst", in: sandbox.rootURL)

        _ = try await replaceOps.copyItems(
            from: [intraSrc1, intraSrc2],
            to: intraEmptyDst,
            conflictHandler: { _ in ConflictDecision(resolution: .replace) },
            progressHandler: nil
        )
        let intraDstFile = intraEmptyDst.appendingPathComponent("same.txt")
        #expect(try sandbox.readText(at: intraDstFile) == "SECOND-IN-BATCH")

        let undoneIntraCopy = try await replaceOps.undoLastOperation()
        #expect(undoneIntraCopy?.kind == .copy)
        #expect(!FileManager.default.fileExists(atPath: intraDstFile.path))

        // 5b. Pre-existing folder merged in item #1 then `.replace`d in item #2 of the SAME batch:
        // Undo MUST restore the pre-existing folder to its exact pre-batch state (preserving `pre_existing.txt`
        // and removing both `merged_from_1.txt` and `from_2.txt`)!
        let preBatchPrecious = try sandbox.writeText("PRECIOUS-PRE-BATCH", at: "BatchMergeReplaceDst/Shared/pre_existing.txt")
        try sandbox.writeText("MERGED-FROM-1", at: "BatchMR1/Shared/merged_from_1.txt")
        try sandbox.writeText("REPLACED-FROM-2", at: "BatchMR2/Shared/from_2.txt")

        final class StepCounter: @unchecked Sendable {
            var count = 0
        }
        let stepCounter = StepCounter()
        _ = try await replaceOps.copyItems(
            from: [
                sandbox.url("BatchMR1/Shared", isDirectory: true),
                sandbox.url("BatchMR2/Shared", isDirectory: true)
            ],
            to: sandbox.url("BatchMergeReplaceDst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    stepCounter.count += 1
                    // Item #1 merges into pre-existing `Shared`; Item #2 replaces `Shared`!
                    return ConflictDecision(resolution: stepCounter.count == 1 ? .merge : .replace)
                }
                return ConflictDecision(resolution: .keepBoth)
            },
            progressHandler: nil
        )
        #expect(!FileManager.default.fileExists(atPath: preBatchPrecious.path))
        #expect(try sandbox.readText(at: sandbox.url("BatchMergeReplaceDst/Shared/from_2.txt")) == "REPLACED-FROM-2")

        let undoneMergeThenReplace = try await replaceOps.undoLastOperation()
        #expect(undoneMergeThenReplace?.kind == .copy)
        #expect(try sandbox.readText(at: preBatchPrecious) == "PRECIOUS-PRE-BATCH")
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("BatchMergeReplaceDst/Shared/merged_from_1.txt").path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("BatchMergeReplaceDst/Shared/from_2.txt").path))

        // 5c. Intra-batch MOVE merge into pre-existing folder (with restrictive intermediate subfolder) followed by `.replace`:
        // Undo MUST restore BOTH the moved child from item #1 AND the pre-existing destination folder AND item #2's moved folder!
        let preMoveDstFile = try sandbox.writeText("PRE-MOVE-DST", at: "MoveMRDst/Shared/Sub/pre.txt")
        let moveItem1File = try sandbox.writeText("MOVED-CHILD-1", at: "MoveMR1/Shared/Sub/moved1.txt")
        let moveItem2File = try sandbox.writeText("MOVED-REPLACE-2", at: "MoveMR2/Shared/replaced2.txt")
        let moveStep = StepCounter()
        _ = try await replaceOps.moveItems(
            from: [
                sandbox.url("MoveMR1/Shared", isDirectory: true),
                sandbox.url("MoveMR2/Shared", isDirectory: true)
            ],
            to: sandbox.url("MoveMRDst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    // Item #1 merges `Shared` + `Shared/Sub` (2 dir conflicts), then locking `Sub` to 0o555 before Item #2 replaces `Shared`!
                    moveStep.count += 1
                    if moveStep.count <= 2 {
                        return ConflictDecision(resolution: .merge)
                    }
                    _ = Darwin.chmod(sandbox.url("MoveMRDst/Shared/Sub").path, mode_t(0o555))
                    return ConflictDecision(resolution: .replace)
                }
                return ConflictDecision(resolution: .keepBoth)
            },
            progressHandler: nil
        )
        #expect(try sandbox.readText(at: sandbox.url("MoveMRDst/Shared/replaced2.txt")) == "MOVED-REPLACE-2")

        let undoneMoveMergeReplace = try await replaceOps.undoLastOperation()
        #expect(undoneMoveMergeReplace?.kind == .move)
        #expect(try sandbox.readText(at: preMoveDstFile) == "PRE-MOVE-DST")
        #expect(try sandbox.readText(at: moveItem1File) == "MOVED-CHILD-1")
        #expect(try sandbox.readText(at: moveItem2File) == "MOVED-REPLACE-2")
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("MoveMRDst/Shared/Sub/moved1.txt").path))

        // 6. Choosing `.skip` when destination disappears while conflict prompt is open MUST still honor `.skip`!
        let skipSrc = try sandbox.writeText("DO-NOT-MOVE-ME", at: "SkipRaceSrc/race.txt")
        let skipDst = try sandbox.writeText("EPHEMERAL-DST", at: "SkipRaceDst/race.txt")
        let skipResults = try await replaceOps.moveItems(
            from: [skipSrc],
            to: sandbox.url("SkipRaceDst", isDirectory: true),
            conflictHandler: { _ in
                // Simulate external process deleting conflicting destination while dialog is open
                try? FileManager.default.removeItem(at: skipDst)
                return ConflictDecision(resolution: .skip)
            },
            progressHandler: nil
        )
        #expect(skipResults.isEmpty)
        #expect(try sandbox.readText(at: skipSrc) == "DO-NOT-MOVE-ME")
        #expect(!FileManager.default.fileExists(atPath: skipDst.path))
    }

    @Test("Journaled .replace hardens Phase-B sibling staging & rollback journal guarantee, intermediate symlink stop, and 0o555 rescued subtree permissions")
    func journaledReplaceSiblingStagingSymlinkStopAndRescuedPermissions() async throws {
        let sandbox = try TempSandbox(prefix: "fp-replace-hardening")
        defer { sandbox.cleanup() }

        final class CounterBox: @unchecked Sendable {
            var value = 0
        }

        // 1a. Phase-B same-volume sibling staging + clean Phase-C failure rollback (UndoBackups never created before Phase C succeeds!)
        let rollbackJournalURL = sandbox.url("Journals1/footprints.json")
        let rollbackOps = MergeFirstFileOperationsService(historyFileURL: rollbackJournalURL)
        let rbPreFile = try sandbox.writeText("RB-PRE", at: "RB1Dst/Shared/pre.txt")
        let rbMoved1 = try sandbox.writeText("RB-MOVED-1", at: "RB1Src1/Shared/Sub/moved1.txt")
        let rbFailingSrc2Dir = sandbox.url("RB1Src2/Shared", isDirectory: true)
        try sandbox.writeText("RB-FAIL-2", at: "RB1Src2/Shared/fail2.txt")

        let rbStep1 = CounterBox()
        await #expect(throws: FinderPlusError.self) {
            _ = try await rollbackOps.moveItems(
                from: [sandbox.url("RB1Src1/Shared", isDirectory: true), rbFailingSrc2Dir],
                to: sandbox.url("RB1Dst", isDirectory: true),
                conflictHandler: { conflict in
                    if conflict.isDirectoryConflict {
                        rbStep1.value += 1
                        if rbStep1.value == 1 {
                            return ConflictDecision(resolution: .merge)
                        }
                        // Lock `RB1Src2/Shared` to `0o555` right before `.replace` so Phase C cross-parent move fails with EACCES!
                        _ = Darwin.chmod(rbFailingSrc2Dir.path, mode_t(0o555))
                        return ConflictDecision(resolution: .replace)
                    }
                    return ConflictDecision(resolution: .keepBoth)
                },
                progressHandler: nil
            )
        }
        _ = Darwin.chmod(rbFailingSrc2Dir.path, mode_t(0o755))

        // Phase B staged in sibling directory, NOT `UndoBackups`, and rolled back cleanly on Phase C failure:
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("Journals1/UndoBackups").path))
        let rb1DstSiblings = try FileManager.default.contentsOfDirectory(atPath: sandbox.url("RB1Dst").path)
        #expect(!rb1DstSiblings.contains { $0.hasPrefix(".fp-replace-") })
        #expect(try sandbox.readText(at: rbPreFile) == "RB-PRE")
        #expect(try sandbox.readText(at: sandbox.url("RB1Dst/Shared/Sub/moved1.txt")) == "RB-MOVED-1")

        let undoneNormalRollback = try await rollbackOps.undoLastOperation()
        #expect(undoneNormalRollback?.kind == .move)
        #expect(try sandbox.readText(at: rbMoved1) == "RB-MOVED-1")
        #expect(try sandbox.readText(at: rbPreFile) == "RB-PRE")

        // 1b. Rollback child-move failure guarantee: if moving `r.stageURL -> r.stagedChildURL` fails during rollback,
        // `ReplacedItemBackupEntry(destinationURL: r.origSrc, backupURL: r.stageURL)` is recorded and `r.origSrc` is removed
        // from `movedPairs` & `movedDestinationInodes` so Undo restores `r.origSrc` directly from `r.stageURL`!
        let faultJournalURL = sandbox.url("Journals2/footprints.json")
        var faultOps = MergeFirstFileOperationsService(historyFileURL: faultJournalURL)
        faultOps.rollbackChildMoveHook = { stageURL, _ in
            #expect(stageURL.lastPathComponent.hasPrefix(".fp-replace-child-stage-"))
            throw FinderPlusError.ioFailure("Injected rollback move failure")
        }

        let faultPreFile = try sandbox.writeText("FAULT-PRE", at: "RB2Dst/Shared/pre.txt")
        let faultMoved1 = try sandbox.writeText("FAULT-MOVED-1", at: "RB2Src1/Shared/Sub/moved1.txt")
        let faultFailingSrc2Dir = sandbox.url("RB2Src2/Shared", isDirectory: true)
        try sandbox.writeText("FAULT-FAIL-2", at: "RB2Src2/Shared/fail2.txt")

        let rbStep2 = CounterBox()
        await #expect(throws: FinderPlusError.self) {
            _ = try await faultOps.moveItems(
                from: [sandbox.url("RB2Src1/Shared", isDirectory: true), faultFailingSrc2Dir],
                to: sandbox.url("RB2Dst", isDirectory: true),
                conflictHandler: { conflict in
                    if conflict.isDirectoryConflict {
                        rbStep2.value += 1
                        if rbStep2.value == 1 {
                            return ConflictDecision(resolution: .merge)
                        }
                        _ = Darwin.chmod(faultFailingSrc2Dir.path, mode_t(0o555))
                        return ConflictDecision(resolution: .replace)
                    }
                    return ConflictDecision(resolution: .keepBoth)
                },
                progressHandler: nil
            )
        }
        _ = Darwin.chmod(faultFailingSrc2Dir.path, mode_t(0o755))

        #expect(!FileManager.default.fileExists(atPath: sandbox.url("Journals2/UndoBackups").path))
        let rb2SiblingsDuringFault = try FileManager.default.contentsOfDirectory(atPath: sandbox.url("RB2Dst").path)
        #expect(rb2SiblingsDuringFault.contains { $0.hasPrefix(".fp-replace-child-stage-") })
        #expect(try sandbox.readText(at: faultPreFile) == "FAULT-PRE")

        let undoneFaultRollback = try await faultOps.undoLastOperation()
        #expect(undoneFaultRollback?.kind == .move)
        #expect(try sandbox.readText(at: faultMoved1) == "FAULT-MOVED-1")
        #expect(try sandbox.readText(at: faultPreFile) == "FAULT-PRE")
        let rb2SiblingsAfterUndo = try FileManager.default.contentsOfDirectory(atPath: sandbox.url("RB2Dst").path)
        #expect(!rb2SiblingsAfterUndo.contains { $0.hasPrefix(".fp-replace-child-stage-") })

        // 2. Intermediate symlink & non-directory ancestor stop: NEVER `lstat`, `chmod`, rescue-move, or unlink
        // through an intermediate symlink inside `stageBackupURL` pointing outside `stageBackupURL`!
        let symOps = MergeFirstFileOperationsService(historyFileURL: sandbox.url("Journals3/footprints.json"))
        let outsideMoveVault = sandbox.url("OutsideMoveVault", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideMoveVault, withIntermediateDirectories: true)
        try sandbox.writeText("SYM-PRE", at: "SymMoveDst/Shared/pre.txt")
        try sandbox.writeText("MOVED-INTO-VAULT", at: "SymMove1/Shared/Sub/Deep/moved_secret.txt")
        try sandbox.writeText("SYM-REPLACED-2", at: "SymMove2/Shared/replaced.txt")

        let symMoveStep = CounterBox()
        _ = try await symOps.moveItems(
            from: [
                sandbox.url("SymMove1/Shared", isDirectory: true),
                sandbox.url("SymMove2/Shared", isDirectory: true)
            ],
            to: sandbox.url("SymMoveDst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    symMoveStep.value += 1
                    if symMoveStep.value == 1 {
                        return ConflictDecision(resolution: .merge)
                    }
                    // Simulate external process relocating `Sub/Deep` (same inode!) to `OutsideMoveVault/Deep` (`0o555`)
                    // and replacing intermediate `SymMoveDst/Shared/Sub` with a symlink to `OutsideMoveVault`!
                    let displacedDeep = sandbox.url("SymMoveDst/Shared/Sub/Deep", isDirectory: true)
                    let vaultDeep = outsideMoveVault.appendingPathComponent("Deep", isDirectory: true)
                    try? FileManager.default.moveItem(at: displacedDeep, to: vaultDeep)
                    _ = Darwin.chmod(vaultDeep.path, mode_t(0o555))
                    try? FileManager.default.removeItem(at: sandbox.url("SymMoveDst/Shared/Sub"))
                    try? FileManager.default.createSymbolicLink(
                        at: sandbox.url("SymMoveDst/Shared/Sub"),
                        withDestinationURL: outsideMoveVault
                    )
                    return ConflictDecision(resolution: .replace)
                }
                return ConflictDecision(resolution: .keepBoth)
            },
            progressHandler: nil
        )

        var st = Darwin.stat()
        let vaultMoveDeep = outsideMoveVault.appendingPathComponent("Deep", isDirectory: true)
        #expect(Darwin.lstat(vaultMoveDeep.path, &st) == 0)
        // `OutsideMoveVault/Deep` MUST still be `0o555` (never relaxed via intermediate symlink!) and its file untouched!
        #expect((st.st_mode & 0o777) == 0o555)
        #expect(try sandbox.readText(at: vaultMoveDeep.appendingPathComponent("moved_secret.txt")) == "MOVED-INTO-VAULT")

        // Also test intermediate symlink & intermediate non-directory stop for `copyItems` (`descendantCreatedEntries`):
        let outsideCopyVault = sandbox.url("OutsideCopyVault", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideCopyVault, withIntermediateDirectories: true)
        try sandbox.writeText("COPY-SYM-PRE", at: "SymCopyDst/Shared/pre.txt")
        try sandbox.writeText("COPIED-SECRET", at: "SymCopy1/Shared/Sub/Deep/copied_secret.txt")
        try sandbox.writeText("NONDIR-LEAF", at: "SymCopy1/Shared/FileAncestor/Deep/leaf.txt")
        try sandbox.writeText("COPY-REPLACED-2", at: "SymCopy2/Shared/replaced.txt")

        let symCopyStep = CounterBox()
        _ = try await symOps.copyItems(
            from: [
                sandbox.url("SymCopy1/Shared", isDirectory: true),
                sandbox.url("SymCopy2/Shared", isDirectory: true)
            ],
            to: sandbox.url("SymCopyDst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    symCopyStep.value += 1
                    if symCopyStep.value == 1 {
                        return ConflictDecision(resolution: .merge)
                    }
                    // Replace `Sub` with symlink to `OutsideCopyVault` (moving `Deep` with same inode & mode `0o555`)
                    // AND replace `FileAncestor` with a regular file (non-directory)!
                    let copiedDeep = sandbox.url("SymCopyDst/Shared/Sub/Deep", isDirectory: true)
                    let vaultCopyDeep = outsideCopyVault.appendingPathComponent("Deep", isDirectory: true)
                    try? FileManager.default.moveItem(at: copiedDeep, to: vaultCopyDeep)
                    _ = Darwin.chmod(vaultCopyDeep.path, mode_t(0o555))
                    try? FileManager.default.removeItem(at: sandbox.url("SymCopyDst/Shared/Sub"))
                    try? FileManager.default.createSymbolicLink(
                        at: sandbox.url("SymCopyDst/Shared/Sub"),
                        withDestinationURL: outsideCopyVault
                    )
                    try? FileManager.default.removeItem(at: sandbox.url("SymCopyDst/Shared/FileAncestor"))
                    try? Data("plain-file".utf8).write(to: sandbox.url("SymCopyDst/Shared/FileAncestor"))
                    return ConflictDecision(resolution: .replace)
                }
                return ConflictDecision(resolution: .keepBoth)
            },
            progressHandler: nil
        )

        let vaultCopyDeep = outsideCopyVault.appendingPathComponent("Deep", isDirectory: true)
        #expect(Darwin.lstat(vaultCopyDeep.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o555)
        #expect(try sandbox.readText(at: vaultCopyDeep.appendingPathComponent("copied_secret.txt")) == "COPIED-SECRET")

        // 3. Preserve original restrictive permissions (`0o555`) on rescued directory subtrees:
        // Item #1 moves `RescuedDir` (containing `NestedLocked/inner1.txt`) into `PermDst/Shared`;
        // Item #2 merges `deeper2.txt` into `PermDst/Shared/RescuedDir/NestedLocked`;
        // Before Item #3 replaces `PermDst/Shared`, BOTH `RescuedDir` and `RescuedDir/NestedLocked` are `0o555`
        // (requiring Phase A to relax both, Phase B & D to remap `restoredModes`, and Undo to restore `0o555` intact!).
        let permJournalURL = sandbox.url("Journals4/footprints.json")
        let permOps = MergeFirstFileOperationsService(historyFileURL: permJournalURL)
        let permPreFile = try sandbox.writeText("PERM-PRE", at: "PermDst/Shared/pre.txt")
        let permOrigInner1 = try sandbox.writeText("INNER-1", at: "PermSrc1/Shared/RescuedDir/NestedLocked/inner1.txt")
        let permOrigDeeper2 = try sandbox.writeText("DEEPER-2", at: "PermSrc2/Shared/RescuedDir/NestedLocked/deeper2.txt")
        let permOrigReplace3 = try sandbox.writeText("REPLACE-3", at: "PermSrc3/Shared/final3.txt")

        let permStep = CounterBox()
        _ = try await permOps.moveItems(
            from: [
                sandbox.url("PermSrc1/Shared", isDirectory: true),
                sandbox.url("PermSrc2/Shared", isDirectory: true),
                sandbox.url("PermSrc3/Shared", isDirectory: true)
            ],
            to: sandbox.url("PermDst", isDirectory: true),
            conflictHandler: { conflict in
                if conflict.isDirectoryConflict {
                    permStep.value += 1
                    // Item #1 merges `Shared` (1); Item #2 merges `Shared`, `RescuedDir`, `NestedLocked` (2, 3, 4); Item #3 replaces `Shared` (5).
                    if permStep.value <= 4 {
                        return ConflictDecision(resolution: .merge)
                    }
                    _ = Darwin.chmod(sandbox.url("PermDst/Shared/RescuedDir/NestedLocked").path, mode_t(0o555))
                    _ = Darwin.chmod(sandbox.url("PermDst/Shared/RescuedDir").path, mode_t(0o555))
                    return ConflictDecision(resolution: .replace)
                }
                return ConflictDecision(resolution: .keepBoth)
            },
            progressHandler: nil
        )

        #expect(try sandbox.readText(at: sandbox.url("PermDst/Shared/final3.txt")) == "REPLACE-3")

        // Verify the relocated backup inside `UndoBackups/<opID>/*-RescuedDir` ALREADY had `0o555` restored before Undo:
        let undoBackupsRoot = sandbox.url("Journals4/UndoBackups", isDirectory: true)
        let opDirs = try FileManager.default.contentsOfDirectory(at: undoBackupsRoot, includingPropertiesForKeys: nil)
        #expect(opDirs.count == 1)
        let backupEntries = try FileManager.default.contentsOfDirectory(at: opDirs[0], includingPropertiesForKeys: nil)
        let rescuedDirBackup = try #require(backupEntries.first { $0.lastPathComponent.hasSuffix("-RescuedDir") })
        #expect(Darwin.lstat(rescuedDirBackup.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o555)
        #expect(Darwin.lstat(rescuedDirBackup.appendingPathComponent("NestedLocked").path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o555)

        // Now Undo and verify `PermSrc1/Shared/RescuedDir` AND `NestedLocked` are restored with exact `0o555` permissions!
        let undonePermReplace = try await permOps.undoLastOperation()
        #expect(undonePermReplace?.kind == .move)
        #expect(try sandbox.readText(at: permPreFile) == "PERM-PRE")
        #expect(try sandbox.readText(at: permOrigInner1) == "INNER-1")
        #expect(try sandbox.readText(at: permOrigDeeper2) == "DEEPER-2")
        #expect(try sandbox.readText(at: permOrigReplace3) == "REPLACE-3")
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("PermSrc1/Shared/RescuedDir/NestedLocked/deeper2.txt").path))

        let restoredRescuedDir = sandbox.url("PermSrc1/Shared/RescuedDir", isDirectory: true)
        let restoredNestedLocked = sandbox.url("PermSrc1/Shared/RescuedDir/NestedLocked", isDirectory: true)
        #expect(Darwin.lstat(restoredRescuedDir.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o555)
        #expect(Darwin.lstat(restoredNestedLocked.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o555)
    }

    @Test("BatchRenameService executes cycle-safe chain shift (a->b, b->c), swap (x<->y), sibling collision detection & undo")
    func cycleSafeBatchRenameAndUndo() async throws {
        let sandbox = try TempSandbox(prefix: "fp-batch-rename")
        defer { sandbox.cleanup() }

        let journal = FootprintsJournal(fileURL: sandbox.url("footprints.json"))
        let batchRename = BatchRenameService(journal: journal)
        let fileOps = MergeFirstFileOperationsService(journal: journal)

        let aURL = try sandbox.writeText("CONTENT-A", at: "Chain/a.txt")
        let bURL = try sandbox.writeText("CONTENT-B", at: "Chain/b.txt")
        let unselectedURL = try sandbox.writeText("UNSELECTED", at: "Chain/taken.txt")

        let collidingPreviews = await batchRename.previewRename(
            items: [FileItem(url: aURL)],
            rules: [.findReplace(find: "a", replace: "taken", scope: .stemOnly)]
        )
        #expect(collidingPreviews[0].hasConflict == true)
        #expect(FileManager.default.fileExists(atPath: unselectedURL.path))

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

        let undoneChain = try await fileOps.undoLastOperation()
        #expect(undoneChain?.kind == .batchRename)
        #expect(try sandbox.readText(at: aURL) == "CONTENT-A")
        #expect(try sandbox.readText(at: bURL) == "CONTENT-B")

        let xURL = try sandbox.writeText("PAYLOAD-X", at: "Swap/x.txt")
        let yURL = try sandbox.writeText("PAYLOAD-Y", at: "Swap/y.txt")
        let swapPreviews = [
            BatchRenamePreviewItem(sourceURL: xURL, originalName: "x.txt", proposedName: "y.txt", proposedURL: yURL),
            BatchRenamePreviewItem(sourceURL: yURL, originalName: "y.txt", proposedName: "x.txt", proposedURL: xURL)
        ]
        _ = try await batchRename.applyRename(previewItems: swapPreviews)
        #expect(try sandbox.readText(at: xURL) == "PAYLOAD-Y")
        #expect(try sandbox.readText(at: yURL) == "PAYLOAD-X")

        _ = try await fileOps.undoLastOperation()
        #expect(try sandbox.readText(at: xURL) == "PAYLOAD-X")
        #expect(try sandbox.readText(at: yURL) == "PAYLOAD-Y")
    }

    @Test("ArchiveService handles multi-parent recursive dirs, -dash.txt option safety, atomic failure preservation, and zip-slip guards")
    func archiveCreateListExtractAndHardening() async throws {
        let sandbox = try TempSandbox(prefix: "fp-archive")
        defer { sandbox.cleanup() }

        let archiveService = ArchiveService()

        let pkgDir = sandbox.url("Src/Bundle", isDirectory: true)
        try sandbox.writeText("alpha", at: "Src/Bundle/alpha.txt")
        try sandbox.writeText("beta", at: "Src/Bundle/Sub/beta with spaces.txt")
        try sandbox.writeText("ds-junk", at: "Src/Bundle/.DS_Store")
        try sandbox.writeText("ds-sub-junk", at: "Src/Bundle/Sub/.DS_Store")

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

        let extracted2 = try await archiveService.extractArchive(at: zipURL, to: extractRoot)
        #expect(extracted2.lastPathComponent == "Bundle (2)")

        // Multi-parent directory archiving (`COPYFILE_RECURSIVE` must preserve all nested children from both parents!)
        let parentADir = sandbox.url("ParentA/ServiceA", isDirectory: true)
        let parentBDir = sandbox.url("ParentB/ServiceB", isDirectory: true)
        try sandbox.writeText("deep-a", at: "ParentA/ServiceA/Nested/a.swift")
        try sandbox.writeText("deep-b", at: "ParentB/ServiceB/Nested/b.swift")

        let multiParentZip = sandbox.url("Archives/multi-parent.zip")
        _ = try await archiveService.createArchive(
            from: [parentADir, parentBDir],
            destinationArchiveURL: multiParentZip,
            format: .zip,
            stripDSStore: true,
            progressHandler: nil
        )
        let mpEntries = try await archiveService.listContents(of: multiParentZip)
        #expect(mpEntries.contains { $0.path == "ServiceA/Nested/a.swift" })
        #expect(mpEntries.contains { $0.path == "ServiceB/Nested/b.swift" })

        // Option-injection safety: archiving `-dash.txt` in `.zip` and `.tar.gz`
        let dashFile = try sandbox.writeText("dash-payload", at: "DashDir/-dash.txt")
        let dashZip = sandbox.url("Archives/dash.zip")
        _ = try await archiveService.createArchive(
            from: [dashFile],
            destinationArchiveURL: dashZip,
            format: .zip,
            stripDSStore: true,
            progressHandler: nil
        )
        let dashZipEntries = try await archiveService.listContents(of: dashZip)
        #expect(dashZipEntries.map(\.name) == ["-dash.txt"])

        let dashTarGz = sandbox.url("Archives/dash.tar.gz")
        _ = try await archiveService.createArchive(
            from: [dashFile],
            destinationArchiveURL: dashTarGz,
            format: .tarGz,
            stripDSStore: true,
            progressHandler: nil
        )
        let dashTarEntries = try await archiveService.listContents(of: dashTarGz)
        #expect(dashTarEntries.map(\.name) == ["-dash.txt"])

        // Existing destination archive MUST survive intact if `createArchive` fails!
        let preciousArchive = try sandbox.writeText("EXISTING-ARCHIVE-BYTES", at: "Archives/precious.zip")
        await #expect(throws: FinderPlusError.self) {
            _ = try await archiveService.createArchive(
                from: [pkgDir],
                destinationArchiveURL: pkgDir.appendingPathComponent("inside-source.zip"),
                format: .zip,
                stripDSStore: true,
                progressHandler: nil
            )
        }
        await #expect(throws: FinderPlusError.self) {
            _ = try await archiveService.createArchive(
                from: [sandbox.url("DoesNotExist/missing.txt")],
                destinationArchiveURL: preciousArchive,
                format: .zip,
                stripDSStore: true,
                progressHandler: nil
            )
        }
        #expect(try sandbox.readText(at: preciousArchive) == "EXISTING-ARCHIVE-BYTES")

        // Stem sanitization & zip-slip path validation
        #expect(ArchiveService.cleanArchiveStem(for: URL(fileURLWithPath: "/tmp/..zip")) == "Archive")
        #expect(ArchiveService.cleanArchiveStem(for: URL(fileURLWithPath: "/tmp/...tar.gz")) == "Archive")
        #expect(ArchiveService.cleanArchiveStem(for: URL(fileURLWithPath: "/tmp/multi-pack.tar.gz")) == "multi-pack")
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateSafeArchiveEntryPath("../escape.sh")
        }
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateSafeArchiveEntryPath("/etc/passwd")
        }

        // Single-folder archive flattening relative `..` symlink containment test:
        // `SingleRoot/bad_link -> ../outside_target` stays inside `stageDir` before flattening,
        // MUST be blocked before flattening into `destinationDirectory`, while valid `SingleRoot/Sub/ok_link -> ../hello.txt` succeeds!
        let validSymlinkPkg = sandbox.url("SymlinkValidSrc/SingleRoot", isDirectory: true)
        try sandbox.writeText("hello", at: "SymlinkValidSrc/SingleRoot/hello.txt")
        try FileManager.default.createDirectory(
            at: validSymlinkPkg.appendingPathComponent("Sub", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: validSymlinkPkg.appendingPathComponent("Sub/ok_link").path,
            withDestinationPath: "../hello.txt"
        )
        let validSymTar = sandbox.url("Archives/valid-symlink.tar.gz")
        _ = try await archiveService.createArchive(
            from: [validSymlinkPkg],
            destinationArchiveURL: validSymTar,
            format: .tarGz,
            stripDSStore: true,
            progressHandler: nil
        )
        let symOutDir = sandbox.url("OutSym", isDirectory: true)
        try FileManager.default.createDirectory(at: symOutDir, withIntermediateDirectories: true)
        let extractedValidSym = try await archiveService.extractArchive(at: validSymTar, to: symOutDir)
        #expect(extractedValidSym.lastPathComponent == "SingleRoot")
        #expect(try sandbox.readText(at: extractedValidSym.appendingPathComponent("Sub/ok_link")) == "hello")

        let escapingSymlinkPkg = sandbox.url("SymlinkEscapeSrc/EscapeRoot", isDirectory: true)
        try sandbox.writeText("payload", at: "SymlinkEscapeSrc/EscapeRoot/payload.txt")
        try FileManager.default.createSymbolicLink(
            atPath: escapingSymlinkPkg.appendingPathComponent("bad_link").path,
            withDestinationPath: "../outside_sibling"
        )
        let escapingSymTar = sandbox.url("Archives/escape-single-root.tar.gz")
        _ = try await archiveService.createArchive(
            from: [escapingSymlinkPkg],
            destinationArchiveURL: escapingSymTar,
            format: .tarGz,
            stripDSStore: true,
            progressHandler: nil
        )
        await #expect(throws: FinderPlusError.self) {
            _ = try await archiveService.extractArchive(at: escapingSymTar, to: symOutDir)
        }
        #expect(!FileManager.default.fileExists(atPath: symOutDir.appendingPathComponent("EscapeRoot").path))

        // POSIX literal backslash (`a\b/../../outside`) escape MUST be blocked, and 36-level diamond symlink DAG must validate in O(N)!
        let backslashRoot = sandbox.url("BackslashTree", isDirectory: true)
        try FileManager.default.createDirectory(
            at: backslashRoot.appendingPathComponent("a\\b", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: backslashRoot.appendingPathComponent("sneaky").path,
            withDestinationPath: "a\\b/../../outside_secret"
        )
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(in: backslashRoot)
        }

        let dagRoot = sandbox.url("DiamondDAG", isDirectory: true)
        try FileManager.default.createDirectory(at: dagRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: dagRoot.appendingPathComponent("L0").path,
            withDestinationPath: "."
        )
        for level in 1...36 {
            let prev = "L\(level - 1)"
            try FileManager.default.createSymbolicLink(
                atPath: dagRoot.appendingPathComponent("L\(level)").path,
                withDestinationPath: "\(prev)/\(prev)"
            )
        }
        try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(in: dagRoot)

        // Deep linear acyclic symlink chain (>64 hops) must be bounded without stack overflow!
        let deepChainRoot = sandbox.url("DeepLinearChain", isDirectory: true)
        try FileManager.default.createDirectory(at: deepChainRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: deepChainRoot.appendingPathComponent("C0").path,
            withDestinationPath: "."
        )
        for hop in 1...70 {
            try FileManager.default.createSymbolicLink(
                atPath: deepChainRoot.appendingPathComponent("C\(hop)").path,
                withDestinationPath: "C\(hop - 1)"
            )
        }
        #expect(throws: FinderPlusError.self) {
            try ArchiveService.validateExtractedTreeContainsNoEscapingSymlinks(in: deepChainRoot)
        }

        // `.7z`, `.tar.xz`, `.tar.zst`, and plain `.tar` round-trip & `-slt` parser
        let rootFile1 = try sandbox.writeText("one", at: "FlatSrc/one.txt")
        let sevenZipURL = sandbox.url("Archives/pack.7z")
        _ = try await archiveService.createArchive(
            from: [rootFile1],
            destinationArchiveURL: sevenZipURL,
            format: .sevenZip,
            stripDSStore: true,
            progressHandler: nil
        )
        #expect((try await archiveService.listContents(of: sevenZipURL)).contains { $0.name == "one.txt" })

        for (fmt, filename) in [
            (ArchiveFormat.tarXz, "Archives/pack.tar.xz"),
            (ArchiveFormat.tarZst, "Archives/pack.tar.zst"),
            (ArchiveFormat.tarGz, "Archives/plain.tar")
        ] {
            let archURL = sandbox.url(filename)
            _ = try await archiveService.createArchive(
                from: [rootFile1],
                destinationArchiveURL: archURL,
                format: fmt,
                stripDSStore: true,
                progressHandler: nil
            )
            #expect((try await archiveService.listContents(of: archURL)).contains { $0.name == "one.txt" })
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
    }

    @Test("ShelfService deduplicates, persists, streams updates, and retains .skipped & concurrently added items during moveAll")
    func shelfServiceLifecycleAndSkippedRetention() async throws {
        let sandbox = try TempSandbox(prefix: "fp-shelf")
        defer { sandbox.cleanup() }

        let shelfFile = sandbox.url("stash-shelf.json")
        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))
        let shelf = ShelfService(storageFileURL: shelfFile)

        let f1 = try sandbox.writeText("item-1", at: "FromA/f1.txt")
        let f2 = try sandbox.writeText("item-2-source", at: "FromB/f2.txt")
        let f3Concurrent = try sandbox.writeText("item-3-concurrent", at: "FromC/f3.txt")
        let destCopy = sandbox.url("DestCopy", isDirectory: true)
        let destMove = sandbox.url("DestMove", isDirectory: true)
        try FileManager.default.createDirectory(at: destCopy, withIntermediateDirectories: true)
        // Pre-populate `DestMove/f2.txt` so `f2.txt` hits a conflict during `moveAll`!
        try sandbox.writeText("existing-f2-in-dest", at: "DestMove/f2.txt")

        var iterator = shelf.observeItems().makeAsyncIterator()
        let initialObserved = await iterator.next()
        #expect(initialObserved?.isEmpty == true)

        let staged = await shelf.add(urls: [f1, f2, f1])
        #expect(staged.count == 2)
        let afterAddObserved = await iterator.next()
        #expect(afterAddObserved?.count == 2)

        let reloadedShelf = ShelfService(storageFileURL: shelfFile)
        #expect(await reloadedShelf.items().count == 2)

        let copied = try await reloadedShelf.copyAll(to: destCopy, using: ops, conflictHandler: nil)
        #expect(copied.count == 2)
        #expect(await reloadedShelf.items().count == 2)

        // During `moveAll`: `f1.txt` moves, `f2.txt` is `.skip`ped, AND `f3.txt` is added concurrently inside `conflictHandler`!
        let moved = try await reloadedShelf.moveAll(
            to: destMove,
            using: ops,
            conflictHandler: { _ in
                _ = await reloadedShelf.add(urls: [f3Concurrent])
                return ConflictDecision(resolution: .skip)
            }
        )
        #expect(moved.count == 1)
        #expect(!FileManager.default.fileExists(atPath: f1.path))
        #expect(FileManager.default.fileExists(atPath: f2.path))

        // Both skipped `f2.txt` AND concurrently added `f3.txt` MUST remain safely on the shelf!
        let remainingURLs = Set(await reloadedShelf.items().map(\.url))
        #expect(remainingURLs == Set([f2, f3Concurrent]))
    }

    @Test("SystemIntegrationService snapshots once, protects third-party fp binaries, honors -- option termination, and preserves LSHandlers")
    func isolatedSystemIntegrationAndCLILauncherHardening() async throws {
        let sandbox = try TempSandbox(prefix: "fp-sysint")
        defer { sandbox.cleanup() }

        // Fake target executable echoing all received argv lines so we can verify `--` handling!
        let fakeExec = try sandbox.writeText("#!/bin/sh\nprintf '%s\\n' \"$@\"\n", at: "App/FinderPlus")
        _ = Darwin.chmod(fakeExec.path, 0o755)

        let backupFile = sandbox.url("system-integration-backup.json")
        let foreignBinDir = sandbox.url("foreign-bin", isDirectory: true)
        let cliBinDir = sandbox.url("local-bin", isDirectory: true)

        // 1. Pre-existing third-party `fp` binary (e.g. Free Pascal) MUST NOT be overwritten!
        let foreignFP = try sandbox.writeText("#!/bin/sh\necho third-party-fpc\n", at: "foreign-bin/fp")
        _ = Darwin.chmod(foreignFP.path, 0o755)

        let foreignOnlyService = SystemIntegrationService(
            backupFileURL: backupFile,
            cliDirectories: [foreignBinDir],
            defaultExecutableURL: fakeExec,
            backend: IsolatedSystemIntegrationBackend()
        )
        await #expect(throws: FinderPlusError.self) {
            _ = try await foreignOnlyService.installCLILauncher(executableURL: fakeExec)
        }
        #expect(try sandbox.readText(at: foreignFP).contains("third-party-fpc"))

        // 2. When `[foreignBinDir, cliBinDir]` are configured, foreign `fp` is skipped untouched while `cliBinDir/fp` installs!
        let backend = IsolatedSystemIntegrationBackend(
            nsFileViewer: nil,
            folderHandler: "com.thirdparty.customfinder",
            finderBools: ["CreateDesktop": true]
        )
        let service = SystemIntegrationService(
            backupFileURL: backupFile,
            cliDirectories: [foreignBinDir, cliBinDir],
            defaultExecutableURL: fakeExec,
            backend: backend
        )

        let activeStatus = try await service.activateAsDefaultFileManager(
            installCLI: true,
            allowQuitFinder: true,
            hideFinderDesktop: true
        )
        let fpLauncherURL = cliBinDir.appendingPathComponent("fp")
        #expect(activeStatus.isFullyActive)
        #expect(activeStatus.installedCLIPaths == [fpLauncherURL])
        #expect(try sandbox.readText(at: foreignFP).contains("third-party-fpc"))

        var launcherStat = Darwin.stat()
        #expect(Darwin.lstat(fpLauncherURL.path, &launcherStat) == 0)
        #expect((launcherStat.st_mode & S_IFMT) == S_IFREG)
        #expect((launcherStat.st_mode & 0o777) == 0o755)

        // 3. Verify `fp -- --restore-finder` inside a `.app` bundle does NOT execute `--restore-finder` as a flag!
        let mockBundleDir = sandbox.url("Mock/FinderPlus.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: mockBundleDir, withIntermediateDirectories: true)
        let bundledExec = mockBundleDir.appendingPathComponent("FinderPlus")
        try Data("#!/bin/sh\necho DIRECT_EXEC_CALLED\n".utf8).write(to: bundledExec)
        _ = Darwin.chmod(bundledExec.path, 0o755)

        var bundledScript = SystemIntegrationService.generateCLILauncherScript(targetExecutablePath: bundledExec.path)
        // Swap `/usr/bin/open` in test copy with `/bin/echo OPEN_CALLED` so test doesn't launch GUI `open`
        bundledScript = bundledScript.replacingOccurrences(of: "/usr/bin/open", with: "/bin/echo OPEN_CALLED")
        let bundledWrapperURL = sandbox.url("test-fp-bundled")
        try Data(bundledScript.utf8).write(to: bundledWrapperURL)
        _ = Darwin.chmod(bundledWrapperURL.path, 0o755)

        // Direct `--restore-finder` before `--` calls binary directly:
        let directOut = try await ProcessRunner.run(executableURL: bundledWrapperURL, arguments: ["--restore-finder"])
        #expect(directOut.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "DIRECT_EXEC_CALLED")

        // `fp -- --restore-finder` treats `--restore-finder` as a path after `--` and routes through `open -a`!
        let dashedOut = try await ProcessRunner.run(
            executableURL: bundledWrapperURL,
            arguments: ["--", "--restore-finder"],
            currentDirectoryURL: sandbox.rootURL
        )
        #expect(dashedOut.stdoutString.contains("OPEN_CALLED -a"))
        #expect(dashedOut.stdoutString.contains("/--restore-finder"))
        #expect(!dashedOut.stdoutString.contains("DIRECT_EXEC_CALLED"))

        // 4. Second activation never overwrites pre-activation backup; restore brings back `com.thirdparty.customfinder`!
        _ = try await service.activateAsDefaultFileManager(installCLI: true, allowQuitFinder: false, hideFinderDesktop: false)
        let restoredStatus = try await service.restoreAppleFinder()
        #expect(!restoredStatus.isNSFileViewerActive)
        #expect(restoredStatus.currentFolderHandlerBundleID == "com.thirdparty.customfinder")
        #expect(!restoredStatus.hasBackupSnapshot)

        // 5. `updateLSHandlersPlist` preserves `public.directory` handler and fails safely on corrupt plist bytes!
        let testPlistURL = sandbox.url("ls.plist")
        let initialPlist: [String: Any] = [
            "LSHandlers": [
                ["LSHandlerContentType": "public.directory", "LSHandlerRoleAll": "com.custom.dirhandler"],
                ["LSHandlerContentType": "public.folder", "LSHandlerRoleAll": "com.apple.finder"]
            ]
        ]
        let initialData = try PropertyListSerialization.data(fromPropertyList: initialPlist, format: .binary, options: 0)
        try initialData.write(to: testPlistURL)

        try LiveSystemIntegrationBackend.updateLSHandlersPlist(bundleID: "com.finderplus.app", at: testPlistURL)
        let updatedRoot = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: testPlistURL), format: nil) as? [String: Any]
        )
        let handlers = try #require(updatedRoot["LSHandlers"] as? [[String: Any]])
        #expect(handlers.contains { $0["LSHandlerContentType"] as? String == "public.directory" && $0["LSHandlerRoleAll"] as? String == "com.custom.dirhandler" })
        #expect(handlers.contains { $0["LSHandlerContentType"] as? String == "public.folder" && $0["LSHandlerRoleAll"] as? String == "com.finderplus.app" })

        let corruptPlistURL = sandbox.url("corrupt.plist")
        try Data("NOT_A_VALID_PLIST_\u{0000}\u{00FF}".utf8).write(to: corruptPlistURL)
        #expect(throws: FinderPlusError.self) {
            try LiveSystemIntegrationBackend.updateLSHandlersPlist(bundleID: "com.finderplus.app", at: corruptPlistURL)
        }
    }
}
