import Foundation
import FinderPlusCore

/// Persistent Stash Shelf (Drop Stack) actor supporting live `AsyncStream<[ShelfItem]>` broadcasts,
/// deduplicated staging across directories, and concurrency-safe batch `moveAll` / `copyAll`.
public actor ShelfService: ShelfServiceProtocol {
    private let storageFileURL: URL
    private var stagedItems: [ShelfItem] = []
    private var hasLoadedFromDisk: Bool = false
    private var continuations: [UUID: AsyncStream<[ShelfItem]>.Continuation] = [:]

    public init(storageFileURL: URL = FinderPlusPaths.shelfFileURL) {
        self.storageFileURL = storageFileURL
    }

    public func items() async -> [ShelfItem] {
        loadIfNeeded()
        return stagedItems
    }

    nonisolated public func observeItems() -> AsyncStream<[ShelfItem]> {
        let subscriberID = UUID()
        return AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                Task {
                    await self.removeSubscriber(subscriberID)
                }
            }
            Task {
                await self.registerSubscriber(subscriberID, continuation: continuation)
            }
        }
    }

    @discardableResult
    public func add(urls: [URL]) async -> [ShelfItem] {
        loadIfNeeded()
        guard !urls.isEmpty else { return stagedItems }

        var existingURLs = Set(stagedItems.map { $0.url.standardizedFileURL })
        var didMutate = false

        for rawURL in urls {
            let cleanURL = rawURL.standardizedFileURL
            guard !existingURLs.contains(cleanURL) else { continue }

            let stat = POSIXFileHelpers.lstatInfo(at: cleanURL)
            let isDir = (stat?.isDirectory ?? false) && !(stat?.isSymlink ?? false)
            let size = (stat?.isRegularFile ?? false) ? (stat?.size ?? 0) : 0

            stagedItems.append(ShelfItem(
                url: cleanURL,
                name: cleanURL.lastPathComponent,
                isDirectory: isDir,
                logicalSize: size
            ))
            existingURLs.insert(cleanURL)
            didMutate = true
        }

        if didMutate {
            persistAndBroadcast()
        }
        return stagedItems
    }

    public func remove(ids: Set<UUID>) async {
        loadIfNeeded()
        guard !ids.isEmpty else { return }
        let beforeCount = stagedItems.count
        stagedItems.removeAll { ids.contains($0.id) }
        if stagedItems.count != beforeCount {
            persistAndBroadcast()
        }
    }

    public func clear() async {
        loadIfNeeded()
        guard !stagedItems.isEmpty else { return }
        stagedItems.removeAll()
        persistAndBroadcast()
    }

    public func moveAll(
        to destinationDirectory: URL,
        using fileOps: any FileOperationsServiceProtocol,
        conflictHandler: ConflictHandler?
    ) async throws -> [URL] {
        loadIfNeeded()
        guard !stagedItems.isEmpty else { return [] }

        // Snapshot `(id, url, originalInode)` BEFORE `await` so:
        // 1. Items added concurrently while `moveItems` awaits conflict dialogs are NEVER dropped, and
        // 2. Items skipped during conflict resolution (whose source remains intact at `url`) stay on the shelf!
        struct SubmittedEntry {
            let id: UUID
            let url: URL
            let preMoveStat: POSIXFileHelpers.StatMetadata?
        }
        let submitted: [SubmittedEntry] = stagedItems.map { item in
            let cleanURL = item.url.standardizedFileURL
            return SubmittedEntry(
                id: item.id,
                url: cleanURL,
                preMoveStat: POSIXFileHelpers.lstatInfo(at: cleanURL)
            )
        }

        let canonicalDestDir = destinationDirectory.resolvingSymlinksInPath().standardizedFileURL
        let movedURLs = try await fileOps.moveItems(
            from: submitted.map(\.url),
            to: destinationDirectory,
            conflictHandler: conflictHandler,
            progressHandler: nil
        )
        let movedStandardizedSet = Set(movedURLs.map(\.standardizedFileURL))

        var movedItemIDs = Set<UUID>()
        for entry in submitted {
            let currentStat = POSIXFileHelpers.lstatInfo(at: entry.url)
            let sameParentAsDestination = entry.url
                .deletingLastPathComponent()
                .resolvingSymlinksInPath()
                .standardizedFileURL.path == canonicalDestDir.path

            if sameParentAsDestination {
                if movedStandardizedSet.contains(entry.url) {
                    movedItemIDs.insert(entry.id)
                }
            } else if currentStat == nil {
                // Source moved out of its original location!
                movedItemIDs.insert(entry.id)
            } else if let pre = entry.preMoveStat, let cur = currentStat, !pre.isSameInode(as: cur) {
                movedItemIDs.insert(entry.id)
            }
        }

        let beforeCount = stagedItems.count
        stagedItems.removeAll { !$0.isPinned && movedItemIDs.contains($0.id) }
        if stagedItems.count != beforeCount {
            persistAndBroadcast()
        }
        return movedURLs
    }

    public func copyAll(
        to destinationDirectory: URL,
        using fileOps: any FileOperationsServiceProtocol,
        conflictHandler: ConflictHandler?
    ) async throws -> [URL] {
        loadIfNeeded()
        guard !stagedItems.isEmpty else { return [] }

        let urlsToCopy = stagedItems.map(\.url)
        return try await fileOps.copyItems(
            from: urlsToCopy,
            to: destinationDirectory,
            conflictHandler: conflictHandler,
            progressHandler: nil
        )
    }

    // MARK: - Subscribers & Persistence

    private func registerSubscriber(
        _ id: UUID,
        continuation: AsyncStream<[ShelfItem]>.Continuation
    ) {
        loadIfNeeded()
        continuations[id] = continuation
        continuation.yield(stagedItems)
    }

    private func removeSubscriber(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func loadIfNeeded() {
        guard !hasLoadedFromDisk else { return }
        hasLoadedFromDisk = true
        guard FileManager.default.fileExists(atPath: storageFileURL.path),
              let data = try? Data(contentsOf: storageFileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([ShelfItem].self, from: data) {
            var seen = Set<URL>()
            stagedItems = decoded.filter { seen.insert($0.url.standardizedFileURL).inserted }
        }
    }

    private func persistAndBroadcast() {
        do {
            try FileManager.default.createDirectory(
                at: storageFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(stagedItems)
            try data.write(to: storageFileURL, options: .atomic)
        } catch {
            // Best-effort persistence.
        }

        let snapshot = stagedItems
        for continuation in continuations.values {
            continuation.yield(snapshot)
        }
    }
}
