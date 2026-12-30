import Foundation
import Darwin
import FinderPlusCore

// MARK: - Persistent Identity & Operation-Owned Undo Manifests

/// Captures exact `(dev, ino, mode, size, mtime)` identity of a filesystem object without following symlinks.
public struct FileIdentitySnapshot: Codable, Sendable, Hashable {
    public let device: Int32
    public let inode: UInt64
    public let mode: UInt16
    public let size: Int64
    public let mtimeSec: Int64
    public let mtimeNsec: Int64

    public init(
        device: Int32,
        inode: UInt64,
        mode: UInt16,
        size: Int64,
        mtimeSec: Int64,
        mtimeNsec: Int64
    ) {
        self.device = device
        self.inode = inode
        self.mode = mode
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
    }

    public var fileType: mode_t { mode_t(mode) & S_IFMT }
    public var isDirectory: Bool { fileType == S_IFDIR }
    public var isSymlink: Bool { fileType == S_IFLNK }
    public var isRegularFile: Bool { fileType == S_IFREG }
    public var posixPermissions: mode_t { mode_t(mode) & 0o7777 }

    public static func capture(at url: URL) -> FileIdentitySnapshot? {
        guard let meta = POSIXFileHelpers.lstatInfo(at: url.standardizedFileURL) else {
            return nil
        }
        return from(meta)
    }

    static func from(_ meta: POSIXFileHelpers.StatMetadata) -> FileIdentitySnapshot {
        FileIdentitySnapshot(
            device: Int32(meta.device),
            inode: UInt64(meta.inode),
            mode: UInt16(meta.mode),
            size: meta.size,
            mtimeSec: meta.mtimeSec,
            mtimeNsec: meta.mtimeNsec
        )
    }

    static func from(_ st: Darwin.stat) -> FileIdentitySnapshot {
        FileIdentitySnapshot(
            device: Int32(st.st_dev),
            inode: UInt64(st.st_ino),
            mode: UInt16(st.st_mode),
            size: Int64(st.st_size),
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: Int64(st.st_mtimespec.tv_nsec)
        )
    }

    public func matches(
        _ other: FileIdentitySnapshot,
        verifyRegularFileMetadata: Bool = true
    ) -> Bool {
        guard device == other.device,
              inode == other.inode,
              fileType == other.fileType else {
            return false
        }
        if verifyRegularFileMetadata && isRegularFile {
            return size == other.size
                && mtimeSec == other.mtimeSec
                && mtimeNsec == other.mtimeNsec
        }
        return true
    }

    func matches(
        _ meta: POSIXFileHelpers.StatMetadata,
        verifyRegularFileMetadata: Bool = true
    ) -> Bool {
        matches(.from(meta), verifyRegularFileMetadata: verifyRegularFileMetadata)
    }

    func matches(
        _ st: Darwin.stat,
        verifyRegularFileMetadata: Bool = true
    ) -> Bool {
        matches(.from(st), verifyRegularFileMetadata: verifyRegularFileMetadata)
    }
}

/// Captures exact `(dev, inode, size, mtime)` identity of an item created by an operation
/// so `undoLastOperation()` NEVER recursively deletes user-added or user-modified files!
public struct CreatedArtifactManifestEntry: Codable, Sendable, Hashable {
    public let url: URL
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let device: Int32
    public let inode: UInt64
    public let size: Int64
    public let mtimeSec: Int64
    public let mtimeNsec: Int64

    public init(
        url: URL,
        isDirectory: Bool,
        isSymlink: Bool,
        device: Int32,
        inode: UInt64,
        size: Int64,
        mtimeSec: Int64,
        mtimeNsec: Int64
    ) {
        self.url = url.standardizedFileURL
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.device = device
        self.inode = inode
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
    }

    func matches(_ current: POSIXFileHelpers.StatMetadata) -> Bool {
        guard Int32(current.device) == device && UInt64(current.inode) == inode else {
            return false
        }
        if isDirectory {
            return current.isDirectory && !current.isSymlink
        }
        if isSymlink {
            return current.isSymlink
        }
        return current.isRegularFile
            && current.size == size
            && current.mtimeSec == mtimeSec
            && current.mtimeNsec == mtimeNsec
    }
}

/// Tracks a pre-existing item displaced by `.replace` and stored safely inside `UndoBackups/<opID>/...`.
public struct ReplacedItemBackupEntry: Codable, Sendable, Hashable {
    public let destinationURL: URL
    public let backupURL: URL
    public let backupIdentity: FileIdentitySnapshot?

    public init(
        destinationURL: URL,
        backupURL: URL,
        backupIdentity: FileIdentitySnapshot? = nil
    ) {
        self.destinationURL = destinationURL.standardizedFileURL
        self.backupURL = backupURL.standardizedFileURL
        self.backupIdentity = backupIdentity
    }
}

/// Tracks a moved or renamed item along with its verified post-operation destination identity.
public struct MovedItemManifestEntry: Codable, Sendable, Hashable {
    public let sourceURL: URL
    public let destinationURL: URL
    public let destinationIdentity: FileIdentitySnapshot

    public init(
        sourceURL: URL,
        destinationURL: URL,
        destinationIdentity: FileIdentitySnapshot
    ) {
        self.sourceURL = sourceURL.standardizedFileURL
        self.destinationURL = destinationURL.standardizedFileURL
        self.destinationIdentity = destinationIdentity
    }
}

/// Tracks a trashed item along with its verified identity inside Trash.
public struct TrashedItemManifestEntry: Codable, Sendable, Hashable {
    public let originalURL: URL
    public let trashedURL: URL
    public let trashedIdentity: FileIdentitySnapshot

