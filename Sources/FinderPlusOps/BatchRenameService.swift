import Foundation
import Darwin
import FinderPlusCore

/// Thread-safe bounded cache capturing source `(dev, ino, type, size, mtime)` snapshots during `previewRename`
/// so `applyRename` can detect external modifications or replacements between preview and execution.
private final class PreviewIdentityStore: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshotsByURL: [URL: FileIdentitySnapshot] = [:]
    private var insertionOrder: [URL] = []
    private let maxEntries = 2_048

    func record(url: URL, identity: FileIdentitySnapshot) {
        let key = url.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        if snapshotsByURL[key] == nil {
            insertionOrder.append(key)
        }
        snapshotsByURL[key] = identity
        while snapshotsByURL.count > maxEntries, !insertionOrder.isEmpty {
            let evicted = insertionOrder.removeFirst()
            snapshotsByURL.removeValue(forKey: evicted)
        }
    }

    func snapshot(for url: URL) -> FileIdentitySnapshot? {
        let key = url.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        return snapshotsByURL[key]
    }

    func remove(urls: [URL]) {
        lock.lock()
        defer { lock.unlock() }
        for url in urls {
            snapshotsByURL.removeValue(forKey: url.standardizedFileURL)
        }
    }
}

/// Live-diff multi-rule Batch Rename engine with on-disk unselected sibling collision detection,
/// source-identity verification, reconstructed same-parent destination URLs, and cycle-safe two-phase atomic rename.
public struct BatchRenameService: BatchRenameServiceProtocol, Sendable {
    public let journal: FootprintsJournal
    private let previewIdentities = PreviewIdentityStore()

    public init(journal: FootprintsJournal = FootprintsJournal()) {
        self.journal = journal
    }

    public func previewRename(
        items: [FileItem],
        rules: [BatchRenameRule]
    ) async -> [BatchRenamePreviewItem] {
        guard !items.isEmpty else { return [] }

        for item in items {
            let standardized = item.url.standardizedFileURL
            if let snapshot = FileIdentitySnapshot.capture(at: standardized) {
                previewIdentities.record(url: standardized, identity: snapshot)
            }
        }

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
        try await applyRename(previewItems: previewItems, expectedSourceIdentities: [:])
    }

    /// Applies batch rename while verifying reconstructed same-parent destinations, source/destination uniqueness,
    /// and source identities (from `expectedSourceIdentities` or cached from `previewRename`).
    public func applyRename(
        previewItems: [BatchRenamePreviewItem],
        expectedSourceIdentities: [URL: FileIdentitySnapshot]
    ) async throws -> [URL] {
        guard !previewItems.isEmpty else { return [] }

        let normalizedExpected: [URL: FileIdentitySnapshot] = Dictionary(
            expectedSourceIdentities.map { ($0.key.standardizedFileURL, $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )

        var seenSourcePaths = Set<String>()
        var seenSourceInodes: [(dev: dev_t, ino: ino_t)] = []
        var seenFinalKeys = Set<String>()

        struct ResolvedItem {
            let sourceURL: URL
            let destinationURL: URL
            let isChanged: Bool
        }
        var resolvedItems: [ResolvedItem] = []
        resolvedItems.reserveCapacity(previewItems.count)

        for item in previewItems {
            let src = item.sourceURL.standardizedFileURL
            let parentDir = src.deletingLastPathComponent().standardizedFileURL

            // Enforce unique sources by path and inode across the batch.
            guard seenSourcePaths.insert(src.path).inserted else {
                throw FinderPlusError.ioFailure("Duplicate source item \"\(src.lastPathComponent)\" in batch rename.")
            }
            guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
            if seenSourceInodes.contains(where: { $0.dev == srcStat.device && $0.ino == srcStat.inode }) {
                throw FinderPlusError.ioFailure("Duplicate source identity for \"\(src.lastPathComponent)\" in batch rename.")
            }
            seenSourceInodes.append((srcStat.device, srcStat.inode))

            // Verify source identity if provided explicitly or captured during `previewRename`.
            if let expectedIdentity = normalizedExpected[src] ?? previewIdentities.snapshot(for: src) {
                guard expectedIdentity.matches(srcStat, verifyRegularFileMetadata: true) else {
                    throw FinderPlusError.ioFailure(
                        "Refusing batch rename: \"\(src.lastPathComponent)\" changed on disk after preview."
                    )
                }
            }

            if !item.isChanged {
                let unchangedKey = "\(parentDir.path)\u{0}\(src.lastPathComponent.lowercased())"
                guard seenFinalKeys.insert(unchangedKey).inserted else {
                    throw FinderPlusError.destinationAlreadyExists(src)
                }
                resolvedItems.append(ResolvedItem(sourceURL: src, destinationURL: src, isChanged: false))
                continue
            }

            if let validationError = item.validationError {
                throw FinderPlusError.invalidFilename(validationError)
            }
            try POSIXFileHelpers.validateFilename(item.proposedName)
            if src.lastPathComponent != item.originalName {
                throw FinderPlusError.ioFailure(
                    "Stale batch rename preview: expected \"\(item.originalName)\" but found \"\(src.lastPathComponent)\"."
                )
            }

            // Reconstruct destination strictly inside `sourceURL.deletingLastPathComponent()` using validated `proposedName`
            // — NEVER trust an externally supplied `proposedURL`!
            let isRealDir = srcStat.isDirectory && !srcStat.isSymlink
            let reconstructedDst = parentDir
                .appendingPathComponent(item.proposedName, isDirectory: isRealDir)
                .standardizedFileURL

            if item.hasConflict {
                throw FinderPlusError.destinationAlreadyExists(reconstructedDst)
            }

            let finalKey = "\(parentDir.path)\u{0}\(item.proposedName.lowercased())"
            guard seenFinalKeys.insert(finalKey).inserted else {
                throw FinderPlusError.destinationAlreadyExists(reconstructedDst)
            }

            resolvedItems.append(ResolvedItem(
                sourceURL: src,
                destinationURL: reconstructedDst,
                isChanged: src.path != reconstructedDst.path
            ))
        }

        let changedItems = resolvedItems.filter(\.isChanged)
        guard !changedItems.isEmpty else {
            return resolvedItems.map(\.sourceURL)
        }

        let pairs = changedItems.map { (source: $0.sourceURL, destination: $0.destinationURL) }
        try POSIXFileHelpers.executeCycleSafeBatchMove(pairs: pairs)

        var movedManifest: [MovedItemManifestEntry] = []
        movedManifest.reserveCapacity(pairs.count)
        var manifestComplete = true
        for (src, dst) in pairs {
            if let identity = FileIdentitySnapshot.capture(at: dst) {
                movedManifest.append(MovedItemManifestEntry(
                    sourceURL: src,
                    destinationURL: dst,
                    destinationIdentity: identity
                ))
            } else {
                manifestComplete = false
            }
        }

        previewIdentities.remove(urls: pairs.map(\.source))

        let urlPairs = Dictionary(uniqueKeysWithValues: pairs)
        await journal.record(
            OperationRecord(
                kind: .batchRename,
                summary: "Batch renamed \(changedItems.count) item(s)",
                sourceURLs: pairs.map(\.source),
                resultURLs: pairs.map(\.destination),
                urlPairs: urlPairs,
                isUndoable: manifestComplete
            ),
            movedManifest: movedManifest,
            manifestComplete: manifestComplete
        )

        return resolvedItems.map(\.destinationURL)
    }
}
