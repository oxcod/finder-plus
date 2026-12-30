import Foundation
import Darwin
import CryptoKit
import FinderPlusCore

/// Target descriptor for `deletePermanently(targets:)` supporting confirmation-time identity verification.
public struct PermanentDeleteTarget: Sendable, Hashable {
    public let url: URL
    public let expectedIdentity: FileIdentitySnapshot?
    public let expectedParentIdentity: FileIdentitySnapshot?

    public init(
        url: URL,
        expectedIdentity: FileIdentitySnapshot? = nil,
        expectedParentIdentity: FileIdentitySnapshot? = nil
    ) {
        self.url = url.standardizedFileURL
        self.expectedIdentity = expectedIdentity
        self.expectedParentIdentity = expectedParentIdentity
    }
}

/// Safe non-destructive Merge-First file operations engine with APFS Copy-on-Write instant clones
/// (`COPYFILE_ALL | COPYFILE_CLONE`), data-loss-proof Footprints undo manifests & `.replace` backup
/// restoration, streaming 256 KB checksums, Finder tags xattr sync, and `.DS_Store` stripping.
public struct MergeFirstFileOperationsService: FileOperationsServiceProtocol, Sendable {
    public let journal: FootprintsJournal
    var rollbackChildMoveHook: (@Sendable (_ stageURL: URL, _ stagedChildURL: URL) throws -> Void)?

    public init(journal: FootprintsJournal = FootprintsJournal()) {
        self.journal = journal
        self.rollbackChildMoveHook = nil
    }

    public init(historyFileURL: URL) {
        self.journal = FootprintsJournal(fileURL: historyFileURL)
        self.rollbackChildMoveHook = nil
    }

    // MARK: - Create & Rename

