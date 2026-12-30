import Foundation

// MARK: - Mock & Noop Service Defaults for SwiftUI Previews and Unit Tests

public struct MockDirectoryScanner: DirectoryScannerProtocol {
    public let itemsByDirectory: [URL: [FileItem]]
    public let fallbackItems: [FileItem]

    public init(
        itemsByDirectory: [URL: [FileItem]] = [:],
        fallbackItems: [FileItem] = FileItem.previewSamples
    ) {
        self.itemsByDirectory = itemsByDirectory
        self.fallbackItems = fallbackItems
    }

    public static let noop = MockDirectoryScanner(fallbackItems: [])

    public func scanDirectory(at url: URL, includeHidden: Bool) async throws -> DirectorySnapshot {
        let raw = itemsByDirectory[url.standardizedFileURL] ?? fallbackItems
        let filtered = includeHidden ? raw : raw.filter { !$0.isHidden }
        return DirectorySnapshot(directoryURL: url, items: filtered, scanDurationMicroseconds: 420)
    }

    public func statItem(at url: URL) async throws -> FileItem {
        if let found = fallbackItems.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
            return found
        }
        return FileItem(url: url)
    }
}

public actor MockFolderSizeService: FolderSizeServiceProtocol {
    private var cache: [URL: FolderSizeInfo]
    private var excludedDirectoryNames: Set<String>

    public init(
        seed: [URL: FolderSizeInfo] = [:],
        excludedDirectoryNames: Set<String> = Set(AppSettings.defaultExcludedDirectoryNames)
    ) {
        self.cache = seed
        self.excludedDirectoryNames = excludedDirectoryNames
    }

    public func setExcludedDirectories(_ names: Set<String>) async {
        guard excludedDirectoryNames != names else { return }
        excludedDirectoryNames = names
        cache.removeAll()
    }

    public func calculateFolderSize(at url: URL, forceRefresh: Bool) async throws -> FolderSizeInfo {
        if !forceRefresh, excludedDirectoryNames.contains(url.standardizedFileURL.lastPathComponent) {
            return FolderSizeInfo(
                logicalBytes: 0,
                allocatedBytes: 0,
                fileCount: 0,
                directoryCount: 0,
                isSkipped: true
            )
        }
        if !forceRefresh, let hit = cache[url.standardizedFileURL] {
            return hit
        }
        let info = FolderSizeInfo(logicalBytes: 1_048_576, allocatedBytes: 1_064_960, fileCount: 24, directoryCount: 4)
        cache[url.standardizedFileURL] = info
        return info
    }

    nonisolated public func streamFolderSizes(
        for directoryURLs: [URL],
        maxSiblingHint: Int64
    ) -> AsyncStream<(URL, FolderSizeState)> {
        AsyncStream { continuation in
            Task {
                let excluded = await self.currentExcludedDirectoryNames()
                let maxBytes = max(maxSiblingHint, 2_097_152)
                for (idx, url) in directoryURLs.enumerated() {
                    if excluded.contains(url.standardizedFileURL.lastPathComponent) {
                        continuation.yield((url, .uncalculated))
                    } else {
                        let bytes = Int64((idx + 1) * 524_288)
                        let info = FolderSizeInfo(logicalBytes: bytes, allocatedBytes: bytes, fileCount: 12, directoryCount: 2)
                        continuation.yield((url, .ready(from: info, maxSiblingBytes: maxBytes)))
                    }
                }
                continuation.finish()
            }
        }
    }

    private func currentExcludedDirectoryNames() -> Set<String> {
        excludedDirectoryNames
    }

    public func cachedSize(for url: URL) async -> FolderSizeState {
        guard let info = cache[url.standardizedFileURL] else { return .uncalculated }
        return .ready(from: info, maxSiblingBytes: info.logicalBytes)
    }

    public func invalidate(at url: URL) async {
        cache.removeValue(forKey: url.standardizedFileURL)
    }

    public func cancelCalculations(for urls: [URL]) async {}
}

public struct MockDirectoryWatcher: DirectoryWatcherProtocol {
    public init() {}

    public func watch(directory url: URL) -> AsyncStream<DirectoryChangeEvent> {
        AsyncStream { _ in }
    }

    public func stopWatching(directory url: URL) async {}
    public func stopAll() async {}
}

public struct MockSearchEngine: SearchEngineProtocol {
    public let corpus: [FileItem]

    public init(corpus: [FileItem] = FileItem.previewSamples) {
        self.corpus = corpus
    }

