import Foundation
import FinderPlusCore

/// Live-diff multi-rule Batch Rename engine with on-disk unselected sibling collision detection
/// and cycle-safe two-phase atomic rename via `.fp-rename-<uuid>` intermediates.
public struct BatchRenameService: BatchRenameServiceProtocol, Sendable {
    public let journal: FootprintsJournal

    public init(journal: FootprintsJournal = FootprintsJournal()) {
        self.journal = journal
    }

    public func previewRename(
        items: [FileItem],
        rules: [BatchRenameRule]
    ) async -> [BatchRenamePreviewItem] {
        guard !items.isEmpty else { return [] }

        let basePreviews = BatchRenameEvaluator.evaluate(items: items, rules: rules)

        // Group selected source filenames per parent directory so we can detect collisions against
        // UNSELECTED sibling files on disk while allowing cycle/chain renames within the selected batch
        // (e.g. `1.txt -> 2.txt, 2.txt -> 3.txt` or `a.txt <-> b.txt` or case-only `a.txt -> A.TXT`).
        var selectedLowerNamesByDir: [URL: Set<String>] = [:]
        for item in items {
            let parent = item.url.standardizedFileURL.deletingLastPathComponent()
            selectedLowerNamesByDir[parent, default: []].insert(item.name.lowercased())
        }

        var unselectedSiblingMapByDir: [URL: [String: String]] = [:]
        let fm = FileManager.default
        for (parentDir, selectedSet) in selectedLowerNamesByDir {
            guard let onDiskNames = try? fm.contentsOfDirectory(atPath: parentDir.path) else {
                continue
            }
            var unselected: [String: String] = [:]
            for diskName in onDiskNames {
                let lower = diskName.lowercased()
                if !selectedSet.contains(lower) {
                    unselected[lower] = diskName
                }
            }
            unselectedSiblingMapByDir[parentDir] = unselected
        }

        return basePreviews.map { preview in
            guard preview.isChanged else { return preview }
            let parent = preview.sourceURL.standardizedFileURL.deletingLastPathComponent()
            let lowerProposed = preview.proposedName.lowercased()
            if let existingSibling = unselectedSiblingMapByDir[parent]?[lowerProposed] {
                return BatchRenamePreviewItem(
                    sourceURL: preview.sourceURL,
                    originalName: preview.originalName,
                    proposedName: preview.proposedName,
                    proposedURL: preview.proposedURL,
                    hasConflict: true,
                    validationError: preview.validationError ?? "Collides with existing item \"\(existingSibling)\""
                )
            }
            return preview
        }
    }

    public func applyRename(previewItems: [BatchRenamePreviewItem]) async throws -> [URL] {
        guard !previewItems.isEmpty else { return [] }

        for item in previewItems where item.isChanged {
            if let validationError = item.validationError {
                throw FinderPlusError.invalidFilename(validationError)
            }
            if item.hasConflict {
                throw FinderPlusError.destinationAlreadyExists(item.proposedURL)
            }
            try POSIXFileHelpers.validateFilename(item.proposedName)
        }

        let changedItems = previewItems.filter(\.isChanged)
        guard !changedItems.isEmpty else {
            return previewItems.map(\.sourceURL)
        }

        let pairs = changedItems.map {
            (source: $0.sourceURL.standardizedFileURL, destination: $0.proposedURL.standardizedFileURL)
        }

        try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: pairs)

        let urlPairs = Dictionary(uniqueKeysWithValues: pairs)
        await journal.record(OperationRecord(
            kind: .batchRename,
            summary: "Batch renamed \(changedItems.count) item(s)",
            sourceURLs: pairs.map(\.source),
            resultURLs: pairs.map(\.destination),
            urlPairs: urlPairs
        ))

        return previewItems.map { item in
            item.isChanged ? item.proposedURL.standardizedFileURL : item.sourceURL.standardizedFileURL
        }
    }
}