    public func createFolder(named name: String, in directory: URL) async throws -> URL {
        try POSIXFileHelpers.validateFilename(name)
        let dirURL = directory.standardizedFileURL
        guard let dirStat = POSIXFileHelpers.lstatInfo(at: dirURL), dirStat.isDirectory || dirStat.isSymlink else {
            if !FileManager.default.fileExists(atPath: dirURL.path) {
                throw FinderPlusError.itemNotFound(dirURL)
            }
            throw FinderPlusError.ioFailure("Destination \(dirURL.path) is not a directory")
        }

        let targetURL = dirURL.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        if POSIXFileHelpers.existsNoFollow(at: targetURL) {
            throw FinderPlusError.destinationAlreadyExists(targetURL)
        }

        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: false)
        } catch {
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: targetURL)
        }

        let manifestEntry = POSIXFileHelpers.captureManifestEntry(at: targetURL)
        let manifestComplete = (manifestEntry != nil)
        await journal.record(
            OperationRecord(
                kind: .createFolder,
                summary: "Created folder \"\(name)\"",
                resultURLs: [targetURL],
                isUndoable: manifestComplete
            ),
            createdManifest: manifestEntry.map { [$0] } ?? [],
            manifestComplete: manifestComplete
        )
        return targetURL
    }

    public func createFile(named name: String, template: NewFileTemplate, in directory: URL) async throws -> URL {
        try POSIXFileHelpers.validateFilename(name)
        let dirURL = directory.standardizedFileURL
        guard FileManager.default.fileExists(atPath: dirURL.path) else {
            throw FinderPlusError.itemNotFound(dirURL)
        }

        let targetURL = dirURL.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        if POSIXFileHelpers.existsNoFollow(at: targetURL) {
            throw FinderPlusError.destinationAlreadyExists(targetURL)
        }

        let data = Data(template.initialContents.utf8)
        do {
            try data.write(to: targetURL, options: .withoutOverwriting)
        } catch {
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: targetURL)
        }

        if template.makeExecutable {
            if Darwin.chmod(targetURL.path, mode_t(0o755)) != 0 {
                let err = errno
                throw FinderPlusError.ioFailure("chmod +x failed: \(String(cString: strerror(err)))")
            }
        }

        let manifestEntry = POSIXFileHelpers.captureManifestEntry(at: targetURL)
        let manifestComplete = (manifestEntry != nil)
        await journal.record(
            OperationRecord(
                kind: .createFile,
                summary: "Created file \"\(name)\"",
                resultURLs: [targetURL],
                isUndoable: manifestComplete
            ),
            createdManifest: manifestEntry.map { [$0] } ?? [],
            manifestComplete: manifestComplete
        )
        return targetURL
    }

    public func renameItem(at url: URL, to newName: String) async throws -> URL {
        try POSIXFileHelpers.validateFilename(newName)
        let srcURL = url.standardizedFileURL
        guard let srcStat = POSIXFileHelpers.lstatInfo(at: srcURL) else {
            throw FinderPlusError.itemNotFound(srcURL)
        }

        if srcURL.lastPathComponent == newName {
            return srcURL
        }

        let dstURL = srcURL
            .deletingLastPathComponent()
            .appendingPathComponent(newName, isDirectory: srcStat.isDirectory)
            .standardizedFileURL

        try POSIXFileHelpers.renameSingleItem(from: srcURL, to: dstURL)

        let destinationIdentity = FileIdentitySnapshot.capture(at: dstURL)
        let manifestComplete = (destinationIdentity != nil)
        let movedManifest = destinationIdentity.map {
            [MovedItemManifestEntry(sourceURL: srcURL, destinationURL: dstURL, destinationIdentity: $0)]
        } ?? []

        await journal.record(
            OperationRecord(
                kind: .rename,
                summary: "Renamed \"\(srcURL.lastPathComponent)\" to \"\(newName)\"",
                sourceURLs: [srcURL],
                resultURLs: [dstURL],
                urlPairs: [srcURL: dstURL],
                isUndoable: manifestComplete
            ),
            movedManifest: movedManifest,
            manifestComplete: manifestComplete
        )
        return dstURL
    }

    // MARK: - Non-Destructive Merge-First Copy, Move & Paste

    public func copyItems(
        from sources: [URL],
        to destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        try await executeTransfer(
            sources: sources,
            destinationDirectory: destinationDirectory,
            isMove: false,
            operationKind: .copy,
            conflictHandler: conflictHandler,
            progressHandler: progressHandler
        )
    }

    public func moveItems(
        from sources: [URL],
        to destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        try await executeTransfer(
            sources: sources,
            destinationDirectory: destinationDirectory,
            isMove: true,
            operationKind: .move,
            conflictHandler: conflictHandler,
            progressHandler: progressHandler
        )
    }

    public func executePaste(
        _ operation: ClipboardOperation,
        into destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        switch operation.mode {
        case .copy:
            return try await executeTransfer(
                sources: operation.sourceURLs,
                destinationDirectory: destinationDirectory,
                isMove: false,
                operationKind: .copy,
                conflictHandler: conflictHandler,
                progressHandler: progressHandler
            )
        case .cut:
            return try await executeTransfer(
                sources: operation.sourceURLs,
                destinationDirectory: destinationDirectory,
                isMove: true,
                operationKind: .cutPaste,
                conflictHandler: conflictHandler,
                progressHandler: progressHandler
            )
        }
    }

    public func duplicateItems(at urls: [URL]) async throws -> [URL] {
        guard !urls.isEmpty else { return [] }
        let standardized = urls.map(\.standardizedFileURL)
        for src in standardized {
            guard POSIXFileHelpers.existsNoFollow(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
        }

        let opID = UUID()
        var tracker = TransferTracker(
            id: opID,
            kind: .duplicate,
            totalFiles: max(1, standardized.count),
            totalBytes: 0,
            backupDirectory: journal.undoBackupDirectory(for: opID),
            progressHandler: nil
        )

        var duplicatedTopURLs: [URL] = []
        do {
            for src in standardized {
                try Task.checkCancellation()
                let parent = src.deletingLastPathComponent()
                let dst = POSIXFileHelpers.disambiguatedDuplicateURL(for: src, in: parent)
                try cloneTreeNonColliding(from: src, to: dst, dstParentFD: nil, tracker: &tracker)
                duplicatedTopURLs.append(dst)
                tracker.createdTopArtifacts.append(dst)
            }
        } catch {
            if tracker.hasCommittedMutations {
                let manifestComplete = !tracker.manifestCaptureFailed
                await journal.record(
                    OperationRecord(
                        id: opID,
                        kind: .duplicate,
                        summary: "Duplicated \(duplicatedTopURLs.count) item(s) (partial)",
                        sourceURLs: standardized,
                        resultURLs: tracker.createdTopArtifacts,
                        isUndoable: manifestComplete
                    ),
                    createdManifest: tracker.createdManifest,
                    manifestComplete: manifestComplete
                )
            }
            throw error
        }

        if tracker.hasCommittedMutations {
            let manifestComplete = !tracker.manifestCaptureFailed
            await journal.record(
                OperationRecord(
                    id: opID,
                    kind: .duplicate,
                    summary: "Duplicated \(duplicatedTopURLs.count) item(s)",
                    sourceURLs: standardized,
                    resultURLs: tracker.createdTopArtifacts,
                    isUndoable: manifestComplete
                ),
                createdManifest: tracker.createdManifest,
                manifestComplete: manifestComplete
            )
        }
        return duplicatedTopURLs
    }

    // MARK: - Trash, Permanent Delete & Symlinks

    public func trashItems(at urls: [URL]) async throws -> [TrashRecord] {
        guard !urls.isEmpty else { return [] }
        let fm = FileManager.default
        let standardized = urls.map(\.standardizedFileURL)

        for url in standardized {
            guard POSIXFileHelpers.existsNoFollow(at: url) else {
                throw FinderPlusError.itemNotFound(url)
            }
        }

        var records: [TrashRecord] = []
        records.reserveCapacity(standardized.count)
        var trashedManifest: [TrashedItemManifestEntry] = []
        trashedManifest.reserveCapacity(standardized.count)
        var manifestComplete = true

        do {
            for url in standardized {
                var resultingNSURL: NSURL?
                do {
                    try fm.trashItem(at: url, resultingItemURL: &resultingNSURL)
                } catch {
                    throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: url)
                }
                let trashedURL = (resultingNSURL as URL?)?.standardizedFileURL ?? url
                records.append(TrashRecord(originalURL: url, trashedURL: trashedURL))
                if let identity = FileIdentitySnapshot.capture(at: trashedURL) {
                    trashedManifest.append(TrashedItemManifestEntry(
                        originalURL: url,
                        trashedURL: trashedURL,
                        trashedIdentity: identity
                    ))
                } else {
                    manifestComplete = false
                }
            }
        } catch {
            if !records.isEmpty {
                await journal.record(
                    OperationRecord(
                        kind: .trash,
                        summary: "Moved \(records.count) item(s) to Trash (partial)",
                        sourceURLs: records.map(\.originalURL),
                        resultURLs: records.map(\.trashedURL),
                        trashRecords: records,
                        isUndoable: manifestComplete
                    ),
                    trashedManifest: trashedManifest,
                    manifestComplete: manifestComplete
                )
            }
            throw error
        }

        await journal.record(
            OperationRecord(
                kind: .trash,
                summary: "Moved \(records.count) item(s) to Trash",
                sourceURLs: standardized,
                resultURLs: records.map(\.trashedURL),
                trashRecords: records,
                isUndoable: manifestComplete
            ),
            trashedManifest: trashedManifest,
            manifestComplete: manifestComplete
        )
        return records
    }

    public func deletePermanently(at urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        let standardized = urls.map(\.standardizedFileURL)
        var targets: [PermanentDeleteTarget] = []
        targets.reserveCapacity(standardized.count)
        for url in standardized {
            guard let identity = FileIdentitySnapshot.capture(at: url) else {
                throw FinderPlusError.itemNotFound(url)
            }
            let parentIdentity = FileIdentitySnapshot.capture(at: url.deletingLastPathComponent())
            targets.append(PermanentDeleteTarget(
                url: url,
                expectedIdentity: identity,
                expectedParentIdentity: parentIdentity
            ))
        }
        try await deletePermanently(targets: targets)
    }

    public func deletePermanently(verifiedTargets: [VerifiedDeleteTarget]) async throws {
        guard !verifiedTargets.isEmpty else { return }
        let targets = verifiedTargets.map { target -> PermanentDeleteTarget in
            let expectedIdentity = FileIdentitySnapshot(
                device: target.deviceID,
                inode: target.inode,
                mode: target.fileType,
                size: 0,
                mtimeSec: 0,
                mtimeNsec: 0
            )
            let expectedParent: FileIdentitySnapshot?
            if let parentDev = target.parentDeviceID, let parentIno = target.parentInode {
                expectedParent = FileIdentitySnapshot(
                    device: parentDev,
                    inode: parentIno,
                    mode: UInt16(S_IFDIR),
                    size: 0,
                    mtimeSec: 0,
                    mtimeNsec: 0
                )
            } else {
                expectedParent = nil
            }
            return PermanentDeleteTarget(
                url: target.url,
                expectedIdentity: expectedIdentity,
                expectedParentIdentity: expectedParent
            )
        }
        try await deletePermanently(targets: targets)
    }

    public func deletePermanently(
        at urls: [URL],
        expectedIdentities: [URL: FileIdentitySnapshot]
    ) async throws {
        guard !urls.isEmpty else { return }
        let normalizedMap: [String: FileIdentitySnapshot] = Dictionary(
            expectedIdentities.map { (Self.normalizeMacOSRootPath($0.key.standardizedFileURL), $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )
        let targets = urls.map { rawURL -> PermanentDeleteTarget in
            let clean = rawURL.standardizedFileURL
            let expected = expectedIdentities[clean]
                ?? normalizedMap[Self.normalizeMacOSRootPath(clean)]
            return PermanentDeleteTarget(url: clean, expectedIdentity: expected)
        }
        try await deletePermanently(targets: targets)
    }

    public func deletePermanently(targets: [PermanentDeleteTarget]) async throws {
        guard !targets.isEmpty else { return }

        // Pre-validate every target's ancestor chain (no symlink ancestors!) and optional expected identity before deleting.
        var verifiedURLs: [URL] = []
        verifiedURLs.reserveCapacity(targets.count)
        for target in targets {
            try Task.checkCancellation()
            let clean = target.url.standardizedFileURL
            guard clean.path != "/" else {
                throw FinderPlusError.permissionDenied(clean)
            }
            let parentHandle = try Self.openDirectoryNoFollow(at: clean.deletingLastPathComponent())
            defer { Darwin.close(parentHandle.fd) }

            if let expectedParent = target.expectedParentIdentity {
                var parentSt = Darwin.stat()
                guard Darwin.fstat(parentHandle.fd, &parentSt) == 0,
                      expectedParent.matches(parentSt, verifyRegularFileMetadata: false) else {
                    throw FinderPlusError.ioFailure(
                        "Refusing permanent delete: parent directory of \"\(clean.lastPathComponent)\" changed before deletion."
                    )
                }
            }

            let name = clean.lastPathComponent
            var entrySt = Darwin.stat()
            if Darwin.fstatat(parentHandle.fd, name, &entrySt, AT_SYMLINK_NOFOLLOW) != 0 {
                let err = Darwin.errno
                if err == ENOENT {
                    throw FinderPlusError.itemNotFound(clean)
                }
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(clean)
                }
                throw FinderPlusError.ioFailure(
                    "Unable to inspect \"\(name)\" before permanent delete: \(String(cString: strerror(err)))"
                )
            }
            if let expected = target.expectedIdentity {
                guard expected.matches(entrySt, verifyRegularFileMetadata: false) else {
                    throw FinderPlusError.ioFailure(
                        "Refusing permanent delete: \"\(name)\" changed or was replaced before deletion."
                    )
                }
            }
            verifiedURLs.append(clean)
        }

        // Execute deletion strictly via verified directory FDs + `openat(..., O_DIRECTORY | O_NOFOLLOW)` + `unlinkat`.
        for target in targets {
            try Task.checkCancellation()
            let clean = target.url.standardizedFileURL
            let parentHandle = try Self.openDirectoryNoFollow(at: clean.deletingLastPathComponent())
            defer { Darwin.close(parentHandle.fd) }

            if let expectedParent = target.expectedParentIdentity {
                var parentSt = Darwin.stat()
                guard Darwin.fstat(parentHandle.fd, &parentSt) == 0,
                      expectedParent.matches(parentSt, verifyRegularFileMetadata: false) else {
                    throw FinderPlusError.ioFailure(
                        "Refusing permanent delete: parent directory of \"\(clean.lastPathComponent)\" changed before deletion."
                    )
                }
            }

            try Self.removeEntryRecursivelyFD(
                parentFD: parentHandle.fd,
                entryName: clean.lastPathComponent,
                entryURL: clean,
                expectedIdentity: target.expectedIdentity
            )
        }

        await journal.record(OperationRecord(
            kind: .permanentDelete,
            summary: "Permanently deleted \(verifiedURLs.count) item(s)",
            sourceURLs: verifiedURLs,
            isUndoable: false
        ))
    }

    public func createSymlink(at linkURL: URL, pointingTo destinationURL: URL) async throws {
        let link = linkURL.standardizedFileURL
        if POSIXFileHelpers.existsNoFollow(at: link) {
            throw FinderPlusError.destinationAlreadyExists(link)
        }
        do {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destinationURL)
        } catch {
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: link)
        }

        let manifestEntry = POSIXFileHelpers.captureManifestEntry(at: link)
        let manifestComplete = (manifestEntry != nil)
        await journal.record(
            OperationRecord(
                kind: .createSymlink,
                summary: "Created symlink \"\(link.lastPathComponent)\"",
                sourceURLs: [destinationURL],
                resultURLs: [link],
                isUndoable: manifestComplete
            ),
            createdManifest: manifestEntry.map { [$0] } ?? [],
            manifestComplete: manifestComplete
        )
    }

    // MARK: - Finder Tags & Symlink-Safe Permissions

    public func setFinderTags(_ tags: [FinderTag], for urls: [URL]) async throws {
        let xattrName = "com.apple.metadata:_kMDItemUserTags"
        let serializedLabels = tags.map(\.xattrRepresentation)
        let plistData: Data? = if tags.isEmpty {
            nil
        } else {
            try PropertyListSerialization.data(
                fromPropertyList: serializedLabels,
                format: .binary,
                options: 0
            )
        }

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            guard let stat = POSIXFileHelpers.lstatInfo(at: url) else {
                throw FinderPlusError.itemNotFound(url)
            }

            if !stat.isSymlink {
                try? (url as NSURL).setResourceValue(tags.map(\.name), forKey: .tagNamesKey)
            }

            if let plistData {
                let writeResult = plistData.withUnsafeBytes { rawBuf -> Int32 in
                    Darwin.setxattr(
                        url.path,
                        xattrName,
                        rawBuf.baseAddress,
                        plistData.count,
                        0,
                        XATTR_NOFOLLOW
                    )
                }
                if writeResult != 0 {
                    let err = errno
                    if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(url)
                    }
                    throw FinderPlusError.ioFailure("Failed to write Finder tags xattr: \(String(cString: strerror(err)))")
                }
            } else {
                let removeResult = Darwin.removexattr(url.path, xattrName, XATTR_NOFOLLOW)
                if removeResult != 0 && errno != ENOATTR {
                    let err = errno
                    if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(url)
                    }
                }
            }
        }
    }

    public func setPermissions(_ posixMode: UInt16, for url: URL) async throws {
        let target = url.standardizedFileURL
        guard let st = POSIXFileHelpers.lstatInfo(at: target) else {
            throw FinderPlusError.itemNotFound(target)
        }
        let masked = mode_t(posixMode & 0o7777)
        // Use `lchmod` on symlinks so symlink targets outside the folder are NEVER mutated!
        let rc = st.isSymlink
            ? Darwin.lchmod(target.path, masked)
            : Darwin.chmod(target.path, masked)
        if rc != 0 {
            let err = errno
            switch err {
            case ENOENT:
                throw FinderPlusError.itemNotFound(target)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(target)
            default:
                throw FinderPlusError.ioFailure("chmod failed: \(String(cString: strerror(err)))")
            }
        }
    }

    // MARK: - Zero-.DS_Store Stripper

    public func stripDSStoreFiles(in directory: URL, recursive: Bool) async throws -> Int {
        let dirURL = directory.standardizedFileURL
        guard let stat = POSIXFileHelpers.lstatInfo(at: dirURL), stat.isDirectory else {
            if !POSIXFileHelpers.existsNoFollow(at: dirURL) {
                throw FinderPlusError.itemNotFound(dirURL)
            }
            return 0
        }

        var removedCount = 0
        let rootDSStore = dirURL.appendingPathComponent(".DS_Store")
        if let dsStat = POSIXFileHelpers.lstatInfo(at: rootDSStore), dsStat.isRegularFile {
            if Darwin.unlink(rootDSStore.path) == 0 {
                removedCount += 1
            }
        }

        guard recursive else {
            return removedCount
        }

        let fm = FileManager.default
        if let enumerator = fm.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) {
            while let nextURL = enumerator.nextObject() as? URL {
                if let linkStat = POSIXFileHelpers.lstatInfo(at: nextURL), linkStat.isSymlink {
                    continue
                }
                if nextURL.lastPathComponent == ".DS_Store",
                   let itemStat = POSIXFileHelpers.lstatInfo(at: nextURL),
                   itemStat.isRegularFile {
                    if Darwin.unlink(nextURL.path) == 0 {
                        removedCount += 1
                    }
                }
            }
        }

        return removedCount
    }

    // MARK: - Streaming 256 KB Checksums (SHA-256, SHA-512, SHA-1, MD5, IEEE CRC32)

    public func computeChecksum(for url: URL, algorithm: ChecksumAlgorithm) async throws -> ChecksumResult {
        try Task.checkCancellation()
        let target = url.standardizedFileURL
        guard let stat = POSIXFileHelpers.lstatInfo(at: target) else {
            throw FinderPlusError.itemNotFound(target)
        }
        if stat.isDirectory && !stat.isSymlink {
            throw FinderPlusError.ioFailure("Cannot compute file checksum on directory \(target.lastPathComponent)")
        }
        if !stat.isRegularFile && !stat.isSymlink {
            throw FinderPlusError.ioFailure("Cannot compute file checksum on non-regular file \(target.lastPathComponent)")
        }

        // For symlinks, pre-verify resolved target via `stat` (without opening special devices/FIFOs).
        if stat.isSymlink {
            var resolvedStat = Darwin.stat()
            if Darwin.fstatat(AT_FDCWD, target.path, &resolvedStat, 0) != 0 {
                let err = Darwin.errno
                switch err {
                case ENOENT:
                    throw FinderPlusError.itemNotFound(target)
                case EACCES, EPERM:
                    throw FinderPlusError.permissionDenied(target)
                default:
                    throw FinderPlusError.ioFailure("Unable to stat symlink target \(target.lastPathComponent): \(String(cString: strerror(err)))")
                }
            }
            if (resolvedStat.st_mode & S_IFMT) == S_IFDIR {
                throw FinderPlusError.ioFailure("Cannot compute file checksum on directory \(target.lastPathComponent)")
            }
            if (resolvedStat.st_mode & S_IFMT) != S_IFREG {
                throw FinderPlusError.ioFailure("Cannot compute file checksum on non-regular file \(target.lastPathComponent)")
            }
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        // Open with `O_NONBLOCK` so a concurrently swapped FIFO can never block `open(2)`.
        // When `lstat` confirmed a regular file, also pass `O_NOFOLLOW` to block symlink swap races.
        let openFlags: Int32 = stat.isSymlink
            ? (O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            : (O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        let fd = Darwin.open(target.path, openFlags)
        if fd < 0 {
            let err = Darwin.errno
            switch err {
            case ENOENT:
                throw FinderPlusError.itemNotFound(target)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(target)
            case ELOOP:
                throw FinderPlusError.ioFailure("Refusing checksum: \"\(target.lastPathComponent)\" was replaced by a symbolic link.")
            default:
                throw FinderPlusError.ioFailure("Unable to open \(target.lastPathComponent): \(String(cString: strerror(err)))")
            }
        }
        defer { Darwin.close(fd) }

        // Immediately verify via `fstat(fd)` that the opened descriptor is a genuine regular file (`S_IFREG`)!
        var fdStat = Darwin.stat()
        guard Darwin.fstat(fd, &fdStat) == 0 else {
            throw FinderPlusError.ioFailure("fstat failed on \(target.lastPathComponent): \(String(cString: strerror(Darwin.errno)))")
        }
        guard (fdStat.st_mode & S_IFMT) == S_IFREG else {
            throw FinderPlusError.ioFailure("Cannot compute file checksum on non-regular file \(target.lastPathComponent)")
        }

        // Clear `O_NONBLOCK` now that `S_IFREG` is verified so reads follow standard regular-file semantics.
        let currentFlags = Darwin.fcntl(fd, F_GETFL)
        if currentFlags >= 0 && (currentFlags & O_NONBLOCK) != 0 {
            _ = Darwin.fcntl(fd, F_SETFL, currentFlags & ~O_NONBLOCK)
        }

        let chunkSize = 256 * 1024 // 256 KB streaming buffer
        let rawBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { rawBuffer.deallocate() }

        var totalBytes: Int64 = 0

        let hexDigest: String
        switch algorithm {
        case .sha256:
            var hasher = SHA256()
            while true {
                try Task.checkCancellation()
                let bytesRead = Darwin.read(fd, rawBuffer.baseAddress, chunkSize)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw FinderPlusError.ioFailure("Read failure: \(String(cString: strerror(errno)))")
                }
                if bytesRead == 0 { break }
                totalBytes += Int64(bytesRead)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawBuffer.baseAddress, count: bytesRead))
            }
            hexDigest = Self.hexString(from: hasher.finalize())

        case .sha512:
            var hasher = SHA512()
            while true {
                try Task.checkCancellation()
                let bytesRead = Darwin.read(fd, rawBuffer.baseAddress, chunkSize)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw FinderPlusError.ioFailure("Read failure: \(String(cString: strerror(errno)))")
                }
                if bytesRead == 0 { break }
                totalBytes += Int64(bytesRead)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawBuffer.baseAddress, count: bytesRead))
            }
            hexDigest = Self.hexString(from: hasher.finalize())

        case .sha1:
            var hasher = Insecure.SHA1()
            while true {
                try Task.checkCancellation()
                let bytesRead = Darwin.read(fd, rawBuffer.baseAddress, chunkSize)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw FinderPlusError.ioFailure("Read failure: \(String(cString: strerror(errno)))")
                }
                if bytesRead == 0 { break }
                totalBytes += Int64(bytesRead)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawBuffer.baseAddress, count: bytesRead))
            }
            hexDigest = Self.hexString(from: hasher.finalize())

        case .md5:
            var hasher = Insecure.MD5()
            while true {
                try Task.checkCancellation()
                let bytesRead = Darwin.read(fd, rawBuffer.baseAddress, chunkSize)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw FinderPlusError.ioFailure("Read failure: \(String(cString: strerror(errno)))")
                }
                if bytesRead == 0 { break }
                totalBytes += Int64(bytesRead)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawBuffer.baseAddress, count: bytesRead))
            }
            hexDigest = Self.hexString(from: hasher.finalize())

        case .crc32:
            var crc = IEEECRC32()
            while true {
                try Task.checkCancellation()
                let bytesRead = Darwin.read(fd, rawBuffer.baseAddress, chunkSize)
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    throw FinderPlusError.ioFailure("Read failure: \(String(cString: strerror(errno)))")
                }
                if bytesRead == 0 { break }
                totalBytes += Int64(bytesRead)
                crc.update(UnsafeRawBufferPointer(start: rawBuffer.baseAddress, count: bytesRead))
            }
            hexDigest = crc.finalizeHex()
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        return ChecksumResult(
            url: target,
            algorithm: algorithm,
            hexDigest: hexDigest,
            byteCount: totalBytes,
            durationMilliseconds: elapsedMs
        )
    }

    // MARK: - Footprints History & Undo

    public func operationHistory() async -> [OperationRecord] {
        await journal.history()
    }

    public func undoLastOperation() async throws -> OperationRecord? {
        try await journal.undoLastOperation()
    }

    /// Atomically verifies `expectedRecordID` matches the latest undoable record and reverses it.
    public func undoLastOperation(expectedRecordID: UUID?) async throws -> OperationRecord? {
        try await journal.undoLastOperation(expectedRecordID: expectedRecordID)
    }

    // MARK: - Private Merge-First Transfer Engine

    private struct VerifiedDirectoryFD {
        let fd: Int32
        let pathURL: URL
        let normalizedPath: String
        let device: dev_t
        let inode: ino_t
    }

    private struct TransferTracker {
        let id: UUID
        let kind: FileOperationKind
        var completedFiles: Int = 0
        let totalFiles: Int
        var completedBytes: Int64 = 0
        let totalBytes: Int64
        let startNs: UInt64 = DispatchTime.now().uptimeNanoseconds
        let backupDirectory: URL
        var nextBackupSlot: Int = 0
        let progressHandler: (@Sendable (FileOperationProgress) -> Void)?
        var lastProgressReportNs: UInt64 = 0
        var lastReportedBytes: Int64 = 0
        var cachedWorkloadBySource: [URL: (fileCount: Int, byteCount: Int64)] = [:]

        var stickyDirectoryResolution: ConflictResolution?
        var stickyFileResolution: ConflictResolution?

        /// Top-level newly created items (for `OperationRecord.resultURLs` display; NEVER contains pre-existing merge target folders!).
        var createdTopArtifacts: [URL] = []
        /// Exact `(dev, inode, size, mtime)` manifest of every newly created file, symlink, and directory.
        var createdManifest: [CreatedArtifactManifestEntry] = []
        /// Displaced destination originals preserved inside `UndoBackups/<opID>/...` on `.replace`.
        var replacedBackups: [ReplacedItemBackupEntry] = []
        /// `originalSourceURL -> finalDestinationURL` pairs for safe undo of moves / cut-pastes.
        var movedPairs: [URL: URL] = [:]
        /// Exact post-move destination identity recorded for each item in `movedPairs`.
        var movedDestinationIdentities: [URL: FileIdentitySnapshot] = [:]
        /// Empty source directories removed during `.merge` moves so Undo restores them with original metadata.
        var removedSourceDirectories: [RemovedDirectoryManifestEntry] = []
        /// Set to `true` if any created/moved artifact's identity capture failed (marks journal record non-undoable).
        var manifestCaptureFailed: Bool = false

        mutating func recordCreatedArtifact(at url: URL) {
            if let entry = POSIXFileHelpers.captureManifestEntry(at: url) {
                createdManifest.append(entry)
            } else {
                manifestCaptureFailed = true
            }
        }

        mutating func recordMovedPair(from src: URL, to dst: URL) {
            let cleanSrc = src.standardizedFileURL
            let cleanDst = dst.standardizedFileURL
            movedPairs[cleanSrc] = cleanDst
            if let snapshot = FileIdentitySnapshot.capture(at: cleanDst) {
                movedDestinationIdentities[cleanSrc] = snapshot
            } else {
                manifestCaptureFailed = true
            }
        }

        mutating func removeMovedPair(for origSrc: URL) {
            movedPairs.removeValue(forKey: origSrc)
            movedDestinationIdentities.removeValue(forKey: origSrc)
        }

        var movedManifestEntries: [MovedItemManifestEntry] {
            var list: [MovedItemManifestEntry] = []
            list.reserveCapacity(movedPairs.count)
            for (src, dst) in movedPairs {
                if let identity = movedDestinationIdentities[src] {
                    list.append(MovedItemManifestEntry(
                        sourceURL: src,
                        destinationURL: dst,
                        destinationIdentity: identity
                    ))
                }
            }
            return list
        }

        var hasCommittedMutations: Bool {
            !createdManifest.isEmpty
                || !movedPairs.isEmpty
                || !replacedBackups.isEmpty
                || !removedSourceDirectories.isEmpty
        }

        static let minProgressIntervalNs: UInt64 = 50_000_000 // 50 ms (~20 Hz max)
        static let minProgressByteDelta: Int64 = 4 * 1024 * 1024 // 4 MB

        mutating func report(currentItemURL: URL?, force: Bool = false) {
            guard let progressHandler else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if !force && lastProgressReportNs != 0 {
                let elapsedSinceLast = nowNs >= lastProgressReportNs ? (nowNs - lastProgressReportNs) : 0
                let byteDelta = completedBytes - lastReportedBytes
                if elapsedSinceLast < Self.minProgressIntervalNs && byteDelta < Self.minProgressByteDelta {
                    return
                }
            }
            lastProgressReportNs = nowNs
            lastReportedBytes = completedBytes
            let elapsedSeconds = max(0.000_1, Double(nowNs - startNs) / 1_000_000_000.0)
            let rate = completedBytes > 0 ? Double(completedBytes) / elapsedSeconds : nil
            progressHandler(FileOperationProgress(
                id: id,
                kind: kind,
                completedFiles: completedFiles,
                totalFiles: totalFiles,
                completedBytes: completedBytes,
                totalBytes: totalBytes,
                currentItemURL: currentItemURL,
                bytesPerSecond: rate
            ))
        }
    }

    private func executeTransfer(
        sources: [URL],
        destinationDirectory: URL,
        isMove: Bool,
        operationKind: FileOperationKind,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        guard !sources.isEmpty else { return [] }

        let dstDir = destinationDirectory.standardizedFileURL
        guard FileManager.default.fileExists(atPath: dstDir.path) else {
            throw FinderPlusError.itemNotFound(dstDir)
        }
        let canonicalDstDir = dstDir.resolvingSymlinksInPath().standardizedFileURL

        // Pin destination directory via verified FD so ancestor symlink swaps during conflict prompts are caught!
        let dstDirHandle = try Self.openTransferDirectoryHandle(at: dstDir, canonicalURL: canonicalDstDir)
        defer { Darwin.close(dstDirHandle.fd) }

        let standardizedSources = sources.map(\.standardizedFileURL)

        // Pre-flight validation: ensure every source exists AND guard against copying/moving a folder into itself or its descendant!
        var sourceStats: [POSIXFileHelpers.StatMetadata] = []
        sourceStats.reserveCapacity(standardizedSources.count)
        for src in standardizedSources {
            try Task.checkCancellation()
            guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
            if srcStat.isDirectory && !srcStat.isSymlink {
                let canonicalSrc = src.resolvingSymlinksInPath().standardizedFileURL
                let srcPrefix = canonicalSrc.path.hasSuffix("/") ? canonicalSrc.path : canonicalSrc.path + "/"
                if canonicalDstDir.path == canonicalSrc.path || canonicalDstDir.path.hasPrefix(srcPrefix) {
                    throw FinderPlusError.ioFailure(
                        "Cannot \(isMove ? "move" : "copy") folder \"\(src.lastPathComponent)\" into itself or one of its subfolders."
                    )
                }
            }
            sourceStats.append(srcStat)
        }

        let opID = UUID()
        var totalFiles = max(1, standardizedSources.count)
        var totalBytes: Int64 = 0
        var cachedWorkloadBySource: [URL: (fileCount: Int, byteCount: Int64)] = [:]

        // P1-30: Skip workload scans completely when `progressHandler == nil`; for moves on the same volume
        // without collisions, use an O(1) fast-path estimate instead of recursively walking the directory tree!
        if progressHandler != nil {
            var estimatedFiles = 0
            var estimatedBytes: Int64 = 0
            for (src, srcStat) in zip(standardizedSources, sourceStats) {
                try Task.checkCancellation()
                let isDir = srcStat.isDirectory && !srcStat.isSymlink
                let targetURL = dstDir.appendingPathComponent(src.lastPathComponent, isDirectory: isDir).standardizedFileURL
                let sameVolumeFastMove = isMove
                    && srcStat.device == dstDirHandle.device
                    && !POSIXFileHelpers.existsNoFollow(at: targetURL)
                if sameVolumeFastMove {
                    let fastEst = (fileCount: 1, byteCount: srcStat.isRegularFile ? srcStat.size : 0)
                    cachedWorkloadBySource[src] = fastEst
                    estimatedFiles += fastEst.fileCount
                    estimatedBytes += fastEst.byteCount
                } else {
                    let est = try estimateWorkload(for: [src])
                    cachedWorkloadBySource[src] = est
                    estimatedFiles += est.fileCount
                    estimatedBytes += est.byteCount
                }
            }
            totalFiles = max(1, estimatedFiles)
            totalBytes = estimatedBytes
        }

        var tracker = TransferTracker(
            id: opID,
            kind: operationKind,
            totalFiles: totalFiles,
            totalBytes: totalBytes,
            backupDirectory: journal.undoBackupDirectory(for: opID),
            progressHandler: progressHandler,
            cachedWorkloadBySource: cachedWorkloadBySource
        )
        tracker.report(currentItemURL: standardizedSources.first, force: true)

        var topLevelResults: [URL] = []
        topLevelResults.reserveCapacity(standardizedSources.count)

        func commitJournalIfNeeded(partial: Bool) async {
            guard tracker.hasCommittedMutations else { return }
            let suffix = partial ? " (partial)" : ""
            let count = max(1, topLevelResults.count)
            let summary: String = if isMove {
                "\(operationKind == .cutPaste ? "Cut & pasted" : "Moved") \(count) item(s) to \"\(dstDir.lastPathComponent)\"\(suffix)"
            } else {
                "Copied \(count) item(s) to \"\(dstDir.lastPathComponent)\"\(suffix)"
            }
            let movedManifest = tracker.movedManifestEntries
            let manifestComplete = !tracker.manifestCaptureFailed
                && (movedManifest.count == tracker.movedPairs.count)
            await journal.record(
                OperationRecord(
                    id: opID,
                    kind: operationKind,
                    summary: summary,
                    sourceURLs: standardizedSources,
                    resultURLs: tracker.createdTopArtifacts,
                    urlPairs: tracker.movedPairs,
                    isUndoable: manifestComplete
                ),
                createdManifest: tracker.createdManifest,
                replacedBackups: tracker.replacedBackups,
                movedManifest: movedManifest,
                removedSourceDirectories: tracker.removedSourceDirectories,
                manifestComplete: manifestComplete
            )
        }

        do {
            for (idx, src) in standardizedSources.enumerated() {
                try Task.checkCancellation()
                try Self.verifyTransferDirectoryHandle(dstDirHandle)
                let srcParent = src.deletingLastPathComponent().standardizedFileURL

                // Same-folder Paste / Move / Copy handling:
                if srcParent.resolvingSymlinksInPath().path == canonicalDstDir.path {
                    if isMove {
                        topLevelResults.append(src)
                        continue
                    } else {
                        let disambiguatedDst = POSIXFileHelpers.disambiguatedDuplicateURL(for: src, in: dstDir)
                        try cloneTreeNonColliding(from: src, to: disambiguatedDst, dstParentFD: dstDirHandle.fd, tracker: &tracker)
                        tracker.createdTopArtifacts.append(disambiguatedDst)
                        topLevelResults.append(disambiguatedDst)
                        continue
                    }
                }

                let srcParentHandle = try Self.openTransferDirectoryHandle(
                    at: srcParent,
                    canonicalURL: srcParent.resolvingSymlinksInPath().standardizedFileURL
                )
                defer { Darwin.close(srcParentHandle.fd) }

                let srcStat = POSIXFileHelpers.lstatInfo(at: src)
                let isDir = (srcStat?.isDirectory ?? false) && !(srcStat?.isSymlink ?? false)
                let targetURL = dstDir.appendingPathComponent(src.lastPathComponent, isDirectory: isDir).standardizedFileURL
                let remainingHint = max(0, standardizedSources.count - idx - 1)

                if let finalURL = try await transferNode(
                    from: src,
                    srcParentHandle: srcParentHandle,
                    to: targetURL,
                    dstParentHandle: dstDirHandle,
                    isMove: isMove,
                    remainingHint: remainingHint,
                    conflictHandler: conflictHandler,
                    tracker: &tracker
                ) {
                    topLevelResults.append(finalURL)
                }
            }
        } catch {
            await commitJournalIfNeeded(partial: true)
            throw error
        }

        tracker.report(currentItemURL: nil, force: true)
        await commitJournalIfNeeded(partial: false)

        return topLevelResults
    }

    private func transferNode(
        from src: URL,
        srcParentHandle: VerifiedDirectoryFD,
        to dst: URL,
        dstParentHandle: VerifiedDirectoryFD,
        isMove: Bool,
        remainingHint: Int,
        conflictHandler: ConflictHandler?,
        tracker: inout TransferTracker
    ) async throws -> URL? {
        try Task.checkCancellation()
        try Self.verifyTransferDirectoryHandle(dstParentHandle)
        try Self.verifyTransferDirectoryHandle(srcParentHandle)

        let srcName = src.lastPathComponent
        let dstName = dst.lastPathComponent

        guard let initialSrcStat = Self.fstatatMetadata(parentFD: srcParentHandle.fd, name: srcName) else {
            throw FinderPlusError.itemNotFound(src)
        }

        // Fast path: No collision at `dst`!
        guard let initialDstStat = Self.fstatatMetadata(parentFD: dstParentHandle.fd, name: dstName) else {
            if isMove {
                try moveNonColliding(from: src, to: dst, srcStat: initialSrcStat, tracker: &tracker)
                tracker.recordMovedPair(from: src, to: dst)
            } else {
                try cloneTreeNonColliding(from: src, to: dst, dstParentFD: dstParentHandle.fd, tracker: &tracker)
                tracker.createdTopArtifacts.append(dst)
            }
            return dst
        }

        let initialSrcIsRealDir = initialSrcStat.isDirectory && !initialSrcStat.isSymlink
            && !POSIXFileHelpers.isPackageURL(src, isDirectory: true)
        let initialDstIsRealDir = initialDstStat.isDirectory && !initialDstStat.isSymlink
            && !POSIXFileHelpers.isPackageURL(dst, isDirectory: true)
        let initialIsDirConflict = initialSrcIsRealDir && initialDstIsRealDir

        let chosenResolution = await resolveConflict(
            src: src,
            srcStat: initialSrcStat,
            dst: dst,
            dstStat: initialDstStat,
            isDirectoryConflict: initialIsDirConflict,
            remainingHint: remainingHint,
            conflictHandler: conflictHandler,
            tracker: &tracker
        )

        // Honor `.skip` immediately — even if `dst` disappeared while the conflict dialog was open,
        // choosing Skip must NEVER execute a copy or move!
        if chosenResolution == .skip {
            return nil
        }

        // TOCTOU re-verification after `await conflictHandler` suspension:
        // Re-verify BOTH parent directory FD chains first to catch ancestor symlink swaps!
        try Self.verifyTransferDirectoryHandle(dstParentHandle)
        try Self.verifyTransferDirectoryHandle(srcParentHandle)

        guard let srcStat = Self.fstatatMetadata(parentFD: srcParentHandle.fd, name: srcName) else {
            throw FinderPlusError.itemNotFound(src)
        }
        guard srcStat.isSameInode(as: initialSrcStat) else {
            throw FinderPlusError.ioFailure("Source item \"\(srcName)\" changed while resolving conflict.")
        }

        guard let dstStat = Self.fstatatMetadata(parentFD: dstParentHandle.fd, name: dstName) else {
            // Destination was removed while awaiting user decision — parent chain is still verified, proceed safely!
            if isMove {
                try moveNonColliding(from: src, to: dst, srcStat: srcStat, tracker: &tracker)
                tracker.recordMovedPair(from: src, to: dst)
            } else {
                try cloneTreeNonColliding(from: src, to: dst, dstParentFD: dstParentHandle.fd, tracker: &tracker)
                tracker.createdTopArtifacts.append(dst)
            }
            return dst
        }

        if !dstStat.isSameInode(as: initialDstStat) && chosenResolution == .replace {
            throw FinderPlusError.ioFailure("Destination item \"\(dstName)\" changed while resolving conflict.")
        }

        let srcIsRealDir = srcStat.isDirectory && !srcStat.isSymlink
            && !POSIXFileHelpers.isPackageURL(src, isDirectory: true)
        let dstIsRealDir = dstStat.isDirectory && !dstStat.isSymlink
            && !POSIXFileHelpers.isPackageURL(dst, isDirectory: true)
        let isDirectoryConflict = srcIsRealDir && dstIsRealDir

        switch chosenResolution {
        case .skip:
            return nil

        case .keepBoth:
            let disambiguated = POSIXFileHelpers.disambiguatedKeepBothURL(for: dst)
            if isMove {
                try moveNonColliding(from: src, to: disambiguated, srcStat: srcStat, tracker: &tracker)
                tracker.recordMovedPair(from: src, to: disambiguated)
            } else {
                try cloneTreeNonColliding(from: src, to: disambiguated, dstParentFD: dstParentHandle.fd, tracker: &tracker)
                tracker.createdTopArtifacts.append(disambiguated)
            }
            return disambiguated

        case .replace:
            try replaceDestinationJournaled(
                from: src,
                at: dst,
                dstParentFD: dstParentHandle.fd,
                isMove: isMove,
                tracker: &tracker
            )
            if isMove {
                tracker.recordMovedPair(from: src, to: dst)
            } else if !tracker.createdTopArtifacts.contains(dst) {
                tracker.createdTopArtifacts.append(dst)
            }
            return dst

        case .merge:
            guard isDirectoryConflict else {
                // Safety fallback: never overwrite a non-directory with `.merge` — disambiguate instead.
                let disambiguated = POSIXFileHelpers.disambiguatedKeepBothURL(for: dst)
                if isMove {
                    try moveNonColliding(from: src, to: disambiguated, srcStat: srcStat, tracker: &tracker)
                    tracker.recordMovedPair(from: src, to: disambiguated)
                } else {
                    try cloneTreeNonColliding(from: src, to: disambiguated, dstParentFD: dstParentHandle.fd, tracker: &tracker)
                    tracker.createdTopArtifacts.append(disambiguated)
                }
                return disambiguated
            }

            // Pin both `src` and `dst` directories via `openat(..., O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`
            // and verify `fstat` matches `(dev, ino)` so ancestor/directory symlink swaps during nested prompts are caught!
            let srcDirHandle = try Self.openChildDirectoryNoFollow(
                parent: srcParentHandle,
                childName: srcName,
                childURL: src,
                expectedStat: srcStat
            )
            defer { Darwin.close(srcDirHandle.fd) }

            let dstDirHandle = try Self.openChildDirectoryNoFollow(
                parent: dstParentHandle,
                childName: dstName,
                childURL: dst,
                expectedStat: dstStat
            )
            defer { Darwin.close(dstDirHandle.fd) }

            // Capture original source directory metadata BEFORE merging children (for P1-24 Undo restoration).
            let capturedSourceDirMetadata = isMove ? RemovedDirectoryManifestEntry.capture(at: src) : nil

            // NON-DESTRUCTIVE RECURSIVE FOLDER MERGE:
            // NEVER delete `dst` and NEVER record pre-existing `dst` in `createdManifest`!
            let childNames = try Self.listDirectoryEntryNames(dirFD: srcDirHandle.fd, dirURL: src)
                .sorted()

            for (childIdx, childName) in childNames.enumerated() {
                try Self.verifyTransferDirectoryHandle(dstDirHandle)
                try Self.verifyTransferDirectoryHandle(srcDirHandle)

                let childStat = Self.fstatatMetadata(parentFD: srcDirHandle.fd, name: childName)
                let childIsDir = (childStat?.isDirectory ?? false) && !(childStat?.isSymlink ?? false)
                let srcChild = src.appendingPathComponent(childName, isDirectory: childIsDir).standardizedFileURL
                let dstChild = dst.appendingPathComponent(childName, isDirectory: childIsDir).standardizedFileURL
                let childRemaining = remainingHint + max(0, childNames.count - childIdx - 1)
                _ = try await transferNode(
                    from: srcChild,
                    srcParentHandle: srcDirHandle,
                    to: dstChild,
                    dstParentHandle: dstDirHandle,
                    isMove: isMove,
                    remainingHint: childRemaining,
                    conflictHandler: conflictHandler,
                    tracker: &tracker
                )
            }

            // If moving, verify `src` and atomically `unlinkat(..., AT_REMOVEDIR)`.
            // Succeeds ONLY when completely empty (`ENOTEMPTY` safely leaves skipped files!).
            if isMove {
                try Self.verifyTransferDirectoryHandle(srcParentHandle)
                guard let currentSrcStat = Self.fstatatMetadata(parentFD: srcParentHandle.fd, name: srcName),
                      currentSrcStat.isSameInode(as: srcStat),
                      currentSrcStat.isDirectory && !currentSrcStat.isSymlink else {
                    return dst
                }
                if Darwin.unlinkat(srcParentHandle.fd, srcName, AT_REMOVEDIR) == 0 {
                    if let meta = capturedSourceDirMetadata {
                        tracker.removedSourceDirectories.append(meta)
                    } else {
                        tracker.removedSourceDirectories.append(RemovedDirectoryManifestEntry(
                            url: src,
                            posixMode: UInt16(srcStat.mode & 0o7777),
                            mtimeSec: srcStat.mtimeSec,
                            mtimeNsec: srcStat.mtimeNsec
                        ))
                    }
                } else {
                    let err = Darwin.errno
                    if err == ENOTEMPTY || err == EEXIST || err == ENOENT {
                        // Skipped/unmoved children remain safely inside `src` (or already gone).
                    } else if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(src)
                    } else {
                        throw FinderPlusError.ioFailure(
                            "Failed to remove empty source directory \"\(srcName)\": \(String(cString: strerror(err)))"
                        )
                    }
                }
            }

            return dst
        }
    }

    private func resolveConflict(
        src: URL,
        srcStat: POSIXFileHelpers.StatMetadata,
        dst: URL,
        dstStat: POSIXFileHelpers.StatMetadata,
        isDirectoryConflict: Bool,
        remainingHint: Int,
        conflictHandler: ConflictHandler?,
        tracker: inout TransferTracker
    ) async -> ConflictResolution {
        if isDirectoryConflict, let stickyDir = tracker.stickyDirectoryResolution {
            return stickyDir
        }
        if !isDirectoryConflict, let stickyFile = tracker.stickyFileResolution {
            return stickyFile
        }

        guard let conflictHandler else {
            return isDirectoryConflict ? .merge : .keepBoth
        }

        let conflict = FileConflict(
            sourceURL: src,
            destinationURL: dst,
            isDirectoryConflict: isDirectoryConflict,
            sourceSize: srcStat.size,
            destinationSize: dstStat.size,
            sourceModificationDate: srcStat.modificationDate,
            destinationModificationDate: dstStat.modificationDate,
            remainingConflictsCount: remainingHint
        )
        let decision = await conflictHandler(conflict)
        if decision.applyToAll {
            if isDirectoryConflict {
                tracker.stickyDirectoryResolution = decision.resolution
                if decision.resolution != .merge {
                    tracker.stickyFileResolution = decision.resolution
                }
            } else {
                tracker.stickyFileResolution = decision.resolution
            }
        }
        return decision.resolution
    }

    // MARK: - APFS CoW File & Tree Cloning (`Darwin.copyfile` with `COPYFILE_ALL | COPYFILE_CLONE`)

    private func cloneTreeNonColliding(
        from src: URL,
        to dst: URL,
        dstParentFD: Int32?,
        tracker: inout TransferTracker
    ) throws {
        try Task.checkCancellation()
        guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
            throw FinderPlusError.itemNotFound(src)
        }

        let fm = FileManager.default
        if srcStat.isSymlink {
            let linkTarget = try fm.destinationOfSymbolicLink(atPath: src.path)
            if Darwin.symlink(linkTarget, dst.path) != 0 {
                throw FinderPlusError.ioFailure("symlink failed: \(String(cString: strerror(errno)))")
            }
            tracker.recordCreatedArtifact(at: dst)
            tracker.completedFiles += 1
            tracker.report(currentItemURL: src)
            return
        }

        if srcStat.isDirectory {
            // Create destination directory with `0o700` first so restrictive source modes (e.g. `0o555`)
            // never block populating child entries, then restore `srcStat.mode & 0o7777` afterward!
            if Darwin.mkdir(dst.path, mode_t(0o700)) != 0 {
                let err = errno
                switch err {
                case EEXIST:
                    throw FinderPlusError.destinationAlreadyExists(dst)
                case EACCES, EPERM:
                    throw FinderPlusError.permissionDenied(dst)
                default:
                    throw FinderPlusError.ioFailure("mkdir failed for \(dst.lastPathComponent): \(String(cString: strerror(err)))")
                }
            }

            let createdDirFD: Int32
            if let dstParentFD {
                createdDirFD = Darwin.openat(dstParentFD, dst.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            } else {
                createdDirFD = Darwin.open(dst.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            defer {
                if createdDirFD >= 0 {
                    Darwin.close(createdDirFD)
                }
            }

            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
                    .map(\.standardizedFileURL)
            } catch {
                // Record the created dir before throwing so mid-batch partial undo can still `rmdir` it.
                tracker.recordCreatedArtifact(at: dst)
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: src)
            }

            do {
                for child in children {
                    try Task.checkCancellation()
                    let childStat = POSIXFileHelpers.lstatInfo(at: child)
                    let childIsDir = (childStat?.isDirectory ?? false) && !(childStat?.isSymlink ?? false)
                    let dstChild = dst.appendingPathComponent(child.lastPathComponent, isDirectory: childIsDir).standardizedFileURL
                    try cloneTreeNonColliding(
                        from: child,
                        to: dstChild,
                        dstParentFD: createdDirFD >= 0 ? createdDirFD : nil,
                        tracker: &tracker
                    )
                }
            } catch {
                tracker.recordCreatedArtifact(at: dst)
                throw error
            }

            _ = Darwin.chmod(dst.path, srcStat.mode & 0o7777)
            tracker.recordCreatedArtifact(at: dst)
            return
        }

        try cloneSingleFile(from: src, to: dst, dstParentFD: dstParentFD, fileSize: srcStat.size, tracker: &tracker)
        tracker.recordCreatedArtifact(at: dst)
    }

    private func cloneSingleFile(
        from src: URL,
        to dst: URL,
        dstParentFD: Int32?,
        fileSize: Int64,
        tracker: inout TransferTracker
    ) throws {
        try Task.checkCancellation()

        let dstParentURL = dst.deletingLastPathComponent().standardizedFileURL
        let dstName = dst.lastPathComponent

        let openedLocalFD: Int32
        let dirFD: Int32
        if let dstParentFD {
            openedLocalFD = -1
            dirFD = dstParentFD
        } else {
            openedLocalFD = Darwin.open(dstParentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if openedLocalFD < 0 {
                let err = Darwin.errno
                switch err {
                case ENOENT:
                    throw FinderPlusError.itemNotFound(dstParentURL)
                case EACCES, EPERM:
                    throw FinderPlusError.permissionDenied(dstParentURL)
                default:
                    throw FinderPlusError.ioFailure("Unable to open destination directory \(dstParentURL.lastPathComponent): \(String(cString: strerror(err)))")
                }
            }
            dirFD = openedLocalFD
        }
        defer {
            if openedLocalFD >= 0 {
                Darwin.close(openedLocalFD)
            }
        }

        // Fast pre-check so we never spend time copying into a temp file when `dst` already exists.
        var existingDstStat = Darwin.stat()
        if Darwin.fstatat(dirFD, dstName, &existingDstStat, AT_SYMLINK_NOFOLLOW) == 0 {
            throw FinderPlusError.destinationAlreadyExists(dst)
        }

        // Copy into an exclusively created unique temp file in the SAME destination directory (preserving APFS CoW!),
        // then publish atomically via `renameatx_np(..., RENAME_EXCL)` so failures NEVER touch an arbitrary `dst`!
        let tempName = ".fp-copy-tmp-\(UUID().uuidString)"
        let tempURL = dstParentURL.appendingPathComponent(tempName, isDirectory: false).standardizedFileURL

        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_EXCL)
        let state = copyfile_state_alloc()
        defer { _ = copyfile_state_free(state) }

        let baseBytesBeforeFile = tracker.completedBytes

        final class CallbackContext {
            let fileURL: URL
            var lastReportNs: UInt64 = 0
            var lastReportedCopied: Int64 = 0
            let reportDelta: (Int64, URL) -> Void

            init(fileURL: URL, reportDelta: @escaping (Int64, URL) -> Void) {
                self.fileURL = fileURL
                self.reportDelta = reportDelta
            }
        }

        let id = tracker.id
        let kind = tracker.kind
        let completedFilesSnapshot = tracker.completedFiles
        let totalFiles = tracker.totalFiles
        let totalBytes = tracker.totalBytes
        let startNs = tracker.startNs
        let handler = tracker.progressHandler

        let context = CallbackContext(fileURL: src) { copiedSoFar, currentURL in
            guard let handler else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let elapsed = max(0.000_1, Double(nowNs - startNs) / 1_000_000_000.0)
            let cumulative = baseBytesBeforeFile + copiedSoFar
            handler(FileOperationProgress(
                id: id,
                kind: kind,
                completedFiles: completedFilesSnapshot,
                totalFiles: totalFiles,
                completedBytes: cumulative,
                totalBytes: totalBytes,
                currentItemURL: currentURL,
                bytesPerSecond: cumulative > 0 ? Double(cumulative) / elapsed : nil
            ))
        }

        if state != nil {
            let callback: copyfile_callback_t = { what, stage, cState, _, _, ctx in
                if Task.isCancelled {
                    return Int32(COPYFILE_QUIT)
                }
                guard what == COPYFILE_COPY_DATA,
                      stage == COPYFILE_PROGRESS,
                      let cState,
                      let ctx else {
                    return Int32(COPYFILE_CONTINUE)
                }
                var copied: off_t = 0
                if copyfile_state_get(cState, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                    let box = Unmanaged<CallbackContext>.fromOpaque(ctx).takeUnretainedValue()
                    let copiedBytes = Int64(copied)
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let dt = box.lastReportNs == 0 ? TransferTracker.minProgressIntervalNs : (nowNs >= box.lastReportNs ? nowNs - box.lastReportNs : 0)
                    let db = copiedBytes - box.lastReportedCopied
                    if dt >= TransferTracker.minProgressIntervalNs || db >= TransferTracker.minProgressByteDelta {
                        box.lastReportNs = nowNs
                        box.lastReportedCopied = copiedBytes
                        box.reportDelta(copiedBytes, box.fileURL)
                    }
                }
                return Int32(COPYFILE_CONTINUE)
            }
            var cb: copyfile_callback_t? = callback
            withUnsafeMutablePointer(to: &cb) { cbPtr in
                _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), UnsafeRawPointer(cbPtr).assumingMemoryBound(to: UnsafeRawPointer?.self).pointee)
            }
            let rawCtx = Unmanaged.passUnretained(context).toOpaque()
            _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), rawCtx)
        }

        let rc = withExtendedLifetime(context) {
            Darwin.copyfile(src.path, tempURL.path, state, flags)
        }

        if rc != 0 {
            let err = Darwin.errno
            // Clean up ONLY our exclusively owned temp file (never touch `dst`!).
            if err != EEXIST {
                var partialTmp = Darwin.stat()
                if Darwin.fstatat(dirFD, tempName, &partialTmp, AT_SYMLINK_NOFOLLOW) == 0,
                   (partialTmp.st_mode & S_IFMT) != S_IFDIR {
                    _ = Darwin.unlinkat(dirFD, tempName, 0)
                }
            }
            if Task.isCancelled || err == ECANCELED {
                throw CancellationError()
            }
            switch err {
            case ENOENT:
                throw FinderPlusError.itemNotFound(src)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(dst)
            case EEXIST:
                throw FinderPlusError.ioFailure("Temporary staging collision while copying \(src.lastPathComponent)")
            default:
                throw FinderPlusError.ioFailure("copyfile failed for \(src.lastPathComponent): \(String(cString: strerror(err)))")
            }
        }

        // Capture owned temp file identity before publishing so any cleanup strictly verifies ownership.
        var tempStat = Darwin.stat()
        let hasTempStat = (Darwin.fstatat(dirFD, tempName, &tempStat, AT_SYMLINK_NOFOLLOW) == 0)

        func cleanupOwnedTempFile() {
            var curTmp = Darwin.stat()
            guard Darwin.fstatat(dirFD, tempName, &curTmp, AT_SYMLINK_NOFOLLOW) == 0,
                  (curTmp.st_mode & S_IFMT) != S_IFDIR else {
                return
            }
            if hasTempStat {
                guard curTmp.st_dev == tempStat.st_dev && curTmp.st_ino == tempStat.st_ino else {
                    return
                }
            }
            _ = Darwin.unlinkat(dirFD, tempName, 0)
        }

        // Atomically publish temp file -> `dstName` with exclusive semantics (`RENAME_EXCL`).
        var publishRC = Darwin.renameatx_np(dirFD, tempName, dirFD, dstName, UInt32(RENAME_EXCL))
        if publishRC != 0 && (Darwin.errno == ENOTSUP || Darwin.errno == EINVAL) {
            if Darwin.linkat(dirFD, tempName, dirFD, dstName, 0) == 0 {
                cleanupOwnedTempFile()
                publishRC = 0
            } else if Darwin.errno == ENOTSUP || Darwin.errno == EINVAL {
                var checkDst = Darwin.stat()
                if Darwin.fstatat(dirFD, dstName, &checkDst, AT_SYMLINK_NOFOLLOW) == 0 {
                    Darwin.errno = EEXIST
                    publishRC = -1
                } else if Darwin.errno == ENOENT {
                    publishRC = Darwin.renameat(dirFD, tempName, dirFD, dstName)
                } else {
                    publishRC = -1
                }
            } else {
                publishRC = -1
            }
        }

        if publishRC != 0 {
            let err = Darwin.errno
            cleanupOwnedTempFile()
            switch err {
            case EEXIST:
                throw FinderPlusError.destinationAlreadyExists(dst)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(dst)
            case ENOENT:
                throw FinderPlusError.itemNotFound(dstParentURL)
            default:
                throw FinderPlusError.ioFailure("Failed to publish copied file \"\(dstName)\": \(String(cString: strerror(err)))")
            }
        }

        tracker.completedFiles += 1
        tracker.completedBytes = baseBytesBeforeFile + fileSize
        tracker.report(currentItemURL: src)
    }

    private func moveNonColliding(
        from src: URL,
        to dst: URL,
        srcStat: POSIXFileHelpers.StatMetadata? = nil,
        tracker: inout TransferTracker
    ) throws {
        try Task.checkCancellation()
        // P1-30: Never re-scan subtrees on `moveNonColliding`! Reuse cached estimate when `progressHandler != nil`,
        // or use O(1) count when moving on the same volume / without progress reporting.
        let subtreeStats: (fileCount: Int, byteCount: Int64)
        if tracker.progressHandler == nil {
            subtreeStats = (1, 0)
        } else if let cached = tracker.cachedWorkloadBySource[src.standardizedFileURL] {
            subtreeStats = cached
        } else if let st = srcStat ?? POSIXFileHelpers.lstatInfo(at: src) {
            subtreeStats = (1, st.isRegularFile ? st.size : 0)
        } else {
            subtreeStats = (1, 0)
        }

        do {
            try FileManager.default.moveItem(at: src, to: dst)
        } catch {
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: src)
        }
        tracker.completedFiles += max(1, subtreeStats.fileCount)
        tracker.completedBytes += subtreeStats.byteCount
        tracker.report(currentItemURL: src)
    }

    private func moveRescuedChildBack(from stageURL: URL, to stagedChildURL: URL) -> Bool {
        do {
            if let rollbackChildMoveHook {
                try rollbackChildMoveHook(stageURL, stagedChildURL)
            }
            try FileManager.default.moveItem(at: stageURL, to: stagedChildURL)
            return true
        } catch {
            return false
        }
    }

    private func replaceDestinationJournaled(
        from src: URL,
        at dst: URL,
        dstParentFD: Int32?,
        isMove: Bool,
        tracker: inout TransferTracker
    ) throws {
        let fm = FileManager.default
        let cleanDst = dst.standardizedFileURL
        let cleanDstPrefix = cleanDst.path.hasSuffix("/") ? cleanDst.path : cleanDst.path + "/"

        guard let displacedStat = POSIXFileHelpers.lstatInfo(at: cleanDst) else {
            throw FinderPlusError.itemNotFound(cleanDst)
        }

        // `cleanDst` itself is a disposable intra-batch copy ONLY if `tracker.createdManifest` has an
        // exact root URL + `(dev, inode)` identity match! (Never match via `hasPrefix(cleanDstPrefix)`,
        // because an earlier item in the batch may have merged children into a *pre-existing* folder!)
        let rootCreatedEntry: CreatedArtifactManifestEntry? = tracker.createdManifest.last { entry in
            entry.url.path == cleanDst.path
                && entry.device == Int32(displacedStat.device)
                && entry.inode == UInt64(displacedStat.inode)
        }
        let wasRootCreatedInThisBatch = (rootCreatedEntry != nil)

        let displacedIntraBatchMoveSource: URL? = tracker.movedPairs.first { origSrc, movedDst in
            guard movedDst.standardizedFileURL.path == cleanDst.path else { return false }
            if let recorded = tracker.movedDestinationIdentities[origSrc] {
                return recorded.device == Int32(displacedStat.device)
                    && recorded.inode == UInt64(displacedStat.inode)
            }
            return true
        }?.key

        let detachedManifestEntries = tracker.createdManifest.filter {
            $0.url.path == cleanDst.path || $0.url.path.hasPrefix(cleanDstPrefix)
        }
        let descendantCreatedEntries = detachedManifestEntries.filter {
            $0.url.path.hasPrefix(cleanDstPrefix)
        }
        let descendantMovedEntries = tracker.movedPairs
            .filter { $0.value.standardizedFileURL.path.hasPrefix(cleanDstPrefix) }
            .sorted { $0.value.pathComponents.count > $1.value.pathComponents.count }

        let stageBackupURL = cleanDst.deletingLastPathComponent()
            .appendingPathComponent(".fp-replace-bak-\(UUID().uuidString)", isDirectory: false)
            .standardizedFileURL
        do {
            try fm.moveItem(at: cleanDst, to: stageBackupURL)
        } catch {
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: cleanDst)
        }

        func relativeComponentsInCleanDst(_ urlInsideCleanDst: URL) -> [String] {
            let fullPath = urlInsideCleanDst.standardizedFileURL.path
            if fullPath == cleanDst.path || !fullPath.hasPrefix(cleanDstPrefix) {
                return []
            }
            let relativeSuffix = String(fullPath.dropFirst(cleanDstPrefix.count))
            return relativeSuffix.split(separator: "/").map(String.init)
        }

        // Phase A: Walk each target's relative path component-by-component from `stageBackupURL` using `lstatInfo`,
        // relaxing restrictive directory modes (`0o555`, `0o444`, etc.) shallowest-first.
        // Stop descending immediately at any missing node, symlink, or non-directory so we NEVER `lstat` or `chmod`
        // through an intermediate symlink inside `stageBackupURL`!
        enum PrefixInspectResult {
            case verifiedRealDirectory(URL)
            case blockedNonDirectoryOrMissing
            case accessFailure(url: URL, errno: Int32)
        }

        var restoredModes: [(url: URL, mode: mode_t)] = []
        var prefixCache: [String: PrefixInspectResult] = [:]

        func remapRestoredModes(from oldRoot: URL, to newRoot: URL) {
            let cleanOldPath = oldRoot.standardizedFileURL.path
            let cleanNew = newRoot.standardizedFileURL
            let oldPrefix = cleanOldPath.hasSuffix("/") ? cleanOldPath : cleanOldPath + "/"
            for idx in restoredModes.indices {
                let curPath = restoredModes[idx].url.standardizedFileURL.path
                if curPath == cleanOldPath {
                    restoredModes[idx].url = cleanNew
                } else if curPath.hasPrefix(oldPrefix) {
                    let rel = String(curPath.dropFirst(oldPrefix.count))
                    var mapped = cleanNew
                    for comp in rel.split(separator: "/") {
                        mapped = mapped.appendingPathComponent(String(comp), isDirectory: false)
                    }
                    restoredModes[idx].url = mapped.standardizedFileURL
                }
            }
        }

        func inspectAndRelaxDirectoryNode(_ dirURL: URL) -> PrefixInspectResult {
            let cleanURL = dirURL.standardizedFileURL
            if let cached = prefixCache[cleanURL.path] {
                return cached
            }
            guard let st = POSIXFileHelpers.lstatInfo(at: cleanURL) else {
                let err = Darwin.errno
                let res: PrefixInspectResult = (err == ENOENT || err == ENOTDIR)
                    ? .blockedNonDirectoryOrMissing
                    : .accessFailure(url: cleanURL, errno: err)
                prefixCache[cleanURL.path] = res
                return res
            }
            if st.isSymlink || !st.isDirectory {
                prefixCache[cleanURL.path] = .blockedNonDirectoryOrMissing
                return .blockedNonDirectoryOrMissing
            }
            let origMode = st.mode & 0o7777
            if (origMode & 0o700) != 0o700 {
                if Darwin.chmod(cleanURL.path, origMode | 0o700) == 0 {
                    restoredModes.append((url: cleanURL, mode: origMode))
                }
            }
            let res: PrefixInspectResult = .verifiedRealDirectory(cleanURL)
            prefixCache[cleanURL.path] = res
            return res
        }

        @discardableResult
        func walkAndRelaxDirectoryChain(_ dirComponents: ArraySlice<String>) -> PrefixInspectResult {
            let rootRes = inspectAndRelaxDirectoryNode(stageBackupURL)
            guard case .verifiedRealDirectory(var cur) = rootRes else {
                return rootRes
            }
            for comp in dirComponents {
                cur = cur.appendingPathComponent(comp, isDirectory: false).standardizedFileURL
                let stepRes = inspectAndRelaxDirectoryNode(cur)
                guard case .verifiedRealDirectory(let nextURL) = stepRes else {
                    return stepRes
                }
                cur = nextURL
            }
            return .verifiedRealDirectory(cur)
        }

        _ = inspectAndRelaxDirectoryNode(stageBackupURL)
        for (_, movedDst) in descendantMovedEntries {
            let comps = relativeComponentsInCleanDst(movedDst)
            guard !comps.isEmpty else { continue }
            _ = walkAndRelaxDirectoryChain(comps.dropLast())
        }
        for entry in descendantCreatedEntries {
            let comps = relativeComponentsInCleanDst(entry.url)
            guard !comps.isEmpty else { continue }
            let dirSlice = entry.isDirectory ? comps[...] : comps.dropLast()
            _ = walkAndRelaxDirectoryChain(dirSlice)
        }

        func restoreRelaxedDirectoryModes() {
            let deepestFirst = restoredModes.sorted {
                $0.url.standardizedFileURL.pathComponents.count > $1.url.standardizedFileURL.pathComponents.count
            }
            for entry in deepestFirst {
                if let st = POSIXFileHelpers.lstatInfo(at: entry.url), st.isDirectory && !st.isSymlink {
                    _ = Darwin.chmod(entry.url.path, entry.mode)
                }
            }
        }

        // Phase B: Stage rescued intra-batch `descendantMovedEntries` via same-directory `fm.moveItem` into sibling
        // `.fp-replace-child-stage-<uuid>` next to `cleanDst` (same volume, zero `ENOSPC` cross-volume risk!).
        // Only relocate sibling-staged child backups to `persistentBackupDir` in Phase D after Phase C succeeds!
        struct RescuedMovedChild {
            let origSrc: URL
            let relativeComponents: [String]
            let stagedChildURL: URL
            let stageURL: URL
        }
        var rescuedChildren: [RescuedMovedChild] = []

        func rollbackRescuedChildrenAndStage(_ tracker: inout TransferTracker) {
            for r in rescuedChildren.reversed() {
                if moveRescuedChildBack(from: r.stageURL, to: r.stagedChildURL) {
                    remapRestoredModes(from: r.stageURL, to: r.stagedChildURL)
                } else {
                    tracker.replacedBackups.append(ReplacedItemBackupEntry(
                        destinationURL: r.origSrc,
                        backupURL: r.stageURL,
                        backupIdentity: FileIdentitySnapshot.capture(at: r.stageURL)
                    ))
                    tracker.removeMovedPair(for: r.origSrc)
                }
            }
            restoreRelaxedDirectoryModes()
            do {
                try fm.moveItem(at: stageBackupURL, to: cleanDst)
            } catch {
                // If an external process occupied `cleanDst` during rollback, never delete the external item;
                // preserve `stageBackupURL` in `replacedBackups` so Undo still restores the user's displaced item!
                if !wasRootCreatedInThisBatch {
                    let fallbackDest = displacedIntraBatchMoveSource ?? cleanDst
                    tracker.replacedBackups.append(ReplacedItemBackupEntry(
                        destinationURL: fallbackDest,
                        backupURL: stageBackupURL,
                        backupIdentity: FileIdentitySnapshot.capture(at: stageBackupURL)
                    ))
                    if let displacedIntraBatchMoveSource {
                        tracker.removeMovedPair(for: displacedIntraBatchMoveSource)
                    }
                }
            }
        }

        for (origSrc, movedDst) in descendantMovedEntries {
            let comps = relativeComponentsInCleanDst(movedDst)
            guard !comps.isEmpty else { continue }

            let stagedChildURL: URL
            switch walkAndRelaxDirectoryChain(comps.dropLast()) {
            case .verifiedRealDirectory(let verifiedParent):
                stagedChildURL = verifiedParent
                    .appendingPathComponent(comps[comps.count - 1], isDirectory: false)
                    .standardizedFileURL
            case .blockedNonDirectoryOrMissing:
                // Intermediate ancestor inside `stageBackupURL` was deleted or externally replaced
                // by a symlink or non-directory; never traverse outside `stageBackupURL`!
                continue
            case .accessFailure(let failedURL, let err):
                rollbackRescuedChildrenAndStage(&tracker)
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(failedURL)
                }
                throw FinderPlusError.ioFailure(
                    "Unable to inspect displaced directory \"\(failedURL.lastPathComponent)\": \(String(cString: strerror(err)))"
                )
            }

            var rawStat = Darwin.stat()
            if Darwin.lstat(stagedChildURL.path, &rawStat) != 0 {
                let err = Darwin.errno
                if err == ENOENT || err == ENOTDIR {
                    // Externally deleted prior to `.replace`; drop stale `movedPairs[origSrc]` on commit.
                    continue
                }
                rollbackRescuedChildrenAndStage(&tracker)
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(stagedChildURL)
                }
                throw FinderPlusError.ioFailure(
                    "Unable to inspect displaced moved item \"\(stagedChildURL.lastPathComponent)\": \(String(cString: strerror(err)))"
                )
            }

            let matchesExpected: Bool = if let expected = tracker.movedDestinationIdentities[origSrc] {
                Int32(rawStat.st_dev) == expected.device && UInt64(rawStat.st_ino) == expected.inode
            } else {
                true
            }
            guard matchesExpected else {
                // Externally replaced prior to `.replace`; leave external replacement in `stageBackupURL` and drop `movedPairs[origSrc]` on commit.
                continue
            }

            // If `stagedChildURL` itself is our identity-verified moved directory with restrictive permissions (e.g. `0o555`),
            // temporarily relax it so cross-parent APFS `fm.moveItem` staging & backup relocation succeeds without `EACCES`.
            let isMovedChildDirectory = (rawStat.st_mode & S_IFMT) == S_IFDIR
            if isMovedChildDirectory {
                _ = inspectAndRelaxDirectoryNode(stagedChildURL)
            }

            let siblingStageURL = cleanDst.deletingLastPathComponent()
                .appendingPathComponent(".fp-replace-child-stage-\(UUID().uuidString)", isDirectory: false)
                .standardizedFileURL
            do {
                try fm.moveItem(at: stagedChildURL, to: siblingStageURL)
            } catch {
                rollbackRescuedChildrenAndStage(&tracker)
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: stagedChildURL)
            }
            if isMovedChildDirectory {
                let movedChildPrefix = stagedChildURL.path.hasSuffix("/") ? stagedChildURL.path : stagedChildURL.path + "/"
                prefixCache.removeValue(forKey: stagedChildURL.path)
                if !prefixCache.isEmpty {
                    let subtreeKeys = prefixCache.keys.filter { $0.hasPrefix(movedChildPrefix) }
                    for key in subtreeKeys {
                        prefixCache.removeValue(forKey: key)
                    }
                }
                remapRestoredModes(from: stagedChildURL, to: siblingStageURL)
            }
            rescuedChildren.append(RescuedMovedChild(
                origSrc: origSrc,
                relativeComponents: comps,
                stagedChildURL: stagedChildURL,
                stageURL: siblingStageURL
            ))
        }

        // Phase C: Install `src -> cleanDst` (rolling back `cleanDst`, `rescuedChildren`, `restoredModes`, and `stageBackupURL` on error).
        if !detachedManifestEntries.isEmpty {
            tracker.createdManifest.removeAll {
                $0.url.path == cleanDst.path || $0.url.path.hasPrefix(cleanDstPrefix)
            }
        }

        let manifestCountBeforeInstall = tracker.createdManifest.count
        do {
            if isMove {
                try moveNonColliding(from: src, to: cleanDst, tracker: &tracker)
            } else {
                try cloneTreeNonColliding(from: src, to: cleanDst, dstParentFD: dstParentFD, tracker: &tracker)
            }
        } catch {
            if tracker.createdManifest.count > manifestCountBeforeInstall {
                let phaseCCreated = Array(tracker.createdManifest[manifestCountBeforeInstall..<tracker.createdManifest.count])
                tracker.createdManifest.removeSubrange(manifestCountBeforeInstall..<tracker.createdManifest.count)

                var ownedDirByPath: [String: CreatedArtifactManifestEntry] = [:]
                ownedDirByPath.reserveCapacity(phaseCCreated.count)
                for entry in phaseCCreated where entry.isDirectory {
                    ownedDirByPath[entry.url.standardizedFileURL.path] = entry
                }

                func verifyOwnedPhaseCDirectoryChain(_ targetDirURL: URL) -> POSIXFileHelpers.StatMetadata? {
                    guard let rootEntry = ownedDirByPath[cleanDst.path],
                          let rootStat = POSIXFileHelpers.lstatInfo(at: cleanDst),
                          !rootStat.isSymlink && rootStat.isDirectory,
                          Int32(rootStat.device) == rootEntry.device && UInt64(rootStat.inode) == rootEntry.inode else {
                        return nil
                    }
                    let comps = relativeComponentsInCleanDst(targetDirURL)
                    if comps.isEmpty {
                        return targetDirURL.standardizedFileURL.path == cleanDst.path ? rootStat : nil
                    }
                    var cur = cleanDst
                    var lastStat = rootStat
                    for comp in comps {
                        cur = cur.appendingPathComponent(comp, isDirectory: false).standardizedFileURL
                        guard let stepEntry = ownedDirByPath[cur.path],
                              let st = POSIXFileHelpers.lstatInfo(at: cur),
                              !st.isSymlink && st.isDirectory,
                              Int32(st.device) == stepEntry.device && UInt64(st.inode) == stepEntry.inode else {
                            return nil
                        }
                        lastStat = st
                    }
                    return lastStat
                }

                // 1. Relax restrictive modes (`0o700`) shallowest-first ONLY on symlink-free, `(dev, inode)`-verified owned directories!
                let ownedDirsShallowFirst = phaseCCreated
                    .filter(\.isDirectory)
                    .sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }
                var relaxedPhaseCDirs: [(entry: CreatedArtifactManifestEntry, origMode: mode_t)] = []
                for dirEntry in ownedDirsShallowFirst {
                    let cleanDirURL = dirEntry.url.standardizedFileURL
                    guard let st = verifyOwnedPhaseCDirectoryChain(cleanDirURL) else {
                        continue
                    }
                    let origMode = st.mode & 0o7777
                    if (origMode & 0o700) != 0o700 {
                        if Darwin.chmod(cleanDirURL.path, origMode | 0o700) == 0 {
                            relaxedPhaseCDirs.append((dirEntry, origMode))
                        }
                    }
                }

                // 2. Unwind owned Phase-C artifacts deepest-first via identity-verified `unlink` / `rmdir` (never `fm.removeItem`!).
                let phaseCDeepestFirst = phaseCCreated.sorted { lhs, rhs in
                    let ld = lhs.url.pathComponents.count
                    let rd = rhs.url.pathComponents.count
                    if ld != rd { return ld > rd }
                    if lhs.isDirectory != rhs.isDirectory { return !lhs.isDirectory }
                    return lhs.url.path > rhs.url.path
                }
                for entry in phaseCDeepestFirst {
                    let cleanEntryURL = entry.url.standardizedFileURL
                    if entry.isDirectory {
                        guard verifyOwnedPhaseCDirectoryChain(cleanEntryURL) != nil else { continue }
                        _ = Darwin.rmdir(cleanEntryURL.path)
                    } else {
                        if cleanEntryURL.path != cleanDst.path {
                            let parentURL = cleanEntryURL.deletingLastPathComponent().standardizedFileURL
                            guard verifyOwnedPhaseCDirectoryChain(parentURL) != nil else { continue }
                        }
                        guard let st = POSIXFileHelpers.lstatInfo(at: cleanEntryURL),
                              entry.matches(st) else {
                            continue
                        }
                        _ = Darwin.unlink(cleanEntryURL.path)
                    }
                }

                // 3. Restore original modes on any owned directory that survived (`ENOTEMPTY` due to external files).
                for item in relaxedPhaseCDirs.reversed() {
                    let cleanDirURL = item.entry.url.standardizedFileURL
                    if verifyOwnedPhaseCDirectoryChain(cleanDirURL) != nil {
                        _ = Darwin.chmod(cleanDirURL.path, item.origMode)
                    }
                }
            }
            if !detachedManifestEntries.isEmpty {
                tracker.createdManifest.append(contentsOf: detachedManifestEntries)
            }
            rollbackRescuedChildrenAndStage(&tracker)
            throw error
        }

        // Phase D: Strip intra-batch created descendants, relocate sibling-staged rescued backups into `persistentBackupDir`,
        // purge displaced `movedPairs` descendants, and restore all relaxed directory modes!
        func resolveSafeStagedTarget(for comps: [String]) -> URL? {
            guard !comps.isEmpty else { return nil }
            if let rescuedParent = rescuedChildren.first(where: {
                comps.count > $0.relativeComponents.count
                    && Array(comps.prefix($0.relativeComponents.count)) == $0.relativeComponents
            }) {
                let remaining = comps.dropFirst(rescuedParent.relativeComponents.count)
                var cur = rescuedParent.stageURL
                guard let rootSt = POSIXFileHelpers.lstatInfo(at: cur), !rootSt.isSymlink && rootSt.isDirectory else {
                    return nil
                }
                for comp in remaining.dropLast() {
                    cur = cur.appendingPathComponent(comp, isDirectory: false).standardizedFileURL
                    guard let st = POSIXFileHelpers.lstatInfo(at: cur), !st.isSymlink && st.isDirectory else {
                        return nil
                    }
                }
                return cur.appendingPathComponent(comps[comps.count - 1], isDirectory: false).standardizedFileURL
            }

            guard case .verifiedRealDirectory(let verifiedParent) = walkAndRelaxDirectoryChain(comps.dropLast()) else {
                return nil
            }
            return verifiedParent.appendingPathComponent(comps[comps.count - 1], isDirectory: false).standardizedFileURL
        }

        if !descendantCreatedEntries.isEmpty {
            let orderedDeepestFirst = descendantCreatedEntries.sorted { lhs, rhs in
                let ld = lhs.url.pathComponents.count
                let rd = rhs.url.pathComponents.count
                if ld != rd { return ld > rd }
                if lhs.isDirectory != rhs.isDirectory { return !lhs.isDirectory }
                return lhs.url.path > rhs.url.path
            }
            for item in orderedDeepestFirst {
                let comps = relativeComponentsInCleanDst(item.url)
                guard let stagedURL = resolveSafeStagedTarget(for: comps),
                      let st = POSIXFileHelpers.lstatInfo(at: stagedURL),
                      item.matches(st) else {
                    continue
                }
                if item.isDirectory {
                    _ = Darwin.rmdir(stagedURL.path)
                } else {
                    _ = Darwin.unlink(stagedURL.path)
                }
            }
        }

        let persistentBackupDir = tracker.backupDirectory
        for rescued in rescuedChildren {
            tracker.nextBackupSlot += 1
            let persistentBackupURL = persistentBackupDir
                .appendingPathComponent("\(tracker.nextBackupSlot)-\(rescued.origSrc.lastPathComponent)", isDirectory: false)
                .standardizedFileURL
            let finalBackupURL: URL
            do {
                try fm.createDirectory(at: persistentBackupDir, withIntermediateDirectories: true)
                try fm.moveItem(at: rescued.stageURL, to: persistentBackupURL)
                remapRestoredModes(from: rescued.stageURL, to: persistentBackupURL)
                finalBackupURL = persistentBackupURL
            } catch {
                finalBackupURL = rescued.stageURL
            }
            tracker.replacedBackups.append(ReplacedItemBackupEntry(
                destinationURL: rescued.origSrc,
                backupURL: finalBackupURL,
                backupIdentity: FileIdentitySnapshot.capture(at: finalBackupURL)
            ))
        }
        for (origSrc, _) in descendantMovedEntries {
            tracker.removeMovedPair(for: origSrc)
        }

        tracker.createdTopArtifacts.removeAll { $0.path.hasPrefix(cleanDstPrefix) }

        func storeTopLevelStageBackup(_ stagedRootURL: URL, restoreTarget: URL) {
            tracker.nextBackupSlot += 1
            let persistentBackupURL = persistentBackupDir
                .appendingPathComponent("\(tracker.nextBackupSlot)-\(restoreTarget.lastPathComponent)", isDirectory: false)
                .standardizedFileURL
            do {
                try fm.createDirectory(at: persistentBackupDir, withIntermediateDirectories: true)
                try fm.moveItem(at: stagedRootURL, to: persistentBackupURL)
                remapRestoredModes(from: stagedRootURL, to: persistentBackupURL)
                tracker.replacedBackups.append(ReplacedItemBackupEntry(
                    destinationURL: restoreTarget,
                    backupURL: persistentBackupURL,
                    backupIdentity: FileIdentitySnapshot.capture(at: persistentBackupURL)
                ))
            } catch {
                tracker.replacedBackups.append(ReplacedItemBackupEntry(
                    destinationURL: restoreTarget,
                    backupURL: stagedRootURL,
                    backupIdentity: FileIdentitySnapshot.capture(at: stagedRootURL)
                ))
            }
        }

        // Case 1: `cleanDst` root itself was newly created earlier in this same batch (disposable intermediate).
        // P0-02: NEVER recursively `removeItem`! Verify root artifact using full `(dev, ino, type, size, mtime)`:
        // - Unmodified created file/symlink -> `Darwin.unlink`
        // - Created directory -> `Darwin.rmdir` (succeeds ONLY if all verified created children were removed and NO
        //   unknown or user-modified files remain!)
        // - Any modified file or non-empty directory containing unknown/modified items -> preserve as formal Undo backup!
        if let rootCreatedEntry, displacedIntraBatchMoveSource == nil {
            guard let stagedRootStat = POSIXFileHelpers.lstatInfo(at: stageBackupURL) else {
                restoreRelaxedDirectoryModes()
                return
            }
            if rootCreatedEntry.isDirectory {
                if rootCreatedEntry.matches(stagedRootStat),
                   Darwin.rmdir(stageBackupURL.path) == 0 || Darwin.errno == ENOENT {
                    restoreRelaxedDirectoryModes()
                    return
                }
                // Unknown user-added files or modified files remain inside `stageBackupURL` — preserve as formal Undo backup!
                storeTopLevelStageBackup(stageBackupURL, restoreTarget: cleanDst)
                restoreRelaxedDirectoryModes()
                return
            } else {
                if rootCreatedEntry.matches(stagedRootStat),
                   Darwin.unlink(stageBackupURL.path) == 0 || Darwin.errno == ENOENT {
                    restoreRelaxedDirectoryModes()
                    return
                }
                // Created file was modified in-place or replaced before Phase D — preserve as formal Undo backup!
                storeTopLevelStageBackup(stageBackupURL, restoreTarget: cleanDst)
                restoreRelaxedDirectoryModes()
                return
            }
        }

        // Case 2: `cleanDst` root was moved from `displacedIntraBatchMoveSource` earlier in this same batch,
        // OR Case 3: `cleanDst` pre-existed before this batch started (now stripped back to its exact pre-batch contents!).
        let backupRestoreTarget: URL
        if let displacedSrc = displacedIntraBatchMoveSource {
            tracker.removeMovedPair(for: displacedSrc)
            backupRestoreTarget = displacedSrc
        } else {
            backupRestoreTarget = cleanDst
        }

        storeTopLevelStageBackup(stageBackupURL, restoreTarget: backupRestoreTarget)
        restoreRelaxedDirectoryModes()
    }

    // MARK: - Symlink-Safe Directory-FD Helpers (P0-01 & P1-21)

    /// Rewrites only standard macOS root firmlinks/symlinks (`/var`, `/tmp`, `/etc` -> `/private/...`) so
    /// component-by-component `openat(..., O_DIRECTORY | O_NOFOLLOW)` can safely traverse system temp paths
    /// while still rejecting ANY user or attacker-introduced symlink ancestor.
    /// Returns a raw POSIX path string (NOT `.standardizedFileURL`, which re-strips `/private` on macOS!).
    private static func normalizeMacOSRootPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let prefixes: [(String, String)] = [
            ("/var", "/private/var"),
            ("/tmp", "/private/tmp"),
            ("/etc", "/private/etc")
        ]
        for (shortPrefix, privatePrefix) in prefixes {
            if path == shortPrefix {
                return privatePrefix
            }
            if path.hasPrefix(shortPrefix + "/") {
                let suffix = String(path.dropFirst(shortPrefix.count))
                return privatePrefix + suffix
            }
        }
        return path
    }

    /// Walks `url` component-by-component from `/` using `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`,
    /// rejecting any symlink ancestor with an error. Caller owns and MUST close the returned FD.
    private static func openDirectoryNoFollow(at url: URL) throws -> VerifiedDirectoryFD {
        let normalizedPath = normalizeMacOSRootPath(url)
        return try openDirectoryNoFollow(normalizedPath: normalizedPath, originalURL: url.standardizedFileURL)
    }

    private static func openDirectoryNoFollow(normalizedPath: String, originalURL: URL) throws -> VerifiedDirectoryFD {
        let components = normalizedPath.split(separator: "/").map(String.init)
        var curFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if curFD < 0 {
            let err = Darwin.errno
            throw FinderPlusError.ioFailure("Unable to open filesystem root: \(String(cString: strerror(err)))")
        }

        for comp in components where !comp.isEmpty {
            let nextFD = Darwin.openat(curFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let err = Darwin.errno
                Darwin.close(curFD)
                switch err {
                case ENOENT:
                    throw FinderPlusError.itemNotFound(originalURL)
                case EACCES, EPERM:
                    throw FinderPlusError.permissionDenied(originalURL)
                case ELOOP, ENOTDIR:
                    throw FinderPlusError.ioFailure(
                        "Refusing operation: ancestor \"\(comp)\" in \"\(originalURL.path)\" is a symbolic link or not a directory."
                    )
                default:
                    throw FinderPlusError.ioFailure(
                        "Unable to open directory component \"\(comp)\": \(String(cString: strerror(err)))"
                    )
                }
            }
            Darwin.close(curFD)
            curFD = nextFD
        }

        var st = Darwin.stat()
        guard Darwin.fstat(curFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            let err = Darwin.errno
            Darwin.close(curFD)
            throw FinderPlusError.ioFailure("fstat failed for directory \"\(originalURL.lastPathComponent)\": \(String(cString: strerror(err)))")
        }
        return VerifiedDirectoryFD(
            fd: curFD,
            pathURL: originalURL,
            normalizedPath: normalizedPath,
            device: st.st_dev,
            inode: st.st_ino
        )
    }

    private static func openTransferDirectoryHandle(at url: URL, canonicalURL: URL) throws -> VerifiedDirectoryFD {
        do {
            return try openDirectoryNoFollow(at: url)
        } catch {
            // If the caller explicitly started from a path that already traversed a pre-existing symlink before
            // the transfer began, pin its canonical directory with `O_NOFOLLOW` so subsequent swaps are still caught.
            return try openDirectoryNoFollow(at: canonicalURL)
        }
    }

    /// Re-verifies that a pinned directory FD is still live AND that traversing its path from `/` with
    /// `O_DIRECTORY | O_NOFOLLOW` STILL resolves to the exact same `(dev, ino)` (catching any ancestor symlink swap!).
    private static func verifyTransferDirectoryHandle(_ handle: VerifiedDirectoryFD) throws {
        var fdStat = Darwin.stat()
        guard Darwin.fstat(handle.fd, &fdStat) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFDIR,
              fdStat.st_dev == handle.device,
              fdStat.st_ino == handle.inode,
              fdStat.st_nlink > 0 else {
            throw FinderPlusError.ioFailure(
                "Directory \"\(handle.pathURL.lastPathComponent)\" was deleted or replaced during transfer."
            )
        }

        let currentPathHandle = try openDirectoryNoFollow(
            normalizedPath: handle.normalizedPath,
            originalURL: handle.pathURL
        )
        defer { Darwin.close(currentPathHandle.fd) }
        guard currentPathHandle.device == handle.device && currentPathHandle.inode == handle.inode else {
            throw FinderPlusError.ioFailure(
                "Directory \"\(handle.pathURL.lastPathComponent)\" or an ancestor was replaced during transfer."
            )
        }
    }

    private static func openChildDirectoryNoFollow(
        parent: VerifiedDirectoryFD,
        childName: String,
        childURL: URL,
        expectedStat: POSIXFileHelpers.StatMetadata
    ) throws -> VerifiedDirectoryFD {
        let childFD = Darwin.openat(parent.fd, childName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if childFD < 0 {
            let err = Darwin.errno
            switch err {
            case ENOENT:
                throw FinderPlusError.itemNotFound(childURL)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(childURL)
            case ELOOP, ENOTDIR:
                throw FinderPlusError.ioFailure(
                    "Refusing merge: \"\(childName)\" was replaced by a symbolic link or non-directory."
                )
            default:
                throw FinderPlusError.ioFailure(
                    "Unable to open directory \"\(childName)\": \(String(cString: strerror(err)))"
                )
            }
        }

        var openedStat = Darwin.stat()
        guard Darwin.fstat(childFD, &openedStat) == 0,
              (openedStat.st_mode & S_IFMT) == S_IFDIR,
              openedStat.st_dev == expectedStat.device,
              openedStat.st_ino == expectedStat.inode else {
            Darwin.close(childFD)
            throw FinderPlusError.ioFailure(
                "Directory \"\(childName)\" changed identity while opening for merge."
            )
        }

        let childNormalizedPath = parent.normalizedPath.hasSuffix("/")
            ? (parent.normalizedPath + childName)
            : (parent.normalizedPath + "/" + childName)
        return VerifiedDirectoryFD(
            fd: childFD,
            pathURL: childURL.standardizedFileURL,
            normalizedPath: childNormalizedPath,
            device: openedStat.st_dev,
            inode: openedStat.st_ino
        )
    }

    private static func fstatatMetadata(parentFD: Int32, name: String) -> POSIXFileHelpers.StatMetadata? {
        var st = Darwin.stat()
        guard Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return nil
        }
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        let modDate = Date(timeIntervalSince1970: TimeInterval(sec) + TimeInterval(nsec) / 1_000_000_000.0)
        return POSIXFileHelpers.StatMetadata(
            device: st.st_dev,
            inode: st.st_ino,
            mode: st.st_mode,
            size: Int64(st.st_size),
            mtimeSec: sec,
            mtimeNsec: nsec,
            modificationDate: modDate
        )
    }

    private static func listDirectoryEntryNames(dirFD: Int32, dirURL: URL) throws -> [String] {
        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0 else {
            throw FinderPlusError.ioFailure("dup failed for \(dirURL.lastPathComponent): \(String(cString: strerror(Darwin.errno)))")
        }
        _ = Darwin.fcntl(dupFD, F_SETFD, FD_CLOEXEC)
        guard let dirStream = Darwin.fdopendir(dupFD) else {
            let err = Darwin.errno
            Darwin.close(dupFD)
            if err == EACCES || err == EPERM {
                throw FinderPlusError.permissionDenied(dirURL)
            }
            throw FinderPlusError.ioFailure("fdopendir failed for \(dirURL.lastPathComponent): \(String(cString: strerror(err)))")
        }
        defer { Darwin.closedir(dirStream) }

        Darwin.rewinddir(dirStream)
        var names: [String] = []
        while true {
            Darwin.errno = 0
            guard let entryPtr = Darwin.readdir(dirStream) else {
                let err = Darwin.errno
                if err != 0 {
                    throw FinderPlusError.ioFailure("readdir failed for \(dirURL.lastPathComponent): \(String(cString: strerror(err)))")
                }
                break
            }
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            names.append(name)
        }
        return names
    }

    /// Recursively deletes a directory entry strictly relative to `parentFD` using `fstatat(AT_SYMLINK_NOFOLLOW)`,
    /// `openat(..., O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`, `fstat`, and `unlinkat` — never re-traversing ancestor paths
    /// and never following symlinks!
    private static func removeEntryRecursivelyFD(
        parentFD: Int32,
        entryName: String,
        entryURL: URL,
        expectedIdentity: FileIdentitySnapshot?
    ) throws {
        try Task.checkCancellation()

        var entrySt = Darwin.stat()
        if Darwin.fstatat(parentFD, entryName, &entrySt, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = Darwin.errno
            if err == ENOENT {
                throw FinderPlusError.itemNotFound(entryURL)
            }
            if err == EACCES || err == EPERM {
                throw FinderPlusError.permissionDenied(entryURL)
            }
            throw FinderPlusError.ioFailure("fstatat failed for \"\(entryName)\": \(String(cString: strerror(err)))")
        }

        if let expectedIdentity {
            guard expectedIdentity.matches(entrySt, verifyRegularFileMetadata: false) else {
                throw FinderPlusError.ioFailure(
                    "Refusing permanent delete: \"\(entryName)\" changed or was replaced before deletion."
                )
            }
        }

        // Non-directory (regular file, symlink, FIFO, socket, etc.): unlink strictly relative to `parentFD`.
        if (entrySt.st_mode & S_IFMT) != S_IFDIR {
            if Darwin.unlinkat(parentFD, entryName, 0) != 0 {
                let err = Darwin.errno
                if err == ENOENT { return }
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(entryURL)
                }
                throw FinderPlusError.ioFailure("unlinkat failed for \"\(entryName)\": \(String(cString: strerror(err)))")
            }
            return
        }

        // Real directory: open with `O_DIRECTORY | O_NOFOLLOW` so a symlink swap is impossible.
        var dirFD = Darwin.openat(parentFD, entryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD < 0 && (Darwin.errno == EACCES || Darwin.errno == EPERM) {
            // Restrictive directory (e.g. `0o000` owned by user): verify identity hasn't changed, relax mode, retry.
            var verifySt = Darwin.stat()
            if Darwin.fstatat(parentFD, entryName, &verifySt, AT_SYMLINK_NOFOLLOW) == 0,
               verifySt.st_dev == entrySt.st_dev,
               verifySt.st_ino == entrySt.st_ino,
               (verifySt.st_mode & S_IFMT) == S_IFDIR {
                _ = Darwin.fchmodat(parentFD, entryName, (verifySt.st_mode & 0o7777) | 0o700, AT_SYMLINK_NOFOLLOW)
                dirFD = Darwin.openat(parentFD, entryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        if dirFD < 0 {
            let err = Darwin.errno
            if err == ENOENT { return }
            if err == EACCES || err == EPERM {
                throw FinderPlusError.permissionDenied(entryURL)
            }
            if err == ELOOP || err == ENOTDIR {
                throw FinderPlusError.ioFailure(
                    "Refusing permanent delete: \"\(entryName)\" was replaced by a symbolic link or non-directory."
                )
            }
            throw FinderPlusError.ioFailure("openat failed for \"\(entryName)\": \(String(cString: strerror(err)))")
        }

        defer {
            if dirFD >= 0 {
                Darwin.close(dirFD)
            }
        }

        var openedSt = Darwin.stat()
        guard Darwin.fstat(dirFD, &openedSt) == 0,
              (openedSt.st_mode & S_IFMT) == S_IFDIR,
              openedSt.st_dev == entrySt.st_dev,
              openedSt.st_ino == entrySt.st_ino else {
            throw FinderPlusError.ioFailure(
                "Refusing permanent delete: \"\(entryName)\" changed identity while opening."
            )
        }

        if (openedSt.st_mode & 0o700) != 0o700 {
            _ = Darwin.fchmod(dirFD, (openedSt.st_mode & 0o7777) | 0o700)
        }

        // Collect child names and close `DIR*` BEFORE recursing to avoid `readdir` mutation issues and FD exhaustion.
        let childNames = try listDirectoryEntryNames(dirFD: dirFD, dirURL: entryURL)
        for childName in childNames {
            try Task.checkCancellation()
            var childSt = Darwin.stat()
            if Darwin.fstatat(dirFD, childName, &childSt, AT_SYMLINK_NOFOLLOW) != 0 {
                let err = Darwin.errno
                if err == ENOENT { continue }
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(entryURL.appendingPathComponent(childName))
                }
                throw FinderPlusError.ioFailure("fstatat failed for \"\(childName)\": \(String(cString: strerror(err)))")
            }
            let childURL = entryURL.appendingPathComponent(childName, isDirectory: (childSt.st_mode & S_IFMT) == S_IFDIR)
            if (childSt.st_mode & S_IFMT) == S_IFDIR {
                try removeEntryRecursivelyFD(
                    parentFD: dirFD,
                    entryName: childName,
                    entryURL: childURL,
                    expectedIdentity: .from(childSt)
                )
            } else {
                if Darwin.unlinkat(dirFD, childName, 0) != 0 {
                    let err = Darwin.errno
                    if err == ENOENT { continue }
                    if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(childURL)
                    }
                    throw FinderPlusError.ioFailure("unlinkat failed for \"\(childName)\": \(String(cString: strerror(err)))")
                }
            }
        }
        Darwin.close(dirFD)
        dirFD = -1

        if Darwin.unlinkat(parentFD, entryName, AT_REMOVEDIR) != 0 {
            let err = Darwin.errno
            if err == ENOENT { return }
            if err == EACCES || err == EPERM {
                throw FinderPlusError.permissionDenied(entryURL)
            }
            throw FinderPlusError.ioFailure("unlinkat(AT_REMOVEDIR) failed for \"\(entryName)\": \(String(cString: strerror(err)))")
        }
    }

    private func estimateWorkload(for urls: [URL]) throws -> (fileCount: Int, byteCount: Int64) {
        var files = 0
        var bytes: Int64 = 0
        let fm = FileManager.default

        for url in urls {
            try Task.checkCancellation()
            guard let st = POSIXFileHelpers.lstatInfo(at: url) else { continue }
            if st.isSymlink || !st.isDirectory {
                files += 1
                bytes += st.isRegularFile ? st.size : 0
            } else {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: []
                ) {
                    var sawAny = false
                    while let child = enumerator.nextObject() as? URL {
                        try Task.checkCancellation()
                        guard let cst = POSIXFileHelpers.lstatInfo(at: child) else { continue }
                        if cst.isSymlink {
                            enumerator.skipDescendants()
                            files += 1
                            sawAny = true
                        } else if cst.isRegularFile {
                            files += 1
                            bytes += cst.size
                            sawAny = true
                        }
                    }
                    if !sawAny {
                        files += 1
                    }
                }
            }
        }
        return (max(1, files), bytes)
    }

    private static func hexString<D: Digest>(from digest: D) -> String {
        var out = ""
        out.reserveCapacity(D.byteCount * 2)
        let hexDigits: [Character] = Array("0123456789abcdef")
        for byte in digest {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return out
    }
}

// MARK: - Table-Driven IEEE 802.3 CRC-32

private struct IEEECRC32: Sendable {
    private static let table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    private var state: UInt32 = 0xFFFF_FFFF

    mutating func update(_ buffer: UnsafeRawBufferPointer) {
        var crc = state
        for byte in buffer {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = Self.table[idx] ^ (crc >> 8)
        }
        state = crc
    }

    func finalize() -> UInt32 {
        state ^ 0xFFFF_FFFF
    }

    func finalizeHex() -> String {
        String(format: "%08x", finalize())
    }
}