    public func search(_ query: SearchQuery) -> AsyncThrowingStream<[SearchResult], Error> {
        let items = corpus
        return AsyncThrowingStream { continuation in
            let matches = items.filter { item in
                if !query.includeHidden && item.isHidden { return false }
                if !query.extensions.isEmpty && !query.extensions.contains(item.ext.lowercased()) {
                    return false
                }
                if query.text.isEmpty { return true }
                return item.name.localizedCaseInsensitiveContains(query.text)
            }.map { SearchResult(item: $0) }
            continuation.yield(matches)
            continuation.finish()
        }
    }

    public func cancelActiveSearches() async {}
}

public struct MockGitStatusService: GitStatusServiceProtocol {
    public let sampleStatus: GitRepositoryStatus?

    public init(sampleStatus: GitRepositoryStatus? = nil) {
        self.sampleStatus = sampleStatus
    }

    public func repositoryRoot(for directory: URL) async -> URL? {
        sampleStatus?.rootURL
    }

    public func statusSummary(for directory: URL) async -> GitRepositoryStatus? {
        sampleStatus
    }

    public func invalidate(for directory: URL) async {}
}

public struct MockVolumeManager: VolumeManagerProtocol {
    public let volumes: [VolumeInfo]

    public init(
        volumes: [VolumeInfo] = [
            VolumeInfo(
                name: "Macintosh HD",
                mountPoint: URL(fileURLWithPath: "/", isDirectory: true),
                fileSystemType: "apfs",
                totalCapacityBytes: 1_000_000_000_000,
                availableCapacityBytes: 412_800_000_000,
                isInternal: true
            )
        ]
    ) {
        self.volumes = volumes
    }

    public func listVolumes() async -> [VolumeInfo] {
        volumes
    }

    public func sidebarItems(includeTags: Bool) async -> [SidebarItem] {
        var list = SidebarItem.defaultFavorites()
        for vol in volumes {
            list.append(SidebarItem(
                id: "vol:\(vol.mountPoint.path)",
                title: vol.name,
                url: vol.mountPoint,
                section: .volumes,
                sfSymbol: vol.isInternal ? "internaldrive" : "externaldrive",
                subtitle: "\(ByteSizeFormatter.format(vol.availableCapacityBytes)) free",
                usageFraction: vol.usageFraction,
                isEjectable: vol.isEjectable
            ))
        }
        if includeTags {
            for color in [FinderTagColor.red, .orange, .yellow, .green, .blue, .purple, .gray] {
                let tag = FinderTag(name: color.displayName, color: color)
                list.append(SidebarItem(
                    id: "tag:\(tag.id)",
                    title: color.displayName,
                    tagFilter: tag,
                    section: .tags,
                    sfSymbol: "circle.fill"
                ))
            }
        }
        return list
    }

    public func observeVolumes() -> AsyncStream<[VolumeInfo]> {
        let initial = volumes
        return AsyncStream { continuation in
            continuation.yield(initial)
        }
    }

    public func ejectVolume(at mountPoint: URL) async throws {}
}

