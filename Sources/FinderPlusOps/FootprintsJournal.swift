import Foundation
import Darwin
import FinderPlusCore

// MARK: - Operation-Owned Undo Manifests (Data-Loss-Proof Unwind & Journaled Replace)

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
}

/// Tracks a pre-existing item displaced by `.replace` and stored safely inside `UndoBackups/<opID>/...`.
public struct ReplacedItemBackupEntry: Codable, Sendable, Hashable {
    public let destinationURL: URL
    public let backupURL: URL

    public init(destinationURL: URL, backupURL: URL) {
        self.destinationURL = destinationURL.standardizedFileURL
        self.backupURL = backupURL.standardizedFileURL
    }
}

struct JournalEntry: Codable, Sendable {
    var record: OperationRecord
    var createdManifest: [CreatedArtifactManifestEntry]
    var replacedBackups: [ReplacedItemBackupEntry]

    init(
        record: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry] = [],
        replacedBackups: [ReplacedItemBackupEntry] = []
    ) {
        self.record = record
        self.createdManifest = createdManifest
        self.replacedBackups = replacedBackups
    }
}

/// Thread-safe persistent "Footprints" operation audit & undo journal (`Cmd+Z` & `Cmd+Y`).
/// Persists enriched `JournalEntry` manifests (with backward-compatible `[OperationRecord]` decoding)
/// so Undo verifies exact `(dev, inode, size, mtime)` before unlinking files, uses `Darwin.rmdir`
/// exclusively on created directories (preserving `ENOTEMPTY` if the user placed files inside!),
/// and restores `.replace`-displaced files from `UndoBackups/<opID>/`.
public actor FootprintsJournal {
    private let fileURL: URL
    private let maxRecords: Int
    private var entries: [JournalEntry]
    private var hasLoadedFromDisk: Bool = false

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

    // MARK: - Recording & Querying

    public func record(
        _ operationRecord: OperationRecord,
        createdManifest: [CreatedArtifactManifestEntry] = [],
        replacedBackups: [ReplacedItemBackupEntry] = []
    ) {
        loadIfNeeded()
        entries.append(JournalEntry(
            record: operationRecord,
            createdManifest: createdManifest,
            replacedBackups: replacedBackups
        ))
        if entries.count > maxRecords {
            let overflowCount = entries.count - maxRecords
            let evicted = Array(entries.prefix(overflowCount))
            entries.removeFirst(overflowCount)
            for item in evicted {
                cleanupBackupDirectory(for: item.record.id)
            }
        }
        persist()
    }

    /// Returns recorded operations ordered newest-first.
    public func history() -> [OperationRecord] {
        loadIfNeeded()
        return entries.reversed().map(\.record)
    }

    /// Reverses the most recent undoable operation that has not yet been undone.
    /// Returns the undone `OperationRecord` (with `wasUndone == true`), or `nil` if history has nothing undoable.
    public func undoLastOperation() throws -> OperationRecord? {
        loadIfNeeded()
        guard let index = entries.lastIndex(where: { $0.record.isUndoable && !$0.record.wasUndone }) else {
            return nil
        }

        let target = entries[index]
        try performReverse(for: target)

        entries[index].record.wasUndone = true
        cleanupBackupDirectory(for: target.record.id)
        let updated = entries[index].record
        persist()
        return updated
    }

    // MARK: - Safe Non-Destructive Reversal Engine

    private func performReverse(for entry: JournalEntry) throws {
        let record = entry.record
        let fm = FileManager.default

        switch record.kind {
        case .createFolder, .createFile, .createSymlink, .copy, .duplicate:
            try unwindCreatedArtifacts(entry: entry)
            try restoreReplacedBackups(entry.replacedBackups)

        case .rename:
            let pairs = record.urlPairs.map { (source: $0.value, destination: $0.key) }
            if pairs.count == 1 {
                try POSIXFileHelpers.renameSingleItem(from: pairs[0].source, to: pairs[0].destination)
            } else {
                try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: pairs)
            }

        case .batchRename:
            let reversePairs = record.urlPairs.map { (source: $0.value, destination: $0.key) }
            try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: reversePairs)

        case .move, .cutPaste:
            let reversePairs = record.urlPairs.map { (source: $0.value, destination: $0.key) }
            if !reversePairs.isEmpty {
                try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: reversePairs)
            } else if record.sourceURLs.count == record.resultURLs.count && entry.replacedBackups.isEmpty {
                let fallbackPairs = Array(zip(record.resultURLs, record.sourceURLs))
                    .map { (source: $0.0, destination: $0.1) }
                try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: fallbackPairs)
            }

            // Unwind any newly created wrapper directories strictly via `Darwin.rmdir` (never recursive `removeItem`).
            if !entry.createdManifest.isEmpty {
                try unwindCreatedArtifacts(entry: entry)
            } else {
                let candidateDirs = record.resultURLs
                    .map(\.standardizedFileURL)
                    .sorted { $0.pathComponents.count > $1.pathComponents.count }
                for dir in candidateDirs {
                    if let info = POSIXFileHelpers.lstatInfo(at: dir), info.isDirectory && !info.isSymlink {
                        _ = Darwin.rmdir(dir.path)
                    }
                }
            }

            try restoreReplacedBackups(entry.replacedBackups)

        case .trash:
            for trashRecord in record.trashRecords {
                let trashed = trashRecord.trashedURL.standardizedFileURL
                guard POSIXFileHelpers.existsNoFollow(at: trashed) else {
                    throw FinderPlusError.itemNotFound(trashed)
                }
                let origParent = trashRecord.originalURL.standardizedFileURL.deletingLastPathComponent()
                try fm.createDirectory(at: origParent, withIntermediateDirectories: true)
                let restoreTarget = POSIXFileHelpers.disambiguatedKeepBothURL(
                    for: trashRecord.originalURL.standardizedFileURL
                )
                do {
                    try fm.moveItem(at: trashed, to: restoreTarget)
                } catch {
                    throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: trashed)
                }
            }

        case .permanentDelete, .setTags, .setPermissions, .extractArchive, .createArchive:
            throw FinderPlusError.nothingToUndo
        }
    }

    private func unwindCreatedArtifacts(entry: JournalEntry) throws {
        // Legacy fallback when loaded from an older `[OperationRecord]` JSON without `createdManifest`:
        if entry.createdManifest.isEmpty {
            let sortedTargets = entry.record.resultURLs
                .map(\.standardizedFileURL)
                .sorted { $0.pathComponents.count > $1.pathComponents.count }
            for url in sortedTargets {
                guard let info = POSIXFileHelpers.lstatInfo(at: url) else { continue }
                if info.isDirectory && !info.isSymlink {
                    if Darwin.rmdir(url.path) != 0 && errno != ENOTEMPTY && errno != EEXIST && errno != ENOENT {
                        throw FinderPlusError.ioFailure("rmdir failed for \(url.lastPathComponent): \(String(cString: strerror(errno)))")
                    }
                } else {
                    if Darwin.unlink(url.path) != 0 && errno != ENOENT {
                        throw FinderPlusError.ioFailure("unlink failed for \(url.lastPathComponent): \(String(cString: strerror(errno)))")
                    }
                }
            }
            return
        }

        // Temporarily add owner `rwx` (`0o700`) on any identity-verified operation-owned directories that have
        // restrictive modes (e.g. `0o555` cloned read-only folders), walking shallowest-first so nested `lstat`,
        // `unlink`, and `rmdir` succeed cleanly. Any owned directory that survives undo (e.g. `ENOTEMPTY` due to
        // user-added files or Phase-1 modification abort) has its original mode restored in `defer`!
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

        // Order deepest paths first; at equal path depth, unlink leaf files/symlinks before `rmdir` on directories!
        let ordered = entry.createdManifest.sorted { lhs, rhs in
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

        // Phase 1: Pre-validate ALL regular files & symlinks in the manifest before mutating disk!
        // If the user edited or replaced a created/copied file, refuse destructive deletion cleanly.
        for item in ordered where !item.isDirectory {
            guard let current = POSIXFileHelpers.lstatInfo(at: item.url) else {
                // Already deleted by user; safe to skip.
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
                if current.isDirectory || current.isSymlink
                    || current.size != item.size
                    || current.mtimeSec != item.mtimeSec
                    || current.mtimeNsec != item.mtimeNsec {
                    throw FinderPlusError.ioFailure(
                        "Refusing to delete \"\(item.url.lastPathComponent)\" during undo because it was modified after creation."
                    )
                }
            }
        }

        // Phase 2: Unlink validated leaf files/symlinks via `Darwin.unlink` and remove created directories via `Darwin.rmdir`
        // (preserving `ENOTEMPTY` so user-added files inside created/copied directories survive 100% intact!).
        for item in ordered {
            guard let current = POSIXFileHelpers.lstatInfo(at: item.url) else {
                continue
            }
            let sameIdentity = Int32(current.device) == item.device && UInt64(current.inode) == item.inode
            guard sameIdentity else {
                if item.isDirectory {
                    continue
                }
                throw FinderPlusError.ioFailure(
                    "Refusing to undo: \"\(item.url.lastPathComponent)\" changed on disk during undo."
                )
            }

            if item.isDirectory {
                if Darwin.rmdir(item.url.path) != 0 {
                    let err = errno
                    if err == ENOTEMPTY || err == EEXIST || err == ENOENT {
                        // User added new files inside this directory — preserve the directory and user files!
                        continue
                    }
                    if err == EACCES || err == EPERM {
                        // Try temporarily adding owner write permission on parent if needed, else surface permissionDenied.
                        throw FinderPlusError.permissionDenied(item.url)
                    }
                    throw FinderPlusError.ioFailure("rmdir failed for \(item.url.lastPathComponent): \(String(cString: strerror(err)))")
                }
            } else {
                if Darwin.unlink(item.url.path) != 0 && errno != ENOENT {
                    let err = errno
                    if err == EACCES || err == EPERM {
                        throw FinderPlusError.permissionDenied(item.url)
                    }
                    throw FinderPlusError.ioFailure("unlink failed for \(item.url.lastPathComponent): \(String(cString: strerror(err)))")
                }
            }
        }
    }

    private func restoreReplacedBackups(_ backups: [ReplacedItemBackupEntry]) throws {
        guard !backups.isEmpty else { return }
        let fm = FileManager.default
        for item in backups.reversed() {
            guard let st = POSIXFileHelpers.lstatInfo(at: item.backupURL) else {
                continue
            }
            let dest = item.destinationURL.standardizedFileURL
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let restoreURL = POSIXFileHelpers.existsNoFollow(at: dest)
                ? POSIXFileHelpers.disambiguatedKeepBothURL(for: dest)
                : dest

            // On Darwin/APFS, cross-parent `rename(2)` on a restrictive directory (e.g. `0o555`) fails with `EACCES`
            // because `..` must be updated. Temporarily add owner `0o700` on real directories and restore original mode!
            var origDirMode: mode_t?
            if st.isDirectory && !st.isSymlink && (st.mode & 0o700) != 0o700 {
                let masked = st.mode & 0o7777
                if Darwin.chmod(item.backupURL.path, masked | 0o700) == 0 {
                    origDirMode = masked
                }
            }
            do {
                try fm.moveItem(at: item.backupURL, to: restoreURL)
                if let origDirMode {
                    _ = Darwin.chmod(restoreURL.path, origDirMode)
                }
            } catch {
                if let origDirMode {
                    _ = Darwin.chmod(item.backupURL.path, origDirMode)
                }
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: dest)
            }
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

    // MARK: - Persistence (Enriched `JournalEntry` + Backward-Compatible `[OperationRecord]` Fallback)

    private func loadIfNeeded() {
        guard !hasLoadedFromDisk else { return }
        hasLoadedFromDisk = true
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decodedEntries = try? decoder.decode([JournalEntry].self, from: data) {
            entries = Array(decodedEntries.suffix(maxRecords))
        } else if let legacyRecords = try? decoder.decode([OperationRecord].self, from: data) {
            entries = legacyRecords.suffix(maxRecords).map { JournalEntry(record: $0) }
        }
    }

    private func persist() {
        do {
            let parent = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Best-effort persistence; never crash live file operations if Application Support is read-only.
        }
    }
}