    public init(
        originalURL: URL,
        trashedURL: URL,
        trashedIdentity: FileIdentitySnapshot
    ) {
        self.originalURL = originalURL.standardizedFileURL
        self.trashedURL = trashedURL.standardizedFileURL
        self.trashedIdentity = trashedIdentity
    }
}

/// Tracks an empty source directory removed during a `.merge` move along with its metadata so Undo restores it faithfully.
public struct RemovedDirectoryManifestEntry: Codable, Sendable, Hashable {
    public let url: URL
    public let posixMode: UInt16
    public let mtimeSec: Int64
    public let mtimeNsec: Int64
    public let extendedAttributes: [String: Data]

    public init(
        url: URL,
        posixMode: UInt16,
        mtimeSec: Int64 = 0,
        mtimeNsec: Int64 = 0,
        extendedAttributes: [String: Data] = [:]
    ) {
        self.url = url.standardizedFileURL
        self.posixMode = posixMode
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.extendedAttributes = extendedAttributes
    }

    static func capture(at url: URL) -> RemovedDirectoryManifestEntry? {
        let clean = url.standardizedFileURL
        guard let st = POSIXFileHelpers.lstatInfo(at: clean), st.isDirectory && !st.isSymlink else {
            return nil
        }
        let xattrs = captureExtendedAttributes(at: clean)
        return RemovedDirectoryManifestEntry(
            url: clean,
            posixMode: UInt16(st.mode & 0o7777),
            mtimeSec: st.mtimeSec,
            mtimeNsec: st.mtimeNsec,
            extendedAttributes: xattrs
        )
    }

    private static func captureExtendedAttributes(at url: URL) -> [String: Data] {
        let maxSingleXattrBytes = 64 * 1024
        let maxTotalXattrBytes = 256 * 1024

        let listSize = Darwin.listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard listSize > 0 else { return [:] }

        var nameBuf = [CChar](repeating: 0, count: listSize)
        let actualListSize = Darwin.listxattr(url.path, &nameBuf, listSize, XATTR_NOFOLLOW)
        guard actualListSize > 0 else { return [:] }

        var result: [String: Data] = [:]
        var totalCaptured = 0
        var offset = 0
        while offset < actualListSize {
            let name = nameBuf.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base.advanced(by: offset))
            }
            offset += name.utf8.count + 1
            guard !name.isEmpty else { continue }

            let valSize = Darwin.getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard valSize >= 0,
                  valSize <= maxSingleXattrBytes,
                  totalCaptured + valSize <= maxTotalXattrBytes else {
                continue
            }
            if valSize == 0 {
                result[name] = Data()
                continue
            }
            var data = Data(count: valSize)
            let readLen = data.withUnsafeMutableBytes { rawBuf in
                Darwin.getxattr(url.path, name, rawBuf.baseAddress, valSize, 0, XATTR_NOFOLLOW)
            }
            if readLen == valSize {
                result[name] = data
                totalCaptured += valSize
            }
        }
        return result
    }
}

enum ManifestIntegrity: String, Codable, Sendable, Hashable {
    case verified
    case legacyUnverified
    case captureFailed
}

struct UndoProgressState: Codable, Sendable, Equatable {
    var restoredRemovedSourceDirs: Set<String> = []
    var reversedMovedDestinations: Set<String> = []
    var unwoundCreatedArtifacts: Set<String> = []
    var restoredBackupURLs: Set<String> = []
    var restoredTrashURLs: Set<String> = []

    var isEmpty: Bool {
        restoredRemovedSourceDirs.isEmpty
            && reversedMovedDestinations.isEmpty
            && unwoundCreatedArtifacts.isEmpty
            && restoredBackupURLs.isEmpty
            && restoredTrashURLs.isEmpty
    }
}

struct JournalEntry: Codable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var manifestIntegrity: ManifestIntegrity
    var record: OperationRecord
    var createdManifest: [CreatedArtifactManifestEntry]
    var replacedBackups: [ReplacedItemBackupEntry]
    var movedManifest: [MovedItemManifestEntry]
    var trashedManifest: [TrashedItemManifestEntry]
    var removedSourceDirectories: [RemovedDirectoryManifestEntry]
    var undoProgress: UndoProgressState

    init(
        record: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry] = [],
        replacedBackups: [ReplacedItemBackupEntry] = [],
        movedManifest: [MovedItemManifestEntry] = [],
        trashedManifest: [TrashedItemManifestEntry] = [],
        removedSourceDirectories: [RemovedDirectoryManifestEntry] = [],
        schemaVersion: Int = JournalEntry.currentSchemaVersion,
        manifestIntegrity: ManifestIntegrity = .verified,
        undoProgress: UndoProgressState = UndoProgressState()
    ) {
        self.schemaVersion = schemaVersion
        self.manifestIntegrity = manifestIntegrity
        self.record = record
        self.createdManifest = createdManifest
        self.replacedBackups = replacedBackups
        self.movedManifest = movedManifest
        self.trashedManifest = trashedManifest
        self.removedSourceDirectories = removedSourceDirectories
        self.undoProgress = undoProgress
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case manifestIntegrity
        case record
        case createdManifest
        case replacedBackups
        case movedManifest
        case trashedManifest
        case removedSourceDirectories
        case undoProgress
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.schemaVersion = decodedVersion
        self.record = try container.decode(OperationRecord.self, forKey: .record)
        self.createdManifest = try container.decodeIfPresent([CreatedArtifactManifestEntry].self, forKey: .createdManifest) ?? []
        self.replacedBackups = try container.decodeIfPresent([ReplacedItemBackupEntry].self, forKey: .replacedBackups) ?? []
        self.movedManifest = try container.decodeIfPresent([MovedItemManifestEntry].self, forKey: .movedManifest) ?? []
        self.trashedManifest = try container.decodeIfPresent([TrashedItemManifestEntry].self, forKey: .trashedManifest) ?? []
        self.removedSourceDirectories = try container.decodeIfPresent([RemovedDirectoryManifestEntry].self, forKey: .removedSourceDirectories) ?? []
        self.undoProgress = try container.decodeIfPresent(UndoProgressState.self, forKey: .undoProgress) ?? UndoProgressState()

        if let decodedIntegrity = try container.decodeIfPresent(ManifestIntegrity.self, forKey: .manifestIntegrity) {
            self.manifestIntegrity = decodedIntegrity
        } else {
            self.manifestIntegrity = Self.inferLegacyIntegrity(
                schemaVersion: decodedVersion,
                record: self.record,
                createdManifest: self.createdManifest,
                movedManifest: self.movedManifest,
                trashedManifest: self.trashedManifest
            )
        }
    }

    static func inferLegacyIntegrity(
        schemaVersion: Int,
        record: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry],
        movedManifest: [MovedItemManifestEntry],
        trashedManifest: [TrashedItemManifestEntry]
    ) -> ManifestIntegrity {
        if schemaVersion < 1 {
            return .legacyUnverified
        }
        switch record.kind {
        case .createFolder, .createFile, .createSymlink, .copy, .duplicate:
            if createdManifest.isEmpty && (!record.resultURLs.isEmpty || !record.sourceURLs.isEmpty) {
                return .legacyUnverified
            }
            return .verified
        case .rename, .batchRename:
            if movedManifest.isEmpty && !record.urlPairs.isEmpty {
                return .legacyUnverified
            }
            return .verified
        case .move, .cutPaste:
            if movedManifest.isEmpty && (!record.urlPairs.isEmpty || !record.sourceURLs.isEmpty) {
                return .legacyUnverified
            }
            return .verified
        case .trash:
            if trashedManifest.isEmpty && !record.trashRecords.isEmpty {
                return .legacyUnverified
            }
            return .verified
        case .permanentDelete, .setTags, .setPermissions, .extractArchive, .createArchive:
            return .verified
        }
    }
}