public actor MockFileOperationsService: FileOperationsServiceProtocol {
    private var history: [OperationRecord] = []

    public init() {}

    public func createFolder(named name: String, in directory: URL) async throws -> URL {
        let target = directory.appendingPathComponent(name, isDirectory: true)
        history.append(OperationRecord(kind: .createFolder, summary: "Created folder \(name)", resultURLs: [target]))
        return target
    }

    public func createFile(named name: String, template: NewFileTemplate, in directory: URL) async throws -> URL {
        let target = directory.appendingPathComponent(name)
        history.append(OperationRecord(kind: .createFile, summary: "Created file \(name)", resultURLs: [target]))
        return target
    }

    public func renameItem(at url: URL, to newName: String) async throws -> URL {
        let target = url.deletingLastPathComponent().appendingPathComponent(newName)
        history.append(OperationRecord(
            kind: .rename,
            summary: "Renamed \(url.lastPathComponent) to \(newName)",
            sourceURLs: [url],
            resultURLs: [target],
            urlPairs: [url: target]
        ))
        return target
    }

    public func copyItems(
        from sources: [URL],
        to destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        let results = sources.map { destinationDirectory.appendingPathComponent($0.lastPathComponent) }
        progressHandler?(FileOperationProgress(kind: .copy, completedFiles: sources.count, totalFiles: sources.count))
        history.append(OperationRecord(kind: .copy, summary: "Copied \(sources.count) item(s)", sourceURLs: sources, resultURLs: results))
        return results
    }

    public func moveItems(
        from sources: [URL],
        to destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        let results = sources.map { destinationDirectory.appendingPathComponent($0.lastPathComponent) }
        progressHandler?(FileOperationProgress(kind: .move, completedFiles: sources.count, totalFiles: sources.count))
        history.append(OperationRecord(kind: .move, summary: "Moved \(sources.count) item(s)", sourceURLs: sources, resultURLs: results))
        return results
    }

    public func executePaste(
        _ operation: ClipboardOperation,
        into destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL] {
        switch operation.mode {
        case .copy:
            try await copyItems(from: operation.sourceURLs, to: destinationDirectory, conflictHandler: conflictHandler, progressHandler: progressHandler)
        case .cut:
            try await moveItems(from: operation.sourceURLs, to: destinationDirectory, conflictHandler: conflictHandler, progressHandler: progressHandler)
        }
    }

    public func duplicateItems(at urls: [URL]) async throws -> [URL] {
        urls.map { url in
            let split = FileItem.splitFilename(url.lastPathComponent)
            let copyName = split.ext.isEmpty ? "\(split.stem) copy" : "\(split.stem) copy.\(split.ext)"
            return url.deletingLastPathComponent().appendingPathComponent(copyName)
        }
    }

    public func trashItems(at urls: [URL]) async throws -> [TrashRecord] {
        let records = urls.map { TrashRecord(originalURL: $0, trashedURL: $0) }
        history.append(OperationRecord(kind: .trash, summary: "Moved \(urls.count) item(s) to Trash", sourceURLs: urls, trashRecords: records))
        return records
    }

    public func deletePermanently(at urls: [URL]) async throws {
        history.append(OperationRecord(kind: .permanentDelete, summary: "Permanently deleted \(urls.count) item(s)", sourceURLs: urls, isUndoable: false))
    }

    public func createSymlink(at linkURL: URL, pointingTo destinationURL: URL) async throws {}
    public func setFinderTags(_ tags: [FinderTag], for urls: [URL]) async throws {}
    public func setPermissions(_ posixMode: UInt16, for url: URL) async throws {}
    public func stripDSStoreFiles(in directory: URL, recursive: Bool) async throws -> Int { 0 }

    public func computeChecksum(for url: URL, algorithm: ChecksumAlgorithm) async throws -> ChecksumResult {
        ChecksumResult(url: url, algorithm: algorithm, hexDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", byteCount: 0)
    }

    public func operationHistory() async -> [OperationRecord] {
        history.reversed()
    }

    public func undoLastOperation() async throws -> OperationRecord? {
        try await undoLastOperation(expectedRecordID: nil)
    }

    public func undoLastOperation(expectedRecordID: UUID?) async throws -> OperationRecord? {
        guard let idx = history.lastIndex(where: { $0.isUndoable && !$0.wasUndone }) else {
            return nil
        }
        if let expectedRecordID, history[idx].id != expectedRecordID {
            return nil
        }
        history[idx].wasUndone = true
        return history[idx]
    }
}

public struct MockBatchRenameService: BatchRenameServiceProtocol {
    public init() {}

    public func previewRename(items: [FileItem], rules: [BatchRenameRule]) async -> [BatchRenamePreviewItem] {
        BatchRenameEvaluator.evaluate(items: items, rules: rules)
    }

    public func applyRename(previewItems: [BatchRenamePreviewItem]) async throws -> [URL] {
        previewItems.map(\.proposedURL)
    }
}

public struct MockArchiveService: ArchiveServiceProtocol {
    public init() {}

    public func isSupportedArchive(_ url: URL) -> Bool {
        ArchiveFormat.readableExtensions.contains(url.pathExtension.lowercased())
    }

    public func listContents(of archiveURL: URL) async throws -> [ArchiveEntry] {
        [ArchiveEntry(path: "README.md", uncompressedSize: 1_024)]
    }

    public func extractArchive(
        at archiveURL: URL,
        to destinationDirectory: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        progressHandler?(1.0)
        return destinationDirectory
    }

    public func createArchive(
        from sourceURLs: [URL],
        destinationArchiveURL: URL,
        format: ArchiveFormat,
        stripDSStore: Bool,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        progressHandler?(1.0)
        return destinationArchiveURL
    }
}

public struct MockExternalAppLauncher: ExternalAppLauncherProtocol {
    public let preconfiguredApps: [DetectedExternalApp]?

    public init(preconfiguredApps: [DetectedExternalApp]? = nil) {
        self.preconfiguredApps = preconfiguredApps
    }

    public func detectInstalledApps() async -> [DetectedExternalApp] {
        preconfiguredApps ?? KnownExternalAppCatalog.probeCurrentHost()
    }

    public func openInTerminal(directoryURL: URL, preferredAppID: String?) async throws {}
    public func openInEditor(targetURL: URL, line: Int?, preferredAppID: String?) async throws {}
    public func openWithDefaultApp(urls: [URL]) async throws {}
    public func open(urls: [URL], withApp app: DetectedExternalApp) async throws {}
    public func revealInAppleFinder(urls: [URL]) async {}
}

public actor MockSystemIntegrationService: SystemIntegrationServiceProtocol {
    private var status: FinderReplacementStatus

    public init(initialStatus: FinderReplacementStatus = FinderReplacementStatus()) {
        self.status = initialStatus
    }

    public func currentStatus() async -> FinderReplacementStatus {
        status
    }

    public func activateAsDefaultFileManager(
        installCLI: Bool,
        allowQuitFinder: Bool,
        hideFinderDesktop: Bool
    ) async throws -> FinderReplacementStatus {
        status = FinderReplacementStatus(
            isNSFileViewerActive: true,
            isDefaultFolderHandler: true,
            currentNSFileViewer: FinderReplacementStatus.finderPlusBundleIdentifier,
            currentFolderHandlerBundleID: FinderReplacementStatus.finderPlusBundleIdentifier,
            isFinderQuitMenuEnabled: allowQuitFinder,
            isFinderDesktopHidden: hideFinderDesktop,
            installedCLIPaths: installCLI ? [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/fp")] : [],
            hasBackupSnapshot: true
        )
        return status
    }

    public func restoreAppleFinder() async throws -> FinderReplacementStatus {
        status = FinderReplacementStatus(
            isNSFileViewerActive: false,
            isDefaultFolderHandler: false,
            currentNSFileViewer: nil,
            currentFolderHandlerBundleID: FinderReplacementStatus.appleFinderBundleIdentifier,
            isFinderQuitMenuEnabled: false,
            isFinderDesktopHidden: false,
            installedCLIPaths: status.installedCLIPaths,
            hasBackupSnapshot: true
        )
        return status
    }

    public func installCLILauncher(executableURL: URL) async throws -> [URL] {
        [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/fp")]
    }
}

public actor MockShelfService: ShelfServiceProtocol {
    private var staged: [ShelfItem]

    public init(initialItems: [ShelfItem] = []) {
        self.staged = initialItems
    }

    public func items() async -> [ShelfItem] {
        staged
    }

    nonisolated public func observeItems() -> AsyncStream<[ShelfItem]> {
        AsyncStream { continuation in
            Task {
                await continuation.yield(self.items())
            }
        }
    }

    @discardableResult
    public func add(urls: [URL]) async -> [ShelfItem] {
        let existing = Set(staged.map(\.url))
        for url in urls.map(\.standardizedFileURL) where !existing.contains(url) {
            staged.append(ShelfItem(url: url))
        }
        return staged
    }

    public func remove(ids: Set<UUID>) async {
        staged.removeAll { ids.contains($0.id) }
    }

    public func clear() async {
        staged.removeAll()
    }

    public func moveAll(
        to destinationDirectory: URL,
        using fileOps: any FileOperationsServiceProtocol,
        conflictHandler: ConflictHandler?
    ) async throws -> [URL] {
        let urls = staged.map(\.url)
        let moved = try await fileOps.moveItems(
            from: urls,
            to: destinationDirectory,
            conflictHandler: conflictHandler,
            progressHandler: nil
        )
        staged.removeAll { !$0.isPinned }
        return moved
    }

    public func copyAll(
        to destinationDirectory: URL,
        using fileOps: any FileOperationsServiceProtocol,
        conflictHandler: ConflictHandler?
    ) async throws -> [URL] {
        let urls = staged.map(\.url)
        return try await fileOps.copyItems(
            from: urls,
            to: destinationDirectory,
            conflictHandler: conflictHandler,
            progressHandler: nil
        )
    }
}

// MARK: - Convenient Presets on Bundles & Container

extension EngineServiceBundle {
    public static func mock(sampleItems: [FileItem] = FileItem.previewSamples) -> EngineServiceBundle {
        EngineServiceBundle(
            scanner: MockDirectoryScanner(fallbackItems: sampleItems),
            folderSizes: MockFolderSizeService(),
            watcher: MockDirectoryWatcher(),
            search: MockSearchEngine(corpus: sampleItems),
            gitStatus: MockGitStatusService(),
            volumes: MockVolumeManager()
        )
    }

    public static var noop: EngineServiceBundle {
        mock(sampleItems: [])
    }
}

extension OpsServiceBundle {
    public static func mock() -> OpsServiceBundle {
        OpsServiceBundle(
            fileOperations: MockFileOperationsService(),
            batchRename: MockBatchRenameService(),
            archive: MockArchiveService(),
            externalApps: MockExternalAppLauncher(),
            systemIntegration: MockSystemIntegrationService(),
            shelf: MockShelfService()
        )
    }

    public static var noop: OpsServiceBundle {
        mock()
    }
}

extension FinderPlusServices {
    public static func mock(sampleItems: [FileItem] = FileItem.previewSamples) -> FinderPlusServices {
        FinderPlusServices(
            engine: .mock(sampleItems: sampleItems),
            ops: .mock()
        )
    }

    public static var noop: FinderPlusServices {
        FinderPlusServices(engine: .noop, ops: .noop)
    }
}
