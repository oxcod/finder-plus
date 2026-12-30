import Foundation
import Darwin
import Testing
import FinderPlusCore
@testable import FinderPlusOps

// MARK: - Isolated Sandbox Helper for Transfer & Undo Hardening Tests

private struct HardeningSandbox {
    let rootURL: URL

    init(prefix: String = "fp-hardening") throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.rootURL = dir.standardizedFileURL
    }

    func cleanup() {
        relaxAllDirectories(at: rootURL)
        try? FileManager.default.removeItem(at: rootURL)
    }

    func relaxAllDirectories(at dir: URL) {
        if let st = POSIXFileHelpers.lstatInfo(at: dir), st.isDirectory && !st.isSymlink {
            _ = Darwin.chmod(dir.path, mode_t(0o755))
        }
        if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) {
            while let item = enumerator.nextObject() as? URL {
                if let st = POSIXFileHelpers.lstatInfo(at: item), st.isDirectory && !st.isSymlink {
                    _ = Darwin.chmod(item.path, mode_t(0o755))
                }
            }
        }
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

// MARK: - Transfer & Undo Hardening Regression Suite (P0/P1/P2)

@Suite("Transfer & Undo Hardening Tests")
struct TransferAndUndoHardeningTests {

    // MARK: - P0-01: Permanent Delete FD Traversal & Identity Verification

    @Test("P0-01: deletePermanently rejects target identity swaps, ancestor symlink swaps, and deletes symlinks without following targets")
    func permanentDeleteHardening() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p0-01")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // 1. Confirmation-window target swap race: capture identity, replace directory with new same-named directory -> MUST refuse!
        let targetDir = sandbox.url("DeleteTarget", isDirectory: true)
        try sandbox.writeText("old-data", at: "DeleteTarget/old.txt")
        let capturedIdentity = try #require(FileIdentitySnapshot.capture(at: targetDir))

        // External process moves original away and creates a brand-new folder at the same path
        let movedAside = sandbox.url("MovedAside", isDirectory: true)
        try FileManager.default.moveItem(at: targetDir, to: movedAside)
        let preciousNewFile = try sandbox.writeText("PRECIOUS-NEW-DATA", at: "DeleteTarget/important.txt")