private struct JournalStoreEnvelope: Codable, Sendable {
    let schemaVersion: Int
    let entries: [JournalEntry]
}

private extension OperationRecord {
    func withUndoable(_ undoable: Bool) -> OperationRecord {
        OperationRecord(
            id: id,
            kind: kind,
            summary: summary,
            sourceURLs: sourceURLs,
            resultURLs: resultURLs,
            trashRecords: trashRecords,
            urlPairs: urlPairs,
            timestamp: timestamp,
            isUndoable: undoable,
            wasUndone: wasUndone
        )
    }
}

/// Thread-safe persistent "Footprints" operation audit & undo journal (`Cmd+Z` & `Cmd+Y`).
/// Persists versioned `JournalEntry` manifests with full identity verification across created,
/// moved, renamed, trashed, replaced, and merged-empty-directory records, with preflight validation
/// and per-item completion tracking so partial failures are safely retryable.
public actor FootprintsJournal {
    public static let currentSchemaVersion = JournalEntry.currentSchemaVersion

    private let fileURL: URL
    private let maxRecords: Int
    private var entries: [JournalEntry]
    private var hasLoadedFromDisk: Bool = false
    private var lastPersistErrorMessage: String?

    public init(
        fileURL: URL = FinderPlusPaths.operationHistoryFileURL,
        maxRecords: Int = 250
    ) {
        self.fileURL = fileURL
        self.maxRecords = max(10, maxRecords)
        self.entries = []
    }

    /// Root directory for journaled `.replace` displaced backups (`<journalParent>/UndoBackups/<opID>`).
    nonisolated public func undoBackupDirectory(for operationID: UUID) -> URL {
        fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("UndoBackups", isDirectory: true)
            .appendingPathComponent(operationID.uuidString, isDirectory: true)
    }

    /// Returns the most recent persistence failure message, if any.
    public func lastPersistenceError() -> String? {
        lastPersistErrorMessage
    }

    /// Explicitly persists the journal to disk, throwing any I/O or encoding error.
    public func flush() throws {
        loadIfNeeded()
        try persist()
    }

    // MARK: - Recording & Querying

    public func record(
        _ operationRecord: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry] = [],
        replacedBackups: [ReplacedItemBackupEntry] = [],
        movedManifest: [MovedItemManifestEntry] = [],
        trashedManifest: [TrashedItemManifestEntry] = [],
        removedSourceDirectories: [RemovedDirectoryManifestEntry] = [],
        manifestComplete: Bool = true
    ) {
        do {
            try recordAndPersist(
                operationRecord,
                createdManifest: createdManifest,
                replacedBackups: replacedBackups,
                movedManifest: movedManifest,
                trashedManifest: trashedManifest,
                removedSourceDirectories: removedSourceDirectories,
                manifestComplete: manifestComplete
            )
        } catch {
            lastPersistErrorMessage = error.localizedDescription
        }
    }

    public func recordAndPersist(
        _ operationRecord: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry] = [],
        replacedBackups: [ReplacedItemBackupEntry] = [],
        movedManifest: [MovedItemManifestEntry] = [],
        trashedManifest: [TrashedItemManifestEntry] = [],
        removedSourceDirectories: [RemovedDirectoryManifestEntry] = [],
        manifestComplete: Bool = true
    ) throws {
        loadIfNeeded()

        let normalizedEntry = makeNormalizedEntry(
            record: operationRecord,
            createdManifest: createdManifest,
            replacedBackups: replacedBackups,
            movedManifest: movedManifest,
            trashedManifest: trashedManifest,
            removedSourceDirectories: removedSourceDirectories,
            manifestComplete: manifestComplete
        )

        entries.append(normalizedEntry)
        if entries.count > maxRecords {
            let overflowCount = entries.count - maxRecords
            let evicted = Array(entries.prefix(overflowCount))
            entries.removeFirst(overflowCount)
            for item in evicted {
                cleanupBackupDirectory(for: item.record.id)
            }
        }
        try persist()
    }

    /// Returns recorded operations ordered newest-first.
    public func history() -> [OperationRecord] {
        loadIfNeeded()
        return entries.reversed().map(\.record)
    }

    /// Reverses the most recent undoable operation that has not yet been undone.
    /// Returns the undone `OperationRecord` (with `wasUndone == true`), or `nil` if history has nothing undoable.
    public func undoLastOperation() throws -> OperationRecord? {
        try undoLastOperation(expectedRecordID: nil)
    }

    /// Atomically verifies `expectedRecordID` (when non-nil) matches the latest undoable record and reverses it
    /// within the same actor-isolated turn so concurrent operations cannot slip in between check and undo.
    public func undoLastOperation(expectedRecordID: UUID?) throws -> OperationRecord? {
        loadIfNeeded()
        guard let index = entries.lastIndex(where: { $0.record.isUndoable && !$0.record.wasUndone }) else {
            return nil
        }

        if let expectedRecordID, entries[index].record.id != expectedRecordID {
            return nil
        }

        do {
            try performReverse(at: index)
        } catch {
            // Persist any per-item undo progress recorded before the failure so retry resumes from unfinished items.
            do {
                try persist()
            } catch let persistErr {
                lastPersistErrorMessage = persistErr.localizedDescription
                throw FinderPlusError.ioFailure(
                    "\(error.localizedDescription) (additionally failed to persist undo progress: \(persistErr.localizedDescription))"
                )
            }
            throw error
        }

        entries[index].record.wasUndone = true
        let updated = entries[index].record
        try persist()
        cleanupBackupDirectory(for: updated.id)
        return updated
    }

    // MARK: - Entry Normalization & Integrity Enforcement

    private func makeNormalizedEntry(
        record: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry],
        replacedBackups: [ReplacedItemBackupEntry],
        movedManifest: [MovedItemManifestEntry],
        trashedManifest: [TrashedItemManifestEntry],
        removedSourceDirectories: [RemovedDirectoryManifestEntry],
        manifestComplete: Bool
    ) -> JournalEntry {
        var integrity: ManifestIntegrity = manifestComplete ? .verified : .captureFailed

        if integrity == .verified && record.isUndoable {
            switch record.kind {
            case .createFolder, .createFile, .createSymlink, .copy, .duplicate:
                if createdManifest.isEmpty && replacedBackups.isEmpty && !record.resultURLs.isEmpty {
                    integrity = .captureFailed
                }
            case .rename, .batchRename:
                if movedManifest.isEmpty && !record.urlPairs.isEmpty {
                    integrity = .captureFailed
                }
            case .move, .cutPaste:
                if movedManifest.isEmpty
                    && createdManifest.isEmpty
                    && replacedBackups.isEmpty
                    && removedSourceDirectories.isEmpty
                    && (!record.urlPairs.isEmpty || !record.sourceURLs.isEmpty) {
                    integrity = .captureFailed
                }
            case .trash:
                if trashedManifest.isEmpty && !record.trashRecords.isEmpty {
                    integrity = .captureFailed
                }
            case .permanentDelete, .setTags, .setPermissions, .extractArchive, .createArchive:
                break
            }
        }

        let normalizedRecord = (integrity == .verified) ? record : record.withUndoable(false)
        return JournalEntry(
            record: normalizedRecord,
            createdManifest: createdManifest,
            replacedBackups: replacedBackups,
            movedManifest: movedManifest,
            trashedManifest: trashedManifest,
            removedSourceDirectories: removedSourceDirectories,
            schemaVersion: JournalEntry.currentSchemaVersion,
            manifestIntegrity: integrity
        )
    }

    private func sanitizeLoadedEntry(_ entry: JournalEntry) -> JournalEntry {
        var copy = entry
        if copy.manifestIntegrity != .verified && copy.record.isUndoable {
            copy.record = copy.record.withUndoable(false)
        }
        return copy
    }

    // MARK: - Safe Preflighted & Retryable Reversal Engine

    private func performReverse(at index: Int) throws {
        let entry = entries[index]
        let record = entry.record

        guard entry.manifestIntegrity == .verified else {
            throw FinderPlusError.ioFailure(
                "Refusing undo for \"\(record.summary)\": record lacks a verified identity manifest."
            )
        }

        // Preflight ALL uncompleted items before mutating disk!
        try preflightReverse(for: entry)

        switch record.kind {
        case .createFolder, .createFile, .createSymlink, .copy, .duplicate:
            try unwindCreatedArtifacts(at: index)
            try restoreReplacedBackups(at: index)

        case .rename, .batchRename:
            try reverseMovedItems(at: index)

        case .move, .cutPaste:
            try restoreRemovedSourceDirectoriesSkeleton(at: index)
            try reverseMovedItems(at: index)
            if !entries[index].createdManifest.isEmpty {
                try unwindCreatedArtifacts(at: index)
            }
            try restoreReplacedBackups(at: index)
            applyRemovedSourceDirectoriesMetadata(entries[index].removedSourceDirectories)

        case .trash:
            try restoreTrashedItems(at: index)

        case .permanentDelete, .setTags, .setPermissions, .extractArchive, .createArchive:
            throw FinderPlusError.nothingToUndo
        }
    }

    private func preflightReverse(for entry: JournalEntry) throws {
        let record = entry.record
        let progress = entry.undoProgress

        // 1. Verify required replace backups exist and are accessible BEFORE touching any live file!
        for backup in entry.replacedBackups {
            if progress.restoredBackupURLs.contains(backup.backupURL.path) {
                continue
            }
            var st = Darwin.stat()
            if Darwin.lstat(backup.backupURL.path, &st) != 0 {
                let err = Darwin.errno
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(backup.backupURL)
                }
                throw FinderPlusError.ioFailure(
                    "Cannot undo: replace backup for \"\(backup.destinationURL.lastPathComponent)\" is missing or inaccessible (\(String(cString: strerror(err))))."
                )
            }
            let backupParent = backup.backupURL.deletingLastPathComponent()
            if Darwin.access(backupParent.path, R_OK | W_OK | X_OK) != 0 {
                let err = Darwin.errno
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(backupParent)
                }
                throw FinderPlusError.ioFailure(
                    "Cannot undo: backup directory for \"\(backup.destinationURL.lastPathComponent)\" is inaccessible (\(String(cString: strerror(err))))."
                )
            }
            if let expectedIdentity = backup.backupIdentity,
               !expectedIdentity.matches(st, verifyRegularFileMetadata: true) {
                throw FinderPlusError.ioFailure(
                    "Cannot undo: replace backup for \"\(backup.destinationURL.lastPathComponent)\" changed on disk."
                )
            }
        }

        // 2. Verify removed source directories can be restored (no non-directory occupying their path).
        for removedDir in entry.removedSourceDirectories {
            if progress.restoredRemovedSourceDirs.contains(removedDir.url.path) {
                continue
            }
            if let cur = POSIXFileHelpers.lstatInfo(at: removedDir.url),
               !(cur.isDirectory && !cur.isSymlink) {
                throw FinderPlusError.destinationAlreadyExists(removedDir.url)
            }
        }

        // 3. Kind-specific identity & conflict preflight.
        switch record.kind {
        case .createFolder, .createFile, .createSymlink, .copy, .duplicate:
            if entry.createdManifest.isEmpty && entry.replacedBackups.isEmpty && !record.resultURLs.isEmpty {
                throw FinderPlusError.ioFailure(
                    "Refusing destructive undo: operation record lacks verified artifact identity manifest."
                )
            }
            try preflightCreatedArtifacts(entry: entry)

        case .rename, .batchRename:
            if entry.movedManifest.isEmpty && !record.urlPairs.isEmpty {
                throw FinderPlusError.ioFailure(
                    "Refusing undo: rename record lacks verified destination identities."
                )
            }
            try preflightMovedItems(entry: entry)

        case .move, .cutPaste:
            if entry.movedManifest.isEmpty
                && entry.createdManifest.isEmpty
                && entry.replacedBackups.isEmpty
                && entry.removedSourceDirectories.isEmpty
                && (!record.urlPairs.isEmpty || !record.sourceURLs.isEmpty) {
                throw FinderPlusError.ioFailure(
                    "Refusing undo: move record lacks verified destination identities."
                )
            }
            try preflightMovedItems(entry: entry)
            if !entry.createdManifest.isEmpty {
                try preflightCreatedArtifacts(entry: entry)
            }

        case .trash:
            if entry.trashedManifest.isEmpty && !record.trashRecords.isEmpty {
                throw FinderPlusError.ioFailure(
                    "Refusing undo: trash record lacks verified trashed item identities."
                )
            }
            for item in entry.trashedManifest {
                if progress.restoredTrashURLs.contains(item.trashedURL.path) {
                    continue
                }
                guard let current = POSIXFileHelpers.lstatInfo(at: item.trashedURL) else {
                    throw FinderPlusError.itemNotFound(item.trashedURL)
                }
                guard item.trashedIdentity.matches(current, verifyRegularFileMetadata: true) else {
                    throw FinderPlusError.ioFailure(
                        "Refusing to restore \"\(item.originalURL.lastPathComponent)\" from Trash: item was modified or replaced."
                    )
                }
            }

        case .permanentDelete, .setTags, .setPermissions, .extractArchive, .createArchive:
            throw FinderPlusError.nothingToUndo
        }
    }

    private func preflightMovedItems(entry: JournalEntry) throws {
        let pending = entry.movedManifest.filter {
            !entry.undoProgress.reversedMovedDestinations.contains($0.destinationURL.path)
        }
        guard !pending.isEmpty else { return }

        var pendingReverseSourceInodes: [(dev: dev_t, ino: ino_t)] = []
        pendingReverseSourceInodes.reserveCapacity(pending.count)

        for item in pending {
            guard let current = POSIXFileHelpers.lstatInfo(at: item.destinationURL) else {
                throw FinderPlusError.itemNotFound(item.destinationURL)
            }
            guard item.destinationIdentity.matches(current, verifyRegularFileMetadata: true) else {
                throw FinderPlusError.ioFailure(
                    "Refusing to undo: \"\(item.destinationURL.lastPathComponent)\" was modified or replaced after the operation."
                )
            }
            pendingReverseSourceInodes.append((current.device, current.inode))
        }

        // Check that no reverse target (`item.sourceURL`) is occupied by an unrelated item outside this batch.
        for item in pending {
            if item.sourceURL.path == item.destinationURL.path { continue }
            if let occupying = POSIXFileHelpers.lstatInfo(at: item.sourceURL) {
                let belongsToBatch = pendingReverseSourceInodes.contains {
                    $0.dev == occupying.device && $0.ino == occupying.inode
                }
                if !belongsToBatch {
                    throw FinderPlusError.destinationAlreadyExists(item.sourceURL)
                }
            }
        }
    }

    private func preflightCreatedArtifacts(entry: JournalEntry) throws {
        let progress = entry.undoProgress
        let ordered = orderedCreatedArtifacts(entry.createdManifest)

        for item in ordered where !item.isDirectory {
            if progress.unwoundCreatedArtifacts.contains(item.url.path) {
                continue
            }
            guard let current = POSIXFileHelpers.lstatInfo(at: item.url) else {
                continue
            }
            let sameIdentity = Int32(current.device) == item.device && UInt64(current.inode) == item.inode
            if !sameIdentity {
                throw FinderPlusError.ioFailure(
                    "Refusing to undo: \"\(item.url.lastPathComponent)\" was replaced after the operation."
                )
            }
            if item.isSymlink {
                if !current.isSymlink {
                    throw FinderPlusError.ioFailure(
                        "Refusing to undo: symlink \"\(item.url.lastPathComponent)\" changed type."
                    )
                }
            } else {
                if !item.matches(current) {
                    throw FinderPlusError.ioFailure(
                        "Refusing to delete \"\(item.url.lastPathComponent)\" during undo because it was modified after creation."
                    )
                }
            }
        }
    }

    private func orderedCreatedArtifacts(_ manifest: [CreatedArtifactManifestEntry]) -> [CreatedArtifactManifestEntry] {
        manifest.sorted { lhs, rhs in
            let lDepth = lhs.url.pathComponents.count
            let rDepth = rhs.url.pathComponents.count
            if lDepth != rDepth {
                return lDepth > rDepth
            }
            if lhs.isDirectory != rhs.isDirectory {
                return !lhs.isDirectory
            }
            return lhs.url.path > rhs.url.path
        }
    }

    // MARK: - Reversal Execution Steps

    private func restoreRemovedSourceDirectoriesSkeleton(at index: Int) throws {
        let removedDirs = entries[index].removedSourceDirectories
            .sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }
        guard !removedDirs.isEmpty else { return }

        let fm = FileManager.default
        for dir in removedDirs {
            if entries[index].undoProgress.restoredRemovedSourceDirs.contains(dir.url.path) {
                continue
            }
            if let existing = POSIXFileHelpers.lstatInfo(at: dir.url) {
                if existing.isDirectory && !existing.isSymlink {
                    entries[index].undoProgress.restoredRemovedSourceDirs.insert(dir.url.path)
                    continue
                }
                throw FinderPlusError.destinationAlreadyExists(dir.url)
            }
            do {
                try fm.createDirectory(at: dir.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if Darwin.mkdir(dir.url.path, mode_t(0o700)) != 0 {
                    let err = Darwin.errno
                    if err != EEXIST {
                        if err == EACCES || err == EPERM {
                            throw FinderPlusError.permissionDenied(dir.url)
                        }
                        throw FinderPlusError.ioFailure(
                            "Failed to restore directory \"\(dir.url.lastPathComponent)\": \(String(cString: strerror(err)))"
                        )
                    }
                }
                entries[index].undoProgress.restoredRemovedSourceDirs.insert(dir.url.path)
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: dir.url)
            }
        }
    }

    private func applyRemovedSourceDirectoriesMetadata(_ removedDirs: [RemovedDirectoryManifestEntry]) {
        guard !removedDirs.isEmpty else { return }
        let deepestFirst = removedDirs.sorted { $0.url.pathComponents.count > $1.url.pathComponents.count }
        for dir in deepestFirst {
            guard let st = POSIXFileHelpers.lstatInfo(at: dir.url), st.isDirectory && !st.isSymlink else {
                continue
            }
            for (name, value) in dir.extendedAttributes {
                _ = value.withUnsafeBytes { rawBuf in
                    Darwin.setxattr(dir.url.path, name, rawBuf.baseAddress, value.count, 0, XATTR_NOFOLLOW)
                }
            }
            if dir.mtimeSec > 0 || dir.mtimeNsec > 0 {
                var times = [
                    timespec(tv_sec: Int(dir.mtimeSec), tv_nsec: Int(dir.mtimeNsec)),
                    timespec(tv_sec: Int(dir.mtimeSec), tv_nsec: Int(dir.mtimeNsec))
                ]
                _ = Darwin.utimensat(AT_FDCWD, dir.url.path, &times, AT_SYMLINK_NOFOLLOW)
            }
            _ = Darwin.chmod(dir.url.path, mode_t(dir.posixMode & 0o7777))
        }
    }

    private func reverseMovedItems(at index: Int) throws {
        let pending = entries[index].movedManifest.filter {
            !entries[index].undoProgress.reversedMovedDestinations.contains($0.destinationURL.path)
                && $0.sourceURL.path != $0.destinationURL.path
        }
        guard !pending.isEmpty else { return }

        if pending.count == 1 {
            let item = pending[0]
            try moveItemPreservingRestrictiveDirectoryMode(
                from: item.destinationURL,
                to: item.sourceURL,
                allowCaseOnlyRename: true
            )
            entries[index].undoProgress.reversedMovedDestinations.insert(item.destinationURL.path)
            return
        }

        // Detect whether the remaining batch contains any cycle, chain, or case-only collision.
        let reverseSourceLowerPaths = Set(pending.map { $0.destinationURL.path.lowercased() })
        var reverseSourceInodes: [(dev: dev_t, ino: ino_t)] = []
        reverseSourceInodes.reserveCapacity(pending.count)
        for item in pending {
            if let st = POSIXFileHelpers.lstatInfo(at: item.destinationURL) {
                reverseSourceInodes.append((st.device, st.inode))
            }
        }

        var requiresTwoPhase = false
        for item in pending {
            if reverseSourceLowerPaths.contains(item.sourceURL.path.lowercased()) {
                requiresTwoPhase = true
                break
            }
            if let dstStat = POSIXFileHelpers.lstatInfo(at: item.sourceURL),
               reverseSourceInodes.contains(where: { $0.dev == dstStat.device && $0.ino == dstStat.inode }) {
                requiresTwoPhase = true
                break
            }
        }

        if requiresTwoPhase {
            let pairs = pending.map { (source: $0.destinationURL, destination: $0.sourceURL) }
            try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: pairs)
            for item in pending {
                entries[index].undoProgress.reversedMovedDestinations.insert(item.destinationURL.path)
            }
            return
        }

        // Disjoint reverse moves: record completion per-item so partial failure is cleanly retryable.
        for item in pending {
            try moveItemPreservingRestrictiveDirectoryMode(
                from: item.destinationURL,
                to: item.sourceURL,
                allowCaseOnlyRename: false
            )
            entries[index].undoProgress.reversedMovedDestinations.insert(item.destinationURL.path)
        }
    }

    private func unwindCreatedArtifacts(at index: Int) throws {
        let entry = entries[index]
        guard entry.manifestIntegrity == .verified else {
            throw FinderPlusError.ioFailure(
                "Refusing destructive undo: operation record lacks verified artifact identity manifest."
            )
        }
        guard !entry.createdManifest.isEmpty else {
            if !entry.record.resultURLs.isEmpty && entry.replacedBackups.isEmpty {
                throw FinderPlusError.ioFailure(
                    "Refusing destructive undo: operation record lacks verified artifact identity manifest."
                )
            }
            return
        }

        // Temporarily add owner `rwx` (`0o700`) on any identity-verified operation-owned directories that have
        // restrictive modes (e.g. `0o555` cloned read-only folders), walking shallowest-first so nested `lstat`,
        // `unlink`, and `rmdir` succeed cleanly. Surviving owned directories have their original mode restored in `defer`.
        let ownedDirsShallowFirst = entry.createdManifest
            .filter(\.isDirectory)
            .sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }

        var relaxedOwnedDirectories: [(entry: CreatedArtifactManifestEntry, originalMode: mode_t)] = []
        for dirEntry in ownedDirsShallowFirst {
            guard let cur = POSIXFileHelpers.lstatInfo(at: dirEntry.url),
                  cur.isDirectory && !cur.isSymlink,
                  Int32(cur.device) == dirEntry.device && UInt64(cur.inode) == dirEntry.inode else {
                continue
            }
            let origMode = cur.mode & 0o7777
            if (origMode & 0o700) != 0o700 {
                if Darwin.chmod(dirEntry.url.path, origMode | 0o700) == 0 {
                    relaxedOwnedDirectories.append((dirEntry, origMode))
                }
            }
        }

        defer {
            for item in relaxedOwnedDirectories.reversed() {
                if let cur = POSIXFileHelpers.lstatInfo(at: item.entry.url),
                   cur.isDirectory && !cur.isSymlink,
                   Int32(cur.device) == item.entry.device && UInt64(cur.inode) == item.entry.inode {
                    _ = Darwin.chmod(item.entry.url.path, item.originalMode)
                }
            }
        }

        // Re-validate after relaxing restrictive parent directories (so files inside `0o555`/`0o000` dirs are checked too).
        try preflightCreatedArtifacts(entry: entries[index])

        let ordered = orderedCreatedArtifacts(entry.createdManifest)
        for item in ordered {
            if entries[index].undoProgress.unwoundCreatedArtifacts.contains(item.url.path) {
                continue
            }
            guard let current = POSIXFileHelpers.lstatInfo(at: item.url) else {
                entries[index].undoProgress.unwoundCreatedArtifacts.insert(item.url.path)
                continue
            }

            if item.isDirectory {
                guard Int32(current.device) == item.device && UInt64(current.inode) == item.inode,
                      current.isDirectory && !current.isSymlink else {
                    entries[index].undoProgress.unwoundCreatedArtifacts.insert(item.url.path)
                    continue
                }
                if Darwin.rmdir(item.url.path) != 0 {
                    let err = Darwin.errno
                    if err == ENOTEMPTY || err == EEXIST || err == ENOENT {
                        // User added new files inside this directory — preserve the directory and user files!
                        entries[index].undoProgress.unwoundCreatedArtifacts.insert(item.url.path)
                        continue
                    }
                    if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(item.url)
                    }
                    throw FinderPlusError.ioFailure("rmdir failed for \(item.url.lastPathComponent): \(String(cString: strerror(err)))")
                }
                entries[index].undoProgress.unwoundCreatedArtifacts.insert(item.url.path)
            } else {
                guard item.matches(current) else {
                    throw FinderPlusError.ioFailure(
                        "Refusing to undo: \"\(item.url.lastPathComponent)\" changed on disk during undo."
                    )
                }
                if Darwin.unlink(item.url.path) != 0 && Darwin.errno != ENOENT {
                    let err = Darwin.errno
                    if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(item.url)
                    }
                    throw FinderPlusError.ioFailure("unlink failed for \(item.url.lastPathComponent): \(String(cString: strerror(err)))")
                }
                entries[index].undoProgress.unwoundCreatedArtifacts.insert(item.url.path)
            }
        }
    }

    private func restoreReplacedBackups(at index: Int) throws {
        let backups = entries[index].replacedBackups
        guard !backups.isEmpty else { return }

        let fm = FileManager.default
        for item in backups.reversed() {
            if entries[index].undoProgress.restoredBackupURLs.contains(item.backupURL.path) {
                continue
            }
            var rawStat = Darwin.stat()
            guard Darwin.lstat(item.backupURL.path, &rawStat) == 0 else {
                let err = Darwin.errno
                if err == EACCES || err == EPERM {
                    throw FinderPlusError.permissionDenied(item.backupURL)
                }
                throw FinderPlusError.ioFailure(
                    "Cannot restore replace backup for \"\(item.destinationURL.lastPathComponent)\": \(String(cString: strerror(err)))"
                )
            }
            if let expectedIdentity = item.backupIdentity,
               !expectedIdentity.matches(rawStat, verifyRegularFileMetadata: true) {
                throw FinderPlusError.ioFailure(
                    "Refusing to restore replace backup for \"\(item.destinationURL.lastPathComponent)\": backup changed on disk."
                )
            }

            let dest = item.destinationURL.standardizedFileURL
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let restoreURL = POSIXFileHelpers.existsNoFollow(at: dest)
                ? POSIXFileHelpers.disambiguatedKeepBothURL(for: dest)
                : dest

            try moveItemPreservingRestrictiveDirectoryMode(
                from: item.backupURL,
                to: restoreURL,
                allowCaseOnlyRename: false
            )
            entries[index].undoProgress.restoredBackupURLs.insert(item.backupURL.path)
        }
    }

    private func restoreTrashedItems(at index: Int) throws {
        let trashedItems = entries[index].trashedManifest
        let fm = FileManager.default

        for item in trashedItems {
            if entries[index].undoProgress.restoredTrashURLs.contains(item.trashedURL.path) {
                continue
            }
            let trashed = item.trashedURL.standardizedFileURL
            guard let current = POSIXFileHelpers.lstatInfo(at: trashed) else {
                throw FinderPlusError.itemNotFound(trashed)
            }
            guard item.trashedIdentity.matches(current, verifyRegularFileMetadata: true) else {
                throw FinderPlusError.ioFailure(
                    "Refusing to restore \"\(item.originalURL.lastPathComponent)\" from Trash: item was modified or replaced."
                )
            }

            let origParent = item.originalURL.standardizedFileURL.deletingLastPathComponent()
            do {
                try fm.createDirectory(at: origParent, withIntermediateDirectories: true)
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: origParent)
            }

            let restoreTarget = POSIXFileHelpers.disambiguatedKeepBothURL(
                for: item.originalURL.standardizedFileURL
            )
            try moveItemPreservingRestrictiveDirectoryMode(
                from: trashed,
                to: restoreTarget,
                allowCaseOnlyRename: false
            )
            entries[index].undoProgress.restoredTrashURLs.insert(trashed.path)
        }
    }

    private func moveItemPreservingRestrictiveDirectoryMode(
        from sourceURL: URL,
        to destinationURL: URL,
        allowCaseOnlyRename: Bool
    ) throws {
        let src = sourceURL.standardizedFileURL
        let dst = destinationURL.standardizedFileURL
        let fm = FileManager.default

        guard let st = POSIXFileHelpers.lstatInfo(at: src) else {
            throw FinderPlusError.itemNotFound(src)
        }

        let dstParent = dst.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dstParent, withIntermediateDirectories: true)
        } catch {
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: dstParent)
        }

        // On Darwin/APFS, cross-parent `rename(2)` on a restrictive directory (e.g. `0o555`) fails with `EACCES`
        // because `..` must be updated. Temporarily add owner `0o700` on real directories and restore original mode.
        var origDirMode: mode_t?
        if st.isDirectory && !st.isSymlink && (st.mode & 0o700) != 0o700 {
            let masked = st.mode & 0o7777
            if Darwin.chmod(src.path, masked | 0o700) == 0 {
                origDirMode = masked
            }
        }

        do {
            if allowCaseOnlyRename {
                try POSIXFileHelpers.renameSingleItem(from: src, to: dst)
            } else {
                try fm.moveItem(at: src, to: dst)
            }
            if let origDirMode {
                _ = Darwin.chmod(dst.path, origDirMode)
            }
        } catch {
            if let origDirMode {
                _ = Darwin.chmod(src.path, origDirMode)
            }
            throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: dst)
        }
    }

    private func cleanupBackupDirectory(for operationID: UUID) {
        let dir = undoBackupDirectory(for: operationID)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }

        func relaxRealDirectoriesRecursively(_ url: URL) {
            guard let st = POSIXFileHelpers.lstatInfo(at: url), st.isDirectory && !st.isSymlink else {
                return
            }
            if (st.mode & 0o700) != 0o700 {
                _ = Darwin.chmod(url.path, mode_t(0o700))
            }
            guard let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else {
                return
            }
            for child in children {
                relaxRealDirectoriesRecursively(child)
            }
        }

        relaxRealDirectoriesRecursively(dir)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Versioned Persistence (v2 Envelope + v1 `[JournalEntry]` + Legacy v0 `[OperationRecord]`)

    private func loadIfNeeded() {
        guard !hasLoadedFromDisk else { return }
        hasLoadedFromDisk = true
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let envelope = try? decoder.decode(JournalStoreEnvelope.self, from: data) {
            entries = envelope.entries.suffix(maxRecords).map { sanitizeLoadedEntry($0) }
        } else if let decodedEntries = try? decoder.decode([JournalEntry].self, from: data) {
            entries = decodedEntries.suffix(maxRecords).map { sanitizeLoadedEntry($0) }
        } else if let legacyRecords = try? decoder.decode([OperationRecord].self, from: data) {
            entries = legacyRecords.suffix(maxRecords).map { legacyRecord in
                // Legacy v0 `[OperationRecord]` lacks verified artifact/destination identity manifests;
                // mark non-undoable so Undo can NEVER unlink or move arbitrary paths at `resultURLs`.
                JournalEntry(
                    record: legacyRecord.withUndoable(false),
                    schemaVersion: 0,
                    manifestIntegrity: .legacyUnverified
                )
            }
        }
    }

    private func persist() throws {
        do {
            let parent = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let envelope = JournalStoreEnvelope(
                schemaVersion: JournalEntry.currentSchemaVersion,
                entries: entries
            )
            let data = try encoder.encode(envelope)
            try data.write(to: fileURL, options: .atomic)
            lastPersistErrorMessage = nil
        } catch {
            lastPersistErrorMessage = error.localizedDescription
            throw FinderPlusError.ioFailure("Failed to persist Footprints journal: \(error.localizedDescription)")
        }
    }
}
