import Foundation
import Darwin
import CryptoKit
import FinderPlusCore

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

        let manifest = POSIXFileHelpers.captureManifestEntry(at: targetURL).map { [$0] } ?? []
        await journal.record(
            OperationRecord(
                kind: .createFolder,
                summary: "Created folder \"\(name)\"",
                resultURLs: [targetURL]
            ),
            createdManifest: manifest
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

        let manifest = POSIXFileHelpers.captureManifestEntry(at: targetURL).map { [$0] } ?? []
        await journal.record(
            OperationRecord(
                kind: .createFile,
                summary: "Created file \"\(name)\"",
                resultURLs: [targetURL]
            ),
            createdManifest: manifest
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

        await journal.record(OperationRecord(
            kind: .rename,
            summary: "Renamed \"\(srcURL.lastPathComponent)\" to \"\(newName)\"",
            sourceURLs: [srcURL],
            resultURLs: [dstURL],
            urlPairs: [srcURL: dstURL]
        ))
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
        let workload = estimateWorkload(for: standardized)
        var tracker = TransferTracker(
            id: opID,
            kind: .duplicate,
            totalFiles: workload.fileCount,
            totalBytes: workload.byteCount,
            backupDirectory: journal.undoBackupDirectory(for: opID),
            progressHandler: nil
        )

        var duplicatedTopURLs: [URL] = []
        do {
            for src in standardized {
                let parent = src.deletingLastPathComponent()
                let dst = POSIXFileHelpers.disambiguatedDuplicateURL(for: src, in: parent)
                try cloneTreeNonColliding(from: src, to: dst, tracker: &tracker)
                duplicatedTopURLs.append(dst)
                tracker.createdTopArtifacts.append(dst)
            }
        } catch {
            if tracker.hasCommittedMutations {
                await journal.record(
                    OperationRecord(
                        id: opID,
                        kind: .duplicate,
                        summary: "Duplicated \(duplicatedTopURLs.count) item(s) (partial)",
                        sourceURLs: standardized,
                        resultURLs: tracker.createdTopArtifacts
                    ),
                    createdManifest: tracker.createdManifest
                )
            }
            throw error
        }

        if tracker.hasCommittedMutations {
            await journal.record(
                OperationRecord(
                    id: opID,
                    kind: .duplicate,
                    summary: "Duplicated \(duplicatedTopURLs.count) item(s)",
                    sourceURLs: standardized,
                    resultURLs: tracker.createdTopArtifacts
                ),
                createdManifest: tracker.createdManifest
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
            }
        } catch {
            if !records.isEmpty {
                await journal.record(OperationRecord(
                    kind: .trash,
                    summary: "Moved \(records.count) item(s) to Trash (partial)",
                    sourceURLs: records.map(\.originalURL),
                    resultURLs: records.map(\.trashedURL),
                    trashRecords: records
                ))
            }
            throw error
        }

        await journal.record(OperationRecord(
            kind: .trash,
            summary: "Moved \(records.count) item(s) to Trash",
            sourceURLs: standardized,
            resultURLs: records.map(\.trashedURL),
            trashRecords: records
        ))
        return records
    }

    public func deletePermanently(at urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        let standardized = urls.map(\.standardizedFileURL)
        for url in standardized {
            guard POSIXFileHelpers.existsNoFollow(at: url) else {
                throw FinderPlusError.itemNotFound(url)
            }
        }

        for url in standardized {
            do {
                try fm.removeItem(at: url)
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: url)
            }
        }

        await journal.record(OperationRecord(
            kind: .permanentDelete,
            summary: "Permanently deleted \(standardized.count) item(s)",
            sourceURLs: standardized,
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

        let manifest = POSIXFileHelpers.captureManifestEntry(at: link).map { [$0] } ?? []
        await journal.record(
            OperationRecord(
                kind: .createSymlink,
                summary: "Created symlink \"\(link.lastPathComponent)\"",
                sourceURLs: [destinationURL],
                resultURLs: [link]
            ),
            createdManifest: manifest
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

        let startNs = DispatchTime.now().uptimeNanoseconds
        let fd = Darwin.open(target.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            switch err {
            case ENOENT:
                throw FinderPlusError.itemNotFound(target)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(target)
            default:
                throw FinderPlusError.ioFailure("Unable to open \(target.lastPathComponent): \(String(cString: strerror(err)))")
            }
        }
        defer { Darwin.close(fd) }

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

    // MARK: - Private Merge-First Transfer Engine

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
        /// Exact `(dev, ino)` recorded at destination right after an item in `movedPairs` was moved.
        var movedDestinationInodes: [URL: (dev: dev_t, ino: ino_t)] = [:]

        mutating func recordMovedPair(from src: URL, to dst: URL) {
            let cleanSrc = src.standardizedFileURL
            let cleanDst = dst.standardizedFileURL
            movedPairs[cleanSrc] = cleanDst
            if let st = POSIXFileHelpers.lstatInfo(at: cleanDst) {
                movedDestinationInodes[cleanSrc] = (st.device, st.inode)
            }
        }

        var hasCommittedMutations: Bool {
            !createdManifest.isEmpty || !movedPairs.isEmpty || !replacedBackups.isEmpty
        }

        mutating func report(currentItemURL: URL?) {
            guard let progressHandler else { return }
            let elapsedSeconds = max(0.000_1, Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000_000.0)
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

        let standardizedSources = sources.map(\.standardizedFileURL)

        // Pre-flight validation: ensure every source exists AND guard against copying/moving a folder into itself or its descendant!
        for src in standardizedSources {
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
        }

        let opID = UUID()
        let workload = estimateWorkload(for: standardizedSources)
        var tracker = TransferTracker(
            id: opID,
            kind: operationKind,
            totalFiles: workload.fileCount,
            totalBytes: workload.byteCount,
            backupDirectory: journal.undoBackupDirectory(for: opID),
            progressHandler: progressHandler
        )
        tracker.report(currentItemURL: standardizedSources.first)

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
            await journal.record(
                OperationRecord(
                    id: opID,
                    kind: operationKind,
                    summary: summary,
                    sourceURLs: standardizedSources,
                    resultURLs: tracker.createdTopArtifacts,
                    urlPairs: tracker.movedPairs
                ),
                createdManifest: tracker.createdManifest,
                replacedBackups: tracker.replacedBackups
            )
        }

        do {
            for (idx, src) in standardizedSources.enumerated() {
                try Task.checkCancellation()
                let srcParent = src.deletingLastPathComponent().standardizedFileURL

                // Same-folder Paste / Move / Copy handling:
                if srcParent.resolvingSymlinksInPath().path == canonicalDstDir.path {
                    if isMove {
                        topLevelResults.append(src)
                        continue
                    } else {
                        let disambiguatedDst = POSIXFileHelpers.disambiguatedDuplicateURL(for: src, in: dstDir)
                        try cloneTreeNonColliding(from: src, to: disambiguatedDst, tracker: &tracker)
                        tracker.createdTopArtifacts.append(disambiguatedDst)
                        topLevelResults.append(disambiguatedDst)
                        continue
                    }
                }

                let srcStat = POSIXFileHelpers.lstatInfo(at: src)
                let isDir = (srcStat?.isDirectory ?? false) && !(srcStat?.isSymlink ?? false)
                let targetURL = dstDir.appendingPathComponent(src.lastPathComponent, isDirectory: isDir).standardizedFileURL
                let remainingHint = max(0, standardizedSources.count - idx - 1)

                if let finalURL = try await transferNode(
                    from: src,
                    to: targetURL,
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

        tracker.report(currentItemURL: nil)
        await commitJournalIfNeeded(partial: false)

        return topLevelResults
    }

    private func transferNode(
        from src: URL,
        to dst: URL,
        isMove: Bool,
        remainingHint: Int,
        conflictHandler: ConflictHandler?,
        tracker: inout TransferTracker
    ) async throws -> URL? {
        try Task.checkCancellation()
        guard let initialSrcStat = POSIXFileHelpers.lstatInfo(at: src) else {
            throw FinderPlusError.itemNotFound(src)
        }

        // Fast path: No collision at `dst`!
        guard let initialDstStat = POSIXFileHelpers.lstatInfo(at: dst) else {
            if isMove {
                try moveNonColliding(from: src, to: dst, tracker: &tracker)
                tracker.recordMovedPair(from: src, to: dst)
            } else {
                try cloneTreeNonColliding(from: src, to: dst, tracker: &tracker)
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
        guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
            throw FinderPlusError.itemNotFound(src)
        }
        guard srcStat.isSameInode(as: initialSrcStat) else {
            throw FinderPlusError.ioFailure("Source item \"\(src.lastPathComponent)\" changed while resolving conflict.")
        }

        guard let dstStat = POSIXFileHelpers.lstatInfo(at: dst) else {
            // Destination was removed while awaiting user decision — proceed safely without collision!
            if isMove {
                try moveNonColliding(from: src, to: dst, tracker: &tracker)
                tracker.recordMovedPair(from: src, to: dst)
            } else {
                try cloneTreeNonColliding(from: src, to: dst, tracker: &tracker)
                tracker.createdTopArtifacts.append(dst)
            }
            return dst
        }

        if !dstStat.isSameInode(as: initialDstStat) && chosenResolution == .replace {
            throw FinderPlusError.ioFailure("Destination item \"\(dst.lastPathComponent)\" changed while resolving conflict.")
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
                try moveNonColliding(from: src, to: disambiguated, tracker: &tracker)
                tracker.recordMovedPair(from: src, to: disambiguated)
            } else {
                try cloneTreeNonColliding(from: src, to: disambiguated, tracker: &tracker)
                tracker.createdTopArtifacts.append(disambiguated)
            }
            return disambiguated

        case .replace:
            try replaceDestinationJournaled(from: src, at: dst, isMove: isMove, tracker: &tracker)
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
                    try moveNonColliding(from: src, to: disambiguated, tracker: &tracker)
                    tracker.recordMovedPair(from: src, to: disambiguated)
                } else {
                    try cloneTreeNonColliding(from: src, to: disambiguated, tracker: &tracker)
                    tracker.createdTopArtifacts.append(disambiguated)
                }
                return disambiguated
            }

            // NON-DESTRUCTIVE RECURSIVE FOLDER MERGE:
            // NEVER delete `dst` and NEVER record pre-existing `dst` in `createdManifest`!
            let fm = FileManager.default
            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
                    .map(\.standardizedFileURL)
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: src)
            }

            for (childIdx, srcChild) in children.enumerated() {
                let childStat = POSIXFileHelpers.lstatInfo(at: srcChild)
                let childIsDir = (childStat?.isDirectory ?? false) && !(childStat?.isSymlink ?? false)
                let dstChild = dst.appendingPathComponent(srcChild.lastPathComponent, isDirectory: childIsDir).standardizedFileURL
                let childRemaining = remainingHint + max(0, children.count - childIdx - 1)
                _ = try await transferNode(
                    from: srcChild,
                    to: dstChild,
                    isMove: isMove,
                    remainingHint: childRemaining,
                    conflictHandler: conflictHandler,
                    tracker: &tracker
                )
            }

            // If moving, atomically `rmdir` `src` — succeeds ONLY when completely empty (`ENOTEMPTY` safely leaves skipped files!).
            if isMove {
                _ = Darwin.rmdir(src.path)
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
        tracker: inout TransferTracker
    ) throws {
        guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
            throw FinderPlusError.itemNotFound(src)
        }

        let fm = FileManager.default
        if srcStat.isSymlink {
            let linkTarget = try fm.destinationOfSymbolicLink(atPath: src.path)
            if Darwin.symlink(linkTarget, dst.path) != 0 {
                throw FinderPlusError.ioFailure("symlink failed: \(String(cString: strerror(errno)))")
            }
            if let entry = POSIXFileHelpers.captureManifestEntry(at: dst) {
                tracker.createdManifest.append(entry)
            }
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

            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
                    .map(\.standardizedFileURL)
            } catch {
                // Record the created dir before throwing so mid-batch partial undo can still `rmdir` it.
                if let entry = POSIXFileHelpers.captureManifestEntry(at: dst) {
                    tracker.createdManifest.append(entry)
                }
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: src)
            }

            do {
                for child in children {
                    let childStat = POSIXFileHelpers.lstatInfo(at: child)
                    let childIsDir = (childStat?.isDirectory ?? false) && !(childStat?.isSymlink ?? false)
                    let dstChild = dst.appendingPathComponent(child.lastPathComponent, isDirectory: childIsDir).standardizedFileURL
                    try cloneTreeNonColliding(from: child, to: dstChild, tracker: &tracker)
                }
            } catch {
                if let entry = POSIXFileHelpers.captureManifestEntry(at: dst) {
                    tracker.createdManifest.append(entry)
                }
                throw error
            }

            _ = Darwin.chmod(dst.path, srcStat.mode & 0o7777)
            if let entry = POSIXFileHelpers.captureManifestEntry(at: dst) {
                tracker.createdManifest.append(entry)
            }
            return
        }

        try cloneSingleFile(from: src, to: dst, fileSize: srcStat.size, tracker: &tracker)
        if let entry = POSIXFileHelpers.captureManifestEntry(at: dst) {
            tracker.createdManifest.append(entry)
        }
    }

    private func cloneSingleFile(
        from src: URL,
        to dst: URL,
        fileSize: Int64,
        tracker: inout TransferTracker
    ) throws {
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_EXCL)
        let state = copyfile_state_alloc()
        defer { _ = copyfile_state_free(state) }

        let baseBytesBeforeFile = tracker.completedBytes

        final class CallbackContext {
            let baseBytes: Int64
            let fileURL: URL
            var latestCopiedInFile: Int64 = 0
            let reportDelta: (Int64, URL) -> Void

            init(baseBytes: Int64, fileURL: URL, reportDelta: @escaping (Int64, URL) -> Void) {
                self.baseBytes = baseBytes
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

        let context = CallbackContext(baseBytes: baseBytesBeforeFile, fileURL: src) { copiedSoFar, currentURL in
            guard let handler else { return }
            let elapsed = max(0.000_1, Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000_000.0)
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

        if state != nil && handler != nil {
            let callback: copyfile_callback_t = { what, stage, cState, _, _, ctx in
                guard what == COPYFILE_COPY_DATA,
                      stage == COPYFILE_PROGRESS,
                      let cState,
                      let ctx else {
                    return Int32(COPYFILE_CONTINUE)
                }
                var copied: off_t = 0
                if copyfile_state_get(cState, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                    let box = Unmanaged<CallbackContext>.fromOpaque(ctx).takeUnretainedValue()
                    box.latestCopiedInFile = Int64(copied)
                    box.reportDelta(Int64(copied), box.fileURL)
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
            Darwin.copyfile(src.path, dst.path, state, flags)
        }

        if rc != 0 {
            let err = errno
            if err != EEXIST,
               let partial = POSIXFileHelpers.lstatInfo(at: dst),
               !partial.isDirectory || partial.isSymlink {
                _ = Darwin.unlink(dst.path)
            }
            switch err {
            case ENOENT:
                throw FinderPlusError.itemNotFound(src)
            case EACCES, EPERM:
                throw FinderPlusError.permissionDenied(dst)
            case EEXIST:
                throw FinderPlusError.destinationAlreadyExists(dst)
            default:
                throw FinderPlusError.ioFailure("copyfile failed for \(src.lastPathComponent): \(String(cString: strerror(err)))")
            }
        }

        tracker.completedFiles += 1
        tracker.completedBytes = baseBytesBeforeFile + fileSize
        tracker.report(currentItemURL: src)
    }

    private func moveNonColliding(
        from src: URL,
        to dst: URL,
        tracker: inout TransferTracker
    ) throws {
        let subtreeStats = estimateWorkload(for: [src])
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
        let wasRootCreatedInThisBatch = tracker.createdManifest.contains { entry in
            entry.url.path == cleanDst.path
                && entry.device == Int32(displacedStat.device)
                && entry.inode == UInt64(displacedStat.inode)
        }

        let displacedIntraBatchMoveSource: URL? = tracker.movedPairs.first { origSrc, movedDst in
            guard movedDst.standardizedFileURL.path == cleanDst.path else { return false }
            if let recorded = tracker.movedDestinationInodes[origSrc] {
                return recorded.dev == displacedStat.device && recorded.ino == displacedStat.inode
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
                        backupURL: r.stageURL
                    ))
                    tracker.movedPairs.removeValue(forKey: r.origSrc)
                    tracker.movedDestinationInodes.removeValue(forKey: r.origSrc)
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
                        backupURL: stageBackupURL
                    ))
                    if let displacedIntraBatchMoveSource {
                        tracker.movedPairs.removeValue(forKey: displacedIntraBatchMoveSource)
                        tracker.movedDestinationInodes.removeValue(forKey: displacedIntraBatchMoveSource)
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

            let matchesExpected: Bool = if let expected = tracker.movedDestinationInodes[origSrc] {
                rawStat.st_dev == expected.dev && rawStat.st_ino == expected.ino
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
                try cloneTreeNonColliding(from: src, to: cleanDst, tracker: &tracker)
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
                              (!st.isDirectory || st.isSymlink),
                              Int32(st.device) == entry.device && UInt64(st.inode) == entry.inode else {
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
                      Int32(st.device) == item.device && UInt64(st.inode) == item.inode else {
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
                backupURL: finalBackupURL
            ))
        }
        for (origSrc, _) in descendantMovedEntries {
            tracker.movedPairs.removeValue(forKey: origSrc)
            tracker.movedDestinationInodes.removeValue(forKey: origSrc)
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
                    backupURL: persistentBackupURL
                ))
            } catch {
                tracker.replacedBackups.append(ReplacedItemBackupEntry(
                    destinationURL: restoreTarget,
                    backupURL: stagedRootURL
                ))
            }
        }

        // Case 1: `cleanDst` root itself was newly created earlier in this same batch (disposable intermediate):
        if wasRootCreatedInThisBatch && displacedIntraBatchMoveSource == nil {
            if let st = POSIXFileHelpers.lstatInfo(at: stageBackupURL), st.isDirectory && !st.isSymlink {
                _ = Darwin.chmod(stageBackupURL.path, mode_t(0o700))
            }
            try? fm.removeItem(at: stageBackupURL)
            restoreRelaxedDirectoryModes()
            return
        }

        // Case 2: `cleanDst` root was moved from `displacedIntraBatchMoveSource` earlier in this same batch,
        // OR Case 3: `cleanDst` pre-existed before this batch started (now stripped back to its exact pre-batch contents!).
        let backupRestoreTarget: URL
        if let displacedSrc = displacedIntraBatchMoveSource {
            tracker.movedPairs.removeValue(forKey: displacedSrc)
            tracker.movedDestinationInodes.removeValue(forKey: displacedSrc)
            backupRestoreTarget = displacedSrc
        } else {
            backupRestoreTarget = cleanDst
        }

        storeTopLevelStageBackup(stageBackupURL, restoreTarget: backupRestoreTarget)
        restoreRelaxedDirectoryModes()
    }

    private func estimateWorkload(for urls: [URL]) -> (fileCount: Int, byteCount: Int64) {
        var files = 0
        var bytes: Int64 = 0
        let fm = FileManager.default

        for url in urls {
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