        await #expect(throws: FinderPlusError.self) {
            try await ops.deletePermanently(
                at: [targetDir],
                expectedIdentities: [targetDir: capturedIdentity]
            )
        }
        #expect(try sandbox.readText(at: preciousNewFile) == "PRECIOUS-NEW-DATA")

        // 2. Ancestor symlink swap race: ancestor becomes a symlink pointing to VictimDir -> MUST refuse via O_DIRECTORY|O_NOFOLLOW!
        let victimSecret = try sandbox.writeText("VICTIM-SECRET", at: "VictimDir/secret.txt")
        let ancestorLink = sandbox.url("AncestorLink")
        try FileManager.default.createSymbolicLink(at: ancestorLink, withDestinationURL: sandbox.url("VictimDir", isDirectory: true))

        await #expect(throws: FinderPlusError.self) {
            try await ops.deletePermanently(at: [ancestorLink.appendingPathComponent("secret.txt")])
        }
        #expect(try sandbox.readText(at: victimSecret) == "VICTIM-SECRET")

        // 3. Valid recursive deletion of directory containing 0o555 subdir AND symlink to external vault:
        // Deletes target tree & symlink itself cleanly without touching external vault!
        let externalVaultFile = try sandbox.writeText("DO-NOT-DELETE", at: "ExternalVault/keep.txt")
        let doomedDir = sandbox.url("DoomedDir", isDirectory: true)
        try sandbox.writeText("locked-child", at: "DoomedDir/ReadOnlySub/inner.txt")
        try FileManager.default.createSymbolicLink(
            at: doomedDir.appendingPathComponent("LinkToVault"),
            withDestinationURL: sandbox.url("ExternalVault", isDirectory: true)
        )
        _ = Darwin.chmod(sandbox.url("DoomedDir/ReadOnlySub").path, mode_t(0o555))

        let doomedID = try #require(FileIdentitySnapshot.capture(at: doomedDir))
        try await ops.deletePermanently(targets: [PermanentDeleteTarget(url: doomedDir, expectedIdentity: doomedID)])

        #expect(!POSIXFileHelpers.existsNoFollow(at: doomedDir))
        #expect(try sandbox.readText(at: externalVaultFile) == "DO-NOT-DELETE")
    }

    // MARK: - P0-02: Intra-Batch .replace Phase D Verification & Preservation

    @Test("P0-02: intra-batch .replace preserves user-added and user-modified files as formal Undo backups instead of recursive delete")
    func intraBatchReplacePreservesUserDataAsUndoBackup() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p0-02")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))
        let dstRoot = try await ops.createFolder(named: "Dst", in: sandbox.rootURL)

        // Two same-named folders copied in one batch into initially empty `Dst`
        try sandbox.writeText("from-src1-original", at: "Src1/Shared/copied.txt")
        try sandbox.writeText("from-src1-untouched", at: "Src1/Shared/untouched.txt")
        try sandbox.writeText("from-src2", at: "Src2/Shared/second.txt")

        _ = try await ops.copyItems(
            from: [
                sandbox.url("Src1/Shared", isDirectory: true),
                sandbox.url("Src2/Shared", isDirectory: true)
            ],
            to: dstRoot,
            conflictHandler: { _ in
                // While conflict prompt is open for Src2/Shared, user writes a brand-new file
                // AND modifies `copied.txt` in-place (same inode, new size/mtime) inside `Dst/Shared`!
                let dstShared = sandbox.url("Dst/Shared", isDirectory: true)
                let userNew = dstShared.appendingPathComponent("user_added.txt")
                try? Data("USER-NEW-WORK".utf8).write(to: userNew)

                let copiedFile = dstShared.appendingPathComponent("copied.txt")
                if let handle = try? FileHandle(forWritingTo: copiedFile) {
                    try? handle.truncate(atOffset: 0)
                    try? handle.write(contentsOf: Data("USER-EDITED-IN-PLACE-LONGER-CONTENT".utf8))
                    try? handle.close()
                }
                return ConflictDecision(resolution: .replace)
            },
            progressHandler: nil
        )

        #expect(try sandbox.readText(at: sandbox.url("Dst/Shared/second.txt")) == "from-src2")

        // Undo MUST unwind Src2/Shared AND restore the preserved backup containing both user_added.txt and edited copied.txt,
        // while the unmodified `untouched.txt` was cleanly stripped!
        let undone = try await ops.undoLastOperation()
        #expect(undone?.kind == .copy)
        #expect(try sandbox.readText(at: sandbox.url("Dst/Shared/user_added.txt")) == "USER-NEW-WORK")
        #expect(try sandbox.readText(at: sandbox.url("Dst/Shared/copied.txt")) == "USER-EDITED-IN-PLACE-LONGER-CONTENT")
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("Dst/Shared/untouched.txt").path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("Dst/Shared/second.txt").path))

        // Also test single-file intra-batch `.replace` when user edits the first copy in-place before Item #2 replaces it:
        let fileDst = try await ops.createFolder(named: "FileDst", in: sandbox.rootURL)
        let f1 = try sandbox.writeText("first-body", at: "F1/note.txt")
        let f2 = try sandbox.writeText("second-body", at: "F2/note.txt")

        _ = try await ops.copyItems(
            from: [f1, f2],
            to: fileDst,
            conflictHandler: { _ in
                let dstNote = fileDst.appendingPathComponent("note.txt")
                if let handle = try? FileHandle(forWritingTo: dstNote) {
                    try? handle.truncate(atOffset: 0)
                    try? handle.write(contentsOf: Data("USER-EDITED-SINGLE-FILE".utf8))
                    try? handle.close()
                }
                return ConflictDecision(resolution: .replace)
            },
            progressHandler: nil
        )
        #expect(try sandbox.readText(at: fileDst.appendingPathComponent("note.txt")) == "second-body")

        let undoneSingle = try await ops.undoLastOperation()
        #expect(undoneSingle?.kind == .copy)
        #expect(try sandbox.readText(at: fileDst.appendingPathComponent("note.txt")) == "USER-EDITED-SINGLE-FILE")
    }

    // MARK: - P0-03: cloneSingleFile Temp File + Exclusive Atomic Publish

    @Test("P0-03: cloneSingleFile uses exclusive temp staging, leaves no temp files, and never unlinks existing destinations on failure")
    func cloneSingleFileTempPublishAndFailureSafety() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p0-03")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))
        let dstDir = try await ops.createFolder(named: "Dst", in: sandbox.rootURL)

        // 1. Copy succeeds cleanly with zero `.fp-copy-tmp-*` residue
        let srcFile = try sandbox.writeText("hello-cow-publish", at: "Src/data.txt")
        let copied = try await ops.copyItems(from: [srcFile], to: dstDir)
        #expect(copied.count == 1)
        #expect(try sandbox.readText(at: copied[0]) == "hello-cow-publish")
        let dstNames = try FileManager.default.contentsOfDirectory(atPath: dstDir.path)
        #expect(!dstNames.contains { $0.hasPrefix(".fp-copy-tmp-") })

        // 2. When copy fails on an unreadable source while a conflicting file exists or races at destination,
        // existing destination files are NEVER unlinked and no temp files leak!
        let unreadableSrc = try sandbox.writeText("secret", at: "Src/unreadable.txt")
        _ = Darwin.chmod(unreadableSrc.path, mode_t(0o000))
        defer { _ = Darwin.chmod(unreadableSrc.path, mode_t(0o644)) }

        let existingDst = try sandbox.writeText("OTHER-PROCESS-FILE", at: "Dst/unreadable.txt")
        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.copyItems(
                from: [unreadableSrc],
                to: dstDir,
                conflictHandler: { _ in ConflictDecision(resolution: .replace) },
                progressHandler: nil
            )
        }
        #expect(try sandbox.readText(at: existingDst) == "OTHER-PROCESS-FILE")
        let dstNamesAfterFail = try FileManager.default.contentsOfDirectory(atPath: dstDir.path)
        #expect(!dstNamesAfterFail.contains { $0.hasPrefix(".fp-copy-tmp-") })
    }

    // MARK: - P0-04: Versioned Journal & Non-Destructive Legacy / Incomplete Manifest Handling

    @Test("P0-04: legacy unverified records and manifest-capture-failed records are marked non-undoable and never unlink arbitrary resultURLs")
    func versionedJournalProtectsAgainstLegacyAndIncompleteManifests() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p0-04")
        defer { sandbox.cleanup() }

        let victimFile = try sandbox.writeText("USER-IMPORTANT-REPLACEMENT", at: "report.txt")

        // 1. Legacy v0 `[OperationRecord]` JSON on disk
        let legacyJournalURL = sandbox.url("legacy-v0.json")
        let legacyRecords = [
            OperationRecord(
                kind: .createFile,
                summary: "Legacy create",
                resultURLs: [victimFile],
                isUndoable: true
            )
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(legacyRecords).write(to: legacyJournalURL)

        let legacyJournal = FootprintsJournal(fileURL: legacyJournalURL)
        let legacyHistory = await legacyJournal.history()
        #expect(legacyHistory.count == 1)
        #expect(legacyHistory[0].isUndoable == false)
        let legacyUndone = try await legacyJournal.undoLastOperation()
        #expect(legacyUndone == nil)
        #expect(try sandbox.readText(at: victimFile) == "USER-IMPORTANT-REPLACEMENT")

        // 2. Legacy v1 `[JournalEntry]` JSON missing `createdManifest`
        let v1JournalURL = sandbox.url("legacy-v1.json")
        let v1EntryJSON = """
        [
          {
            "createdManifest": [],
            "replacedBackups": [],
            "record": {
              "id": "\(UUID().uuidString)",
              "isUndoable": true,
              "kind": "copy",
              "resultURLs": ["\(victimFile.absoluteString)"],
              "sourceURLs": [],
              "summary": "Legacy v1 copy without manifest",
              "timestamp": "2026-01-01T00:00:00Z",
              "trashRecords": [],
              "urlPairs": [],
              "wasUndone": false
            }
          }
        ]
        """
        try Data(v1EntryJSON.utf8).write(to: v1JournalURL)

        let v1Journal = FootprintsJournal(fileURL: v1JournalURL)
        let v1History = await v1Journal.history()
        #expect(v1History.count == 1)
        #expect(v1History[0].isUndoable == false)
        #expect(try await v1Journal.undoLastOperation() == nil)
        #expect(try sandbox.readText(at: victimFile) == "USER-IMPORTANT-REPLACEMENT")

        // 3. New record where manifest capture failed (`manifestComplete: false`) -> marked non-undoable!
        let v2JournalURL = sandbox.url("v2-journal.json")
        let v2Journal = FootprintsJournal(fileURL: v2JournalURL)
        await v2Journal.record(
            OperationRecord(
                kind: .createFile,
                summary: "Capture failed create",
                resultURLs: [victimFile],
                isUndoable: true
            ),
            createdManifest: [],
            manifestComplete: false
        )
        let v2History = await v2Journal.history()
        #expect(v2History.count == 1)
        #expect(v2History[0].isUndoable == false)
        #expect(try await v2Journal.undoLastOperation() == nil)
        #expect(try sandbox.readText(at: victimFile) == "USER-IMPORTANT-REPLACEMENT")

        // Verify persisted v2 envelope carries `schemaVersion == 2`
        let rawJSON = try sandbox.readText(at: v2JournalURL)
        #expect(rawJSON.contains("\"schemaVersion\" : 2"))
    }

    // MARK: - P0-07: Checksum Rejects Non-Regular Files (FIFOs, Devices, Symlinks to Special Files)

    @Test("P0-07: computeChecksum rejects FIFOs, /dev/zero, and symlinks to non-regular files immediately without blocking, while allowing symlinks to regular files")
    func checksumRejectsNonRegularFilesImmediately() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p0-07")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // Create a real POSIX FIFO with NO writer (blocking `open` would hang forever!)
        let fifoURL = sandbox.url("hanging.fifo")
        #expect(Darwin.mkfifo(fifoURL.path, mode_t(0o600)) == 0)

        let symlinkToFIFO = sandbox.url("link-to-fifo")
        try FileManager.default.createSymbolicLink(at: symlinkToFIFO, withDestinationURL: fifoURL)

        let devZeroURL = URL(fileURLWithPath: "/dev/zero")
        let symlinkToDevZero = sandbox.url("link-to-zero")
        try FileManager.default.createSymbolicLink(at: symlinkToDevZero, withDestinationURL: devZeroURL)

        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.computeChecksum(for: fifoURL, algorithm: .sha256)
        }
        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.computeChecksum(for: symlinkToFIFO, algorithm: .sha256)
        }
        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.computeChecksum(for: devZeroURL, algorithm: .sha256)
        }
        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.computeChecksum(for: symlinkToDevZero, algorithm: .sha256)
        }

        // Symlink to a regular file still works accurately!
        let regFile = try sandbox.writeText("abc", at: "real.txt")
        let symlinkToReg = sandbox.url("link-to-real")
        try FileManager.default.createSymbolicLink(at: symlinkToReg, withDestinationURL: regFile)
        let result = try await ops.computeChecksum(for: symlinkToReg, algorithm: .sha256)
        #expect(result.hexDigest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    // MARK: - P1-21: Recursive Merge Hardened Against Ancestor Symlink Swaps

    @Test("P1-21: recursive merge aborts immediately if target directory or ancestor is swapped to a symlink during a conflict prompt")
    func recursiveMergeDetectsAncestorSymlinkSwap() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-21")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // Case 1: Target merge folder `Dst/Shared` swapped to symlink during child conflict prompt
        try sandbox.writeText("src-a", at: "Src1/Shared/a.txt")
        try sandbox.writeText("src-b", at: "Src1/Shared/b.txt")
        try sandbox.writeText("dst-a", at: "Dst1/Shared/a.txt")
        let victimDir1 = sandbox.url("Victim1", isDirectory: true)
        try FileManager.default.createDirectory(at: victimDir1, withIntermediateDirectories: true)

        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.copyItems(
                from: [sandbox.url("Src1/Shared", isDirectory: true)],
                to: sandbox.url("Dst1", isDirectory: true),
                conflictHandler: { conflict in
                    if conflict.isDirectoryConflict {
                        return ConflictDecision(resolution: .merge)
                    }
                    // Swap `Dst1/Shared` with symlink pointing to `Victim1` while child conflict prompt is open!
                    let dstShared = sandbox.url("Dst1/Shared", isDirectory: true)
                    try? FileManager.default.moveItem(at: dstShared, to: sandbox.url("Dst1/SharedMovedAside", isDirectory: true))
                    try? FileManager.default.createSymbolicLink(at: dstShared, withDestinationURL: victimDir1)
                    return ConflictDecision(resolution: .replace)
                },
                progressHandler: nil
            )
        }
        let victim1Contents = try FileManager.default.contentsOfDirectory(atPath: victimDir1.path)
        #expect(victim1Contents.isEmpty)

        // Case 2: Grandparent ancestor `Dst2` swapped to symlink during child conflict prompt
        try sandbox.writeText("src-a2", at: "Src2/Shared/a.txt")
        try sandbox.writeText("dst-a2", at: "Dst2/Shared/a.txt")
        let victimRoot2 = sandbox.url("Victim2", isDirectory: true)
        try FileManager.default.createDirectory(at: victimRoot2.appendingPathComponent("Shared"), withIntermediateDirectories: true)

        await #expect(throws: FinderPlusError.self) {
            _ = try await ops.copyItems(
                from: [sandbox.url("Src2/Shared", isDirectory: true)],
                to: sandbox.url("Dst2", isDirectory: true),
                conflictHandler: { conflict in
                    if conflict.isDirectoryConflict {
                        return ConflictDecision(resolution: .merge)
                    }
                    let dst2 = sandbox.url("Dst2", isDirectory: true)
                    try? FileManager.default.moveItem(at: dst2, to: sandbox.url("Dst2MovedAside", isDirectory: true))
                    try? FileManager.default.createSymbolicLink(at: dst2, withDestinationURL: victimRoot2)
                    return ConflictDecision(resolution: .keepBoth)
                },
                progressHandler: nil
            )
        }
        let victim2SharedContents = try FileManager.default.contentsOfDirectory(atPath: victimRoot2.appendingPathComponent("Shared").path)
        #expect(victim2SharedContents.isEmpty)
    }

    // MARK: - P1-22: Persisted Destination Identity Verification for Move, Rename, BatchRename & Trash

    @Test("P1-22: FootprintsJournal persists and verifies moved, renamed, batch-renamed, and trashed identities before reversing")
    func persistedDestinationIdentityVerificationOnUndo() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-22")
        defer { sandbox.cleanup() }

        let journalURL = sandbox.url("footprints.json")
        let ops = MergeFirstFileOperationsService(historyFileURL: journalURL)

        // 1. Move + external delete & replacement at destination -> Undo MUST refuse!
        let srcMove = try sandbox.writeText("ORIGINAL-MOVED", at: "MoveSrc/doc.txt")
        let moveDstDir = try await ops.createFolder(named: "MoveDst", in: sandbox.rootURL)
        let moved = try await ops.moveItems(from: [srcMove], to: moveDstDir)
        let movedDst = moved[0]
        try FileManager.default.removeItem(at: movedDst)
        try Data("UNRELATED-NEW-FILE".utf8).write(to: movedDst)

        let reloadedOps = MergeFirstFileOperationsService(historyFileURL: journalURL)
        await #expect(throws: FinderPlusError.self) {
            _ = try await reloadedOps.undoLastOperation()
        }
        #expect(try sandbox.readText(at: movedDst) == "UNRELATED-NEW-FILE")
        #expect(!FileManager.default.fileExists(atPath: srcMove.path))

        // 2. Rename + in-place modification -> Undo MUST refuse!
        let renameJournalURL = sandbox.url("rename-footprints.json")
        let renameOps = MergeFirstFileOperationsService(historyFileURL: renameJournalURL)
        let origRename = try sandbox.writeText("before", at: "RenameDir/old.txt")
        let renamedURL = try await renameOps.renameItem(at: origRename, to: "new.txt")
        if let handle = try? FileHandle(forWritingTo: renamedURL) {
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data("MODIFIED-AFTER-RENAME".utf8))
            try handle.close()
        }
        await #expect(throws: FinderPlusError.self) {
            _ = try await renameOps.undoLastOperation()
        }
        #expect(try sandbox.readText(at: renamedURL) == "MODIFIED-AFTER-RENAME")

        // 3. BatchRename + destination replacement -> Undo MUST refuse!
        let batchJournal = FootprintsJournal(fileURL: sandbox.url("batch-footprints.json"))
        let batchService = BatchRenameService(journal: batchJournal)
        let bx = try sandbox.writeText("BX", at: "BatchDir/x.txt")
        let previews = await batchService.previewRename(
            items: [FileItem(url: bx)],
            rules: [.addAffix(prefix: "renamed_", suffix: "", scope: .stemOnly)]
        )
        let renamedBatch = try await batchService.applyRename(previewItems: previews)
        try FileManager.default.removeItem(at: renamedBatch[0])
        try Data("REPLACED-BATCH-DST".utf8).write(to: renamedBatch[0])

        await #expect(throws: FinderPlusError.self) {
            _ = try await batchJournal.undoLastOperation()
        }
        #expect(try sandbox.readText(at: renamedBatch[0]) == "REPLACED-BATCH-DST")

        // 4. Trash + replacement at trashedURL -> Undo MUST refuse!
        let trashJournalURL = sandbox.url("trash-footprints.json")
        let trashOps = MergeFirstFileOperationsService(historyFileURL: trashJournalURL)
        let trashCandidate = try sandbox.writeText("TRASH-ORIG", at: "TrashDir/t-\(UUID().uuidString).txt")
        let trashRecords = try await trashOps.trashItems(at: [trashCandidate])
        let trashedURL = trashRecords[0].trashedURL
        defer { try? FileManager.default.removeItem(at: trashedURL) }

        try FileManager.default.removeItem(at: trashedURL)
        try Data("TAMPERED-IN-TRASH".utf8).write(to: trashedURL)

        await #expect(throws: FinderPlusError.self) {
            _ = try await trashOps.undoLastOperation()
        }
        #expect(!FileManager.default.fileExists(atPath: trashCandidate.path))
    }

    // MARK: - P1-23: Preflight, Retryable Partial Undo, Strict Replace Backup Check & Surfaced Persist Errors

    @Test("P1-23: undo preflights replace backups without deleting live files, retries partial trash undo cleanly, and surfaces persist errors")
    func preflightRetryableUndoAndPersistErrorSurfacing() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-23")
        defer { sandbox.cleanup() }

        // 1. Inaccessible / missing `.replace` backup MUST NOT silently skip or delete the new file or mark wasUndone = true!
        let replaceJournalURL = sandbox.url("ReplaceJ/footprints.json")
        let replaceOps = MergeFirstFileOperationsService(historyFileURL: replaceJournalURL)
        let liveFile = try sandbox.writeText("ORIGINAL-LIVE", at: "Live/app.conf")
        let newFile = try sandbox.writeText("NEW-LIVE", at: "Incoming/app.conf")

        _ = try await replaceOps.copyItems(
            from: [newFile],
            to: sandbox.url("Live", isDirectory: true),
            conflictHandler: { _ in ConflictDecision(resolution: .replace) },
            progressHandler: nil
        )
        #expect(try sandbox.readText(at: liveFile) == "NEW-LIVE")

        // Lock `UndoBackups` to `0o000` to simulate inaccessible backup
        let backupsRoot = sandbox.url("ReplaceJ/UndoBackups", isDirectory: true)
        _ = Darwin.chmod(backupsRoot.path, mode_t(0o000))

        await #expect(throws: FinderPlusError.self) {
            _ = try await replaceOps.undoLastOperation()
        }
        // New live file was NOT deleted because preflight failed first, and record is NOT marked undone!
        #expect(try sandbox.readText(at: liveFile) == "NEW-LIVE")
        let historyWhileLocked = await replaceOps.operationHistory()
        #expect(historyWhileLocked.first?.wasUndone == false)

        // Restore permissions on `UndoBackups` and retry -> succeeds cleanly!
        _ = Darwin.chmod(backupsRoot.path, mode_t(0o755))
        let undoneAfterUnlock = try await replaceOps.undoLastOperation()
        #expect(undoneAfterUnlock?.wasUndone == true)
        #expect(try sandbox.readText(at: liveFile) == "ORIGINAL-LIVE")

        // 2. Partial failure on multi-item Trash undo persists per-item completion and retries cleanly from unfinished item!
        let trashJournalURL = sandbox.url("TrashJ/footprints.json")
        let trashOps = MergeFirstFileOperationsService(historyFileURL: trashJournalURL)
        let f1 = try sandbox.writeText("TRASH-1", at: "T1/a-\(UUID().uuidString).txt")
        let f2 = try sandbox.writeText("TRASH-2", at: "T2/b-\(UUID().uuidString).txt")
        let trashRecords = try await trashOps.trashItems(at: [f1, f2])
        defer {
            for r in trashRecords {
                try? FileManager.default.removeItem(at: r.trashedURL)
            }
        }

        // Lock `T2` to `0o555` so restoring `f1` succeeds while restoring `f2` fails with EACCES
        let t2Dir = sandbox.url("T2", isDirectory: true)
        _ = Darwin.chmod(t2Dir.path, mode_t(0o555))

        await #expect(throws: FinderPlusError.self) {
            _ = try await trashOps.undoLastOperation()
        }
        #expect(try sandbox.readText(at: f1) == "TRASH-1")
        #expect(!FileManager.default.fileExists(atPath: f2.path))
        #expect(await trashOps.operationHistory().first?.wasUndone == false)

        // Unlock `T2` and retry via a freshly reloaded journal (verifying persisted `undoProgress`!)
        _ = Darwin.chmod(t2Dir.path, mode_t(0o755))
        let reloadedTrashOps = MergeFirstFileOperationsService(historyFileURL: trashJournalURL)
        let retried = try await reloadedTrashOps.undoLastOperation()
        #expect(retried?.wasUndone == true)
        #expect(try sandbox.readText(at: f1) == "TRASH-1")
        #expect(try sandbox.readText(at: f2) == "TRASH-2")

        // 3. `persist()` failure is surfaced on `undoLastOperation()` and `flush()` rather than silently swallowed!
        let roJournalDir = sandbox.url("ROJournalDir", isDirectory: true)
        try FileManager.default.createDirectory(at: roJournalDir, withIntermediateDirectories: true)
        let roJournalURL = roJournalDir.appendingPathComponent("footprints.json")
        let roOps = MergeFirstFileOperationsService(historyFileURL: roJournalURL)
        let created = try await roOps.createFolder(named: "TempFolder", in: sandbox.rootURL)
        #expect(FileManager.default.fileExists(atPath: created.path))

        _ = Darwin.chmod(roJournalDir.path, mode_t(0o555))
        defer { _ = Darwin.chmod(roJournalDir.path, mode_t(0o755)) }

        await #expect(throws: FinderPlusError.self) {
            _ = try await roOps.undoLastOperation()
        }
        await #expect(throws: FinderPlusError.self) {
            try await roOps.journal.flush()
        }
        #expect(await roOps.journal.lastPersistenceError() != nil)
    }

    // MARK: - P1-24: Removed Empty Source Directories Recorded & Restored with Metadata

    @Test("P1-24: .merge move records removed empty source directories in hasCommittedMutations and restores mode & xattrs on Undo")
    func mergeMoveRecordsAndRestoresEmptySourceDirectoriesWithMetadata() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-24")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // Empty source folder with custom permissions `0o750` and Finder tag xattr merged into existing destination folder!
        let emptySrcDir = sandbox.url("SrcEmpty/Bundle", isDirectory: true)
        let existingDstDir = sandbox.url("DstEmpty/Bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: emptySrcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: existingDstDir, withIntermediateDirectories: true)
        try await ops.setFinderTags([FinderTag(name: "Archived", color: .purple)], for: [emptySrcDir])
        _ = Darwin.chmod(emptySrcDir.path, mode_t(0o750))

        _ = try await ops.moveItems(
            from: [emptySrcDir],
            to: sandbox.url("DstEmpty", isDirectory: true),
            conflictHandler: { _ in ConflictDecision(resolution: .merge) },
            progressHandler: nil
        )

        #expect(!FileManager.default.fileExists(atPath: emptySrcDir.path))
        let history = await ops.operationHistory()
        #expect(history.count == 1)
        #expect(history[0].kind == .move)
        #expect(history[0].isUndoable == true)

        // Undo MUST restore `emptySrcDir` with exact `0o750` permissions and Finder tags xattr!
        let undone = try await ops.undoLastOperation()
        #expect(undone?.kind == .move)
        var st = Darwin.stat()
        #expect(Darwin.lstat(emptySrcDir.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFDIR)
        #expect((st.st_mode & 0o777) == 0o750)

        let xattrLen = Darwin.getxattr(emptySrcDir.path, "com.apple.metadata:_kMDItemUserTags", nil, 0, 0, XATTR_NOFOLLOW)
        #expect(xattrLen > 0)
    }

    // MARK: - P1-30: Fast-Path Same-Volume Move, Cancellation & Throttled Progress

    @Test("P1-30: same-volume non-colliding move avoids recursive scan overhead, honors cancellation, and throttles progress callbacks")
    func transferPerformanceCancellationAndProgressThrottling() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p1-30")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))

        // 1. Pre-cancelled task throws CancellationError cleanly
        let cancelSrc = try sandbox.writeText("cancel-me", at: "CancelSrc/f.txt")
        let cancelDst = try await ops.createFolder(named: "CancelDst", in: sandbox.rootURL)
        let cancelledTask = Task {
            try await Task.sleep(for: .milliseconds(20))
            return try await ops.copyItems(from: [cancelSrc], to: cancelDst)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        // 2. Same-volume non-colliding folder move with `progressHandler != nil` uses O(1) fast path (totalFiles == 1)
        let bigTree = sandbox.url("BigSrc/Tree", isDirectory: true)
        for i in 0..<40 {
            try sandbox.writeText("payload-\(i)", at: "BigSrc/Tree/Sub/file-\(i).txt")
        }
        let moveDst = try await ops.createFolder(named: "BigMoveDst", in: sandbox.rootURL)

        final class ProgressCollector: @unchecked Sendable {
            private let lock = NSLock()
            var snapshots: [FileOperationProgress] = []
            func append(_ p: FileOperationProgress) {
                lock.lock()
                snapshots.append(p)
                lock.unlock()
            }
        }

        let moveProgress = ProgressCollector()
        _ = try await ops.moveItems(
            from: [bigTree],
            to: moveDst,
            conflictHandler: nil,
            progressHandler: { moveProgress.append($0) }
        )
        #expect(!moveProgress.snapshots.isEmpty)
        // Fast-path same-volume non-colliding directory move reports O(1) `totalFiles == 1` (no recursive tree walk!).
        #expect(moveProgress.snapshots.first?.totalFiles == 1)
        #expect(moveProgress.snapshots.last?.completedFiles == 1)

        // 3. Throttled progress callbacks on rapid 60-file copy (well fewer callbacks than 60 files, while still delivering start & completion!)
        let manySrcDir = sandbox.url("ManySrc", isDirectory: true)
        var manyFiles: [URL] = []
        for i in 0..<60 {
            manyFiles.append(try sandbox.writeText("small-\(i)", at: "ManySrc/f-\(i).txt"))
        }
        let copyDst = try await ops.createFolder(named: "ManyDst", in: sandbox.rootURL)
        let copyProgress = ProgressCollector()
        _ = try await ops.copyItems(
            from: manyFiles,
            to: copyDst,
            conflictHandler: nil,
            progressHandler: { copyProgress.append($0) }
        )
        #expect(copyProgress.snapshots.count >= 2)
        #expect(copyProgress.snapshots.count < manyFiles.count)
        #expect(copyProgress.snapshots.last?.completedFiles == manyFiles.count)
        #expect(FileManager.default.fileExists(atPath: manySrcDir.path))
    }

    // MARK: - P2-04: BatchRenameService Reconstructed Destinations, Uniqueness & Source Identity

    @Test("P2-04: BatchRenameService ignores tampered proposedURL, rejects duplicates, and refuses renamed sources modified after preview")
    func batchRenameHardening() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p2-04")
        defer { sandbox.cleanup() }

        let journal = FootprintsJournal(fileURL: sandbox.url("footprints.json"))
        let service = BatchRenameService(journal: journal)

        // 1. Tampered `proposedURL` pointing to an escape directory is IGNORED; destination is reconstructed inside source's parent!
        let srcFile = try sandbox.writeText("STAY-IN-PARENT", at: "ParentDir/orig.txt")
        let escapeDir = sandbox.url("EscapeDir", isDirectory: true)
        try FileManager.default.createDirectory(at: escapeDir, withIntermediateDirectories: true)

        let tamperedItem = BatchRenamePreviewItem(
            sourceURL: srcFile,
            originalName: "orig.txt",
            proposedName: "safe.txt",
            proposedURL: escapeDir.appendingPathComponent("evil.txt")
        )
        let renamedURLs = try await service.applyRename(previewItems: [tamperedItem])
        #expect(renamedURLs == [sandbox.url("ParentDir/safe.txt")])
        #expect(try sandbox.readText(at: sandbox.url("ParentDir/safe.txt")) == "STAY-IN-PARENT")
        #expect(!FileManager.default.fileExists(atPath: escapeDir.appendingPathComponent("evil.txt").path))

        // 2. Duplicate reconstructed destinations (case-insensitive) are rejected before mutating disk!
        let d1 = try sandbox.writeText("D1", at: "DupDir/one.txt")
        let d2 = try sandbox.writeText("D2", at: "DupDir/two.txt")
        let dupPreviews = [
            BatchRenamePreviewItem(sourceURL: d1, originalName: "one.txt", proposedName: "Same.txt", proposedURL: sandbox.url("DupDir/Same.txt")),
            BatchRenamePreviewItem(sourceURL: d2, originalName: "two.txt", proposedName: "same.txt", proposedURL: sandbox.url("DupDir/same.txt"))
        ]
        await #expect(throws: FinderPlusError.self) {
            _ = try await service.applyRename(previewItems: dupPreviews)
        }
        #expect(try sandbox.readText(at: d1) == "D1")
        #expect(try sandbox.readText(at: d2) == "D2")

        // 3. Source replaced between `previewRename` and `applyRename` -> MUST refuse!
        let previewTarget = try sandbox.writeText("PREVIEW-ORIGINAL", at: "PreviewRace/item.txt")
        let previews = await service.previewRename(
            items: [FileItem(url: previewTarget)],
            rules: [.addAffix(prefix: "v2_", suffix: "", scope: .stemOnly)]
        )
        // External process replaces `item.txt` before `applyRename`
        try FileManager.default.removeItem(at: previewTarget)
        try Data("EXTERNAL-REPLACEMENT".utf8).write(to: previewTarget)

        await #expect(throws: FinderPlusError.self) {
            _ = try await service.applyRename(previewItems: previews)
        }
        #expect(try sandbox.readText(at: previewTarget) == "EXTERNAL-REPLACEMENT")
        #expect(!FileManager.default.fileExists(atPath: sandbox.url("PreviewRace/v2_item.txt").path))
    }

    // MARK: - P2-05: Atomic undoLastOperation(expectedRecordID:)

    @Test("P2-05: undoLastOperation(expectedRecordID:) atomically guards against undoing a newer operation")
    func atomicExpectedRecordIDUndo() async throws {
        let sandbox = try HardeningSandbox(prefix: "fp-p2-05")
        defer { sandbox.cleanup() }

        let ops = MergeFirstFileOperationsService(historyFileURL: sandbox.url("footprints.json"))
        let dir1 = try await ops.createFolder(named: "First", in: sandbox.rootURL)
        let dir2 = try await ops.createFolder(named: "Second", in: sandbox.rootURL)

        let history = await ops.operationHistory()
        #expect(history.count == 2)
        let id2 = history[0].id // newest
        let id1 = history[1].id // older

        // Stale toast ID (`id1`) MUST return `nil` and leave BOTH `First` and `Second` untouched!
        let staleResult = try await ops.undoLastOperation(expectedRecordID: id1)
        #expect(staleResult == nil)
        #expect(FileManager.default.fileExists(atPath: dir1.path))
        #expect(FileManager.default.fileExists(atPath: dir2.path))

        // Matching latest ID (`id2`) atomically undoes `Second`!
        let undone2 = try await ops.undoLastOperation(expectedRecordID: id2)
        #expect(undone2?.id == id2)
        #expect(undone2?.wasUndone == true)
        #expect(!FileManager.default.fileExists(atPath: dir2.path))
        #expect(FileManager.default.fileExists(atPath: dir1.path))

        // Now `id1` IS the latest undoable record -> succeeds!
        let undone1 = try await ops.undoLastOperation(expectedRecordID: id1)
        #expect(undone1?.id == id1)
        #expect(!FileManager.default.fileExists(atPath: dir1.path))
    }
}
