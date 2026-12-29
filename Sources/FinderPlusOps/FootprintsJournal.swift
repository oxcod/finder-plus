import Foundation
import FinderPlusCore

/// Thread-safe persistent "Footprints" operation audit & undo journal (`Cmd+Z` & `Cmd+Y`).
/// Shared across `MergeFirstFileOperationsService` and `BatchRenameService` so every reversible
/// create, rename, batch rename, copy, duplicate, move, cut-paste, symlink, and trash operation
/// can be cleanly undone in LIFO order.
public actor FootprintsJournal {
    private let fileURL: URL
    private let maxRecords: Int
    private var records: [OperationRecord]
    private var hasLoadedFromDisk: Bool = false

    public init(
        fileURL: URL = FinderPlusPaths.operationHistoryFileURL,
        maxRecords: Int = 250
    ) {
        self.fileURL = fileURL
        self.maxRecords = max(10, maxRecords)
        self.records = []
    }

    // MARK: - Recording & Querying

    public func record(_ entry: OperationRecord) {
        loadIfNeeded()
        records.append(entry)
        if records.count > maxRecords {
            records.removeFirst(records.count - maxRecords)
        }
        persist()
    }

    /// Returns recorded operations ordered newest-first.
    public func history() -> [OperationRecord] {
        loadIfNeeded()
        return Array(records.reversed())
    }

    /// Reverses the most recent undoable operation that has not yet been undone.
    /// Returns the undone `OperationRecord` (with `wasUndone == true`), or `nil` if history has nothing undoable.
    public func undoLastOperation() throws -> OperationRecord? {
        loadIfNeeded()
        guard let index = records.lastIndex(where: { $0.isUndoable && !$0.wasUndone }) else {
            return nil
        }

        let target = records[index]
        try performReverse(for: target)

        records[index].wasUndone = true
        let updated = records[index]
        persist()
        return updated
    }

    // MARK: - Reversal Engine

    private func performReverse(for record: OperationRecord) throws {
        let fm = FileManager.default

        switch record.kind {
        case .createFolder, .createFile, .createSymlink, .copy, .duplicate:
            // Remove newly created items deepest-path-first so merged copies never delete pre-existing parent folders
            // or pre-existing sibling files inside a merged folder!
            let sortedTargets = record.resultURLs
                .map(\.standardizedFileURL)
                .sorted { $0.pathComponents.count > $1.pathComponents.count }

            for url in sortedTargets {
                guard let info = POSIXFileHelpers.lstatInfo(at: url) else { continue }
                if info.isDirectory && !info.isSymlink {
                    // For a directory recorded in `resultURLs`, only remove it if empty or if all contents were created by this op.
                    // Top-level non-merged folder copies record the newly created root folder, whereas merged copies record only
                    // newly created leaf files and newly created subfolders!
                    do {
                        try fm.removeItem(at: url)
                    } catch {
                        throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: url)
                    }
                } else {
                    do {
                        try fm.removeItem(at: url)
                    } catch {
                        throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: url)
                    }
                }
            }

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
            // Reverse every `originalURL -> movedDestinationURL` pair.
            let reversePairs = record.urlPairs.map { (source: $0.value, destination: $0.key) }
            if !reversePairs.isEmpty {
                try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: reversePairs)
            } else if record.sourceURLs.count == record.resultURLs.count {
                let fallbackPairs = Array(zip(record.resultURLs, record.sourceURLs))
                    .map { (source: $0.0, destination: $0.1) }
                try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: fallbackPairs)
            }
            // Clean up any newly created empty wrapper directories recorded in `resultURLs` during merged moves.
            let candidateDirs = record.resultURLs
                .map(\.standardizedFileURL)
                .sorted { $0.pathComponents.count > $1.pathComponents.count }
            for dir in candidateDirs {
                guard let info = POSIXFileHelpers.lstatInfo(at: dir), info.isDirectory, !info.isSymlink else {
                    continue
                }
                if let contents = try? fm.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                    try? fm.removeItem(at: dir)
                }
            }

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

    // MARK: - Persistence

    private func loadIfNeeded() {
        guard !hasLoadedFromDisk else { return }
        hasLoadedFromDisk = true
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([OperationRecord].self, from: data) {
            records = Array(decoded.suffix(maxRecords))
        }
    }

    private func persist() {
        do {
            let parent = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(records)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Best-effort persistence; never crash live file operations if Application Support is read-only.
        }
    }
}
