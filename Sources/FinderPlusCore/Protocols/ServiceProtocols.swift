import Foundation

// MARK: - Unified Domain Error

public enum FinderPlusError: LocalizedError, Sendable, Equatable {
    case itemNotFound(URL)
    case permissionDenied(URL)
    case invalidFilename(String)
    case destinationAlreadyExists(URL)
    case operationCancelled
    case nothingToUndo
    case unsupportedArchiveFormat(URL)
    case archiveOperationFailed(String)
    case externalAppNotFound(String)
    case externalLaunchFailed(String)
    case volumeEjectFailed(URL, String)
    case systemIntegrationFailed(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .itemNotFound(let url):
            "Item not found at \(url.path)"
        case .permissionDenied(let url):
            "Permission denied accessing \(url.path)"
        case .invalidFilename(let reason):
            "Invalid filename: \(reason)"
        case .destinationAlreadyExists(let url):
            "An item already exists at \(url.path)"
        case .operationCancelled:
            "Operation cancelled"
        case .nothingToUndo:
            "No undoable file operation in history"
        case .unsupportedArchiveFormat(let url):
            "Unsupported archive format: \(url.lastPathComponent)"
        case .archiveOperationFailed(let detail):
            "Archive operation failed: \(detail)"
        case .externalAppNotFound(let app):
            "External application not found: \(app)"
        case .externalLaunchFailed(let detail):
            "Failed to launch external application: \(detail)"
        case .volumeEjectFailed(let url, let detail):
            "Could not eject \(url.lastPathComponent): \(detail)"
        case .systemIntegrationFailed(let detail):
            "System integration error: \(detail)"
        case .ioFailure(let detail):
            detail
        }
    }
}

// MARK: - Engine Module Protocols (Implemented in `FinderPlusEngine`)

/// High-throughput Darwin `getattrlistbulk` directory scanner (<2ms for 10,000+ entries).
public protocol DirectoryScannerProtocol: Sendable {
    func scanDirectory(at url: URL, includeHidden: Bool) async throws -> DirectorySnapshot
    func statItem(at url: URL) async throws -> FileItem
}

extension DirectoryScannerProtocol {
    public func scanItems(at url: URL, includeHidden: Bool = true) async throws -> [FileItem] {
        try await scanDirectory(at: url, includeHidden: includeHidden).items
    }
}

/// Async non-blocking recursive `getattrlistbulk` folder sizer with LRU caching & FSEvents invalidation.
public protocol FolderSizeServiceProtocol: Sendable {
    func calculateFolderSize(at url: URL, forceRefresh: Bool) async throws -> FolderSizeInfo
    func streamFolderSizes(for directoryURLs: [URL], maxSiblingHint: Int64) -> AsyncStream<(URL, FolderSizeState)>
    func cachedSize(for url: URL) async -> FolderSizeState
    func invalidate(at url: URL) async
    func cancelCalculations(for urls: [URL]) async
    func setExcludedDirectories(_ names: Set<String>) async
}

extension FolderSizeServiceProtocol {
    public func calculateFolderSize(at url: URL) async throws -> FolderSizeInfo {
        try await calculateFolderSize(at: url, forceRefresh: false)
    }

    public func streamFolderSizes(for directoryURLs: [URL]) -> AsyncStream<(URL, FolderSizeState)> {
        streamFolderSizes(for: directoryURLs, maxSiblingHint: 0)
    }

    public func setExcludedDirectories(_ names: Set<String>) async {}
}

/// Coalesced `CoreServices` `FSEvents` directory watcher.
public protocol DirectoryWatcherProtocol: Sendable {
    func watch(directory url: URL) -> AsyncStream<DirectoryChangeEvent>
    func stopWatching(directory url: URL) async
    func stopAll() async
}

/// Everything-grade parallel direct-disk filename & content search engine (`getattrlistbulk` / `fd` / `rg` / `mdfind`).
public protocol SearchEngineProtocol: Sendable {
    func search(_ query: SearchQuery) -> AsyncThrowingStream<[SearchResult], Error>
    func cancelActiveSearches() async
}

extension SearchEngineProtocol {
    public func searchAll(_ query: SearchQuery) async throws -> [SearchResult] {
        var collected: [SearchResult] = []
        for try await batch in search(query) {
            collected.append(contentsOf: batch)
            if collected.count >= query.maxResults {
                break
            }
        }
        return Array(collected.prefix(query.maxResults))
    }
}

/// Non-blocking Git repository status service (`git status --porcelain=v2 -b`).
public protocol GitStatusServiceProtocol: Sendable {
    func repositoryRoot(for directory: URL) async -> URL?
    func statusSummary(for directory: URL) async -> GitRepositoryStatus?
    func invalidate(for directory: URL) async
}

extension GitStatusServiceProtocol {
    public func fileStatuses(in directory: URL) async -> [URL: GitFileStatus] {
        await statusSummary(for: directory)?.fileStatuses ?? [:]
    }
}

/// Mounted volumes, capacities, sidebar items, and safe eject service.
public protocol VolumeManagerProtocol: Sendable {
    func listVolumes() async -> [VolumeInfo]
    func sidebarItems(includeTags: Bool) async -> [SidebarItem]
    func observeVolumes() -> AsyncStream<[VolumeInfo]>
    func ejectVolume(at mountPoint: URL) async throws
}

// MARK: - Operations Module Protocols (Implemented in `FinderPlusOps`)

/// Captured filesystem identity for confirmation-time verification before permanent deletion.
public struct VerifiedDeleteTarget: Sendable, Hashable, Equatable {
    public let url: URL
    public let deviceID: Int32
    public let inode: UInt64
    public let fileType: UInt16
    public let parentDeviceID: Int32?
    public let parentInode: UInt64?

    public init(
        url: URL,
        deviceID: Int32,
        inode: UInt64,
        fileType: UInt16,
        parentDeviceID: Int32? = nil,
        parentInode: UInt64? = nil
    ) {
        self.url = url.standardizedFileURL
        self.deviceID = deviceID
        self.inode = inode
        self.fileType = fileType
        self.parentDeviceID = parentDeviceID
        self.parentInode = parentInode
    }
}

/// Safe non-destructive Merge-First file operations + Footprints undo history + checksums.
public protocol FileOperationsServiceProtocol: Sendable {
    func createFolder(named name: String, in directory: URL) async throws -> URL
    func createFile(named name: String, template: NewFileTemplate, in directory: URL) async throws -> URL
    func renameItem(at url: URL, to newName: String) async throws -> URL
    func copyItems(
        from sources: [URL],
        to destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL]
    func moveItems(
        from sources: [URL],
        to destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL]
    func executePaste(
        _ operation: ClipboardOperation,
        into destinationDirectory: URL,
        conflictHandler: ConflictHandler?,
        progressHandler: (@Sendable (FileOperationProgress) -> Void)?
    ) async throws -> [URL]
    func duplicateItems(at urls: [URL]) async throws -> [URL]
    func trashItems(at urls: [URL]) async throws -> [TrashRecord]
    func deletePermanently(at urls: [URL]) async throws
    func deletePermanently(verifiedTargets: [VerifiedDeleteTarget]) async throws
    func createSymlink(at linkURL: URL, pointingTo destinationURL: URL) async throws
    func setFinderTags(_ tags: [FinderTag], for urls: [URL]) async throws
    func setPermissions(_ posixMode: UInt16, for url: URL) async throws
    func stripDSStoreFiles(in directory: URL, recursive: Bool) async throws -> Int
    func computeChecksum(for url: URL, algorithm: ChecksumAlgorithm) async throws -> ChecksumResult
    func operationHistory() async -> [OperationRecord]
    func undoLastOperation() async throws -> OperationRecord?
    func undoLastOperation(expectedRecordID: UUID?) async throws -> OperationRecord?
}

extension FileOperationsServiceProtocol {
    public func deletePermanently(verifiedTargets: [VerifiedDeleteTarget]) async throws {
        try await deletePermanently(at: verifiedTargets.map(\.url))
    }

    public func undoLastOperation(expectedRecordID: UUID?) async throws -> OperationRecord? {
        if let expectedRecordID {
            let history = await operationHistory()
            guard let latest = history.first(where: { $0.isUndoable && !$0.wasUndone }),
                  latest.id == expectedRecordID else {
                return nil
            }
        }
        return try await undoLastOperation()
    }

    public func copyItems(from sources: [URL], to destinationDirectory: URL) async throws -> [URL] {
        try await copyItems(from: sources, to: destinationDirectory, conflictHandler: nil, progressHandler: nil)
    }

    public func moveItems(from sources: [URL], to destinationDirectory: URL) async throws -> [URL] {
        try await moveItems(from: sources, to: destinationDirectory, conflictHandler: nil, progressHandler: nil)
    }

    public func executePaste(_ operation: ClipboardOperation, into destinationDirectory: URL) async throws -> [URL] {
        try await executePaste(operation, into: destinationDirectory, conflictHandler: nil, progressHandler: nil)
    }
}

/// Multi-rule live-diff batch rename engine.
public protocol BatchRenameServiceProtocol: Sendable {
    func previewRename(items: [FileItem], rules: [BatchRenameRule]) async -> [BatchRenamePreviewItem]
    func applyRename(previewItems: [BatchRenamePreviewItem]) async throws -> [URL]
}

/// Archive peek/browse, extract, and compress service (`ditto`, `tar`, `zip`/`unzip`, and Keka `keka7zz`/`kekaunar`).
public protocol ArchiveServiceProtocol: Sendable {
    func isSupportedArchive(_ url: URL) -> Bool
    func listContents(of archiveURL: URL) async throws -> [ArchiveEntry]
    func extractArchive(
        at archiveURL: URL,
        to destinationDirectory: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL
    func createArchive(
        from sourceURLs: [URL],
        destinationArchiveURL: URL,
        format: ArchiveFormat,
        stripDSStore: Bool,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL
}

extension ArchiveServiceProtocol {
    public func extractArchive(at archiveURL: URL, to destinationDirectory: URL) async throws -> URL {
        try await extractArchive(at: archiveURL, to: destinationDirectory, progressHandler: nil)
    }

    public func createArchive(
        from sourceURLs: [URL],
        destinationArchiveURL: URL,
        format: ArchiveFormat = .zip
    ) async throws -> URL {
        try await createArchive(
            from: sourceURLs,
            destinationArchiveURL: destinationArchiveURL,
            format: format,
            stripDSStore: true,
            progressHandler: nil
        )
    }
}

/// Auto-detects installed Terminals, Editors, IDEs, and Archivers and launches targets in 1 click.
public protocol ExternalAppLauncherProtocol: Sendable {
    func detectInstalledApps() async -> [DetectedExternalApp]
    func openInTerminal(directoryURL: URL, preferredAppID: String?) async throws
    func openInEditor(targetURL: URL, line: Int?, preferredAppID: String?) async throws
    func openWithDefaultApp(urls: [URL]) async throws
    func open(urls: [URL], withApp app: DetectedExternalApp) async throws
    func revealInAppleFinder(urls: [URL]) async
}

/// SIP-safe user-space Apple Finder replacement (`NSFileViewer`, `public.folder` handler, `fp` CLI) & atomic 3-way rollback.
public protocol SystemIntegrationServiceProtocol: Sendable {
    func currentStatus() async -> FinderReplacementStatus
    func activateAsDefaultFileManager(
        installCLI: Bool,
        allowQuitFinder: Bool,
        hideFinderDesktop: Bool
    ) async throws -> FinderReplacementStatus
    func restoreAppleFinder() async throws -> FinderReplacementStatus
    func installCLILauncher(executableURL: URL) async throws -> [URL]
}

extension SystemIntegrationServiceProtocol {
    public func activateAsDefaultFileManager() async throws -> FinderReplacementStatus {
        try await activateAsDefaultFileManager(installCLI: true, allowQuitFinder: false, hideFinderDesktop: false)
    }
}

/// Persistent Stash Shelf (Drop Stack) service for collecting files across directories before batch move/copy/archive.
public protocol ShelfServiceProtocol: Sendable {
    func items() async -> [ShelfItem]
    func observeItems() -> AsyncStream<[ShelfItem]>
    @discardableResult
    func add(urls: [URL]) async -> [ShelfItem]
    func remove(ids: Set<UUID>) async
    func clear() async
    func moveAll(
        to destinationDirectory: URL,
        using fileOps: any FileOperationsServiceProtocol,
        conflictHandler: ConflictHandler?
    ) async throws -> [URL]
    func copyAll(
        to destinationDirectory: URL,
        using fileOps: any FileOperationsServiceProtocol,
        conflictHandler: ConflictHandler?
    ) async throws -> [URL]
}

// MARK: - Service Bundles & Dependency Injection Container

public struct EngineServiceBundle: Sendable {
    public let scanner: any DirectoryScannerProtocol
    public let folderSizes: any FolderSizeServiceProtocol
    public let watcher: any DirectoryWatcherProtocol
    public let search: any SearchEngineProtocol
    public let gitStatus: any GitStatusServiceProtocol
    public let volumes: any VolumeManagerProtocol

    public init(
        scanner: any DirectoryScannerProtocol,
        folderSizes: any FolderSizeServiceProtocol,
        watcher: any DirectoryWatcherProtocol,
        search: any SearchEngineProtocol,
        gitStatus: any GitStatusServiceProtocol,
        volumes: any VolumeManagerProtocol
    ) {
        self.scanner = scanner
        self.folderSizes = folderSizes
        self.watcher = watcher
        self.search = search
        self.gitStatus = gitStatus
        self.volumes = volumes
    }
}

public struct OpsServiceBundle: Sendable {
    public let fileOperations: any FileOperationsServiceProtocol
    public let batchRename: any BatchRenameServiceProtocol
    public let archive: any ArchiveServiceProtocol
    public let externalApps: any ExternalAppLauncherProtocol
    public let systemIntegration: any SystemIntegrationServiceProtocol
    public let shelf: any ShelfServiceProtocol

    public init(
        fileOperations: any FileOperationsServiceProtocol,
        batchRename: any BatchRenameServiceProtocol,
        archive: any ArchiveServiceProtocol,
        externalApps: any ExternalAppLauncherProtocol,
        systemIntegration: any SystemIntegrationServiceProtocol,
        shelf: any ShelfServiceProtocol
    ) {
        self.fileOperations = fileOperations
        self.batchRename = batchRename
        self.archive = archive
        self.externalApps = externalApps
        self.systemIntegration = systemIntegration
        self.shelf = shelf
    }
}

public struct FinderPlusServices: Sendable {
    public let scanner: any DirectoryScannerProtocol
    public let folderSizes: any FolderSizeServiceProtocol
    public let watcher: any DirectoryWatcherProtocol
    public let search: any SearchEngineProtocol
    public let gitStatus: any GitStatusServiceProtocol
    public let volumes: any VolumeManagerProtocol
    public let fileOperations: any FileOperationsServiceProtocol
    public let batchRename: any BatchRenameServiceProtocol
    public let archive: any ArchiveServiceProtocol
    public let externalApps: any ExternalAppLauncherProtocol
    public let systemIntegration: any SystemIntegrationServiceProtocol
    public let shelf: any ShelfServiceProtocol

    public init(engine: EngineServiceBundle, ops: OpsServiceBundle) {
        self.scanner = engine.scanner
        self.folderSizes = engine.folderSizes
        self.watcher = engine.watcher
        self.search = engine.search
        self.gitStatus = engine.gitStatus
        self.volumes = engine.volumes
        self.fileOperations = ops.fileOperations
        self.batchRename = ops.batchRename
        self.archive = ops.archive
        self.externalApps = ops.externalApps
        self.systemIntegration = ops.systemIntegration
        self.shelf = ops.shelf
    }

    public init(
        scanner: any DirectoryScannerProtocol,
        folderSizes: any FolderSizeServiceProtocol,
        watcher: any DirectoryWatcherProtocol,
        search: any SearchEngineProtocol,
        gitStatus: any GitStatusServiceProtocol,
        volumes: any VolumeManagerProtocol,
        fileOperations: any FileOperationsServiceProtocol,
        batchRename: any BatchRenameServiceProtocol,
        archive: any ArchiveServiceProtocol,
        externalApps: any ExternalAppLauncherProtocol,
        systemIntegration: any SystemIntegrationServiceProtocol,
        shelf: any ShelfServiceProtocol
    ) {
        self.scanner = scanner
        self.folderSizes = folderSizes
        self.watcher = watcher
        self.search = search
        self.gitStatus = gitStatus
        self.volumes = volumes
        self.fileOperations = fileOperations
        self.batchRename = batchRename
        self.archive = archive
        self.externalApps = externalApps
        self.systemIntegration = systemIntegration
        self.shelf = shelf
    }
}

// MARK: - Zero-Conflict UI Contract Between `FinderPlusChrome` and `FinderPlusBrowserUI`

public struct BrowserPaneConfiguration: Sendable, Equatable {
    public var slot: PaneSlot
    public var isActivePane: Bool
    public var directoryURL: URL
    public var items: [FileItem]
    public var folderSizes: [URL: FolderSizeState]
    public var maxSiblingLogicalBytes: Int64
    public var viewMode: ViewMode
    public var sortDescriptor: SortDescriptor
    public var columns: [DetailColumnConfig]
    public var rowDensity: RowDensity
    public var selectedURLs: Set<URL>
    public var focusedURL: URL?
    public var scrollToURL: URL?
    public var inlineRenameTargetURL: URL?
    public var inlineFilterText: String
    public var settings: AppSettings
    public var theme: ThemePalette
    public var detectedApps: [DetectedExternalApp]
    public var isLoading: Bool

    public init(
        slot: PaneSlot = .primary,
        isActivePane: Bool = true,
        directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        items: [FileItem] = [],
        folderSizes: [URL: FolderSizeState] = [:],
        maxSiblingLogicalBytes: Int64 = 0,
        viewMode: ViewMode = .details,
        sortDescriptor: SortDescriptor = .default,
        columns: [DetailColumnConfig] = DetailColumnConfig.defaultColumns,
        rowDensity: RowDensity = .compact,
        selectedURLs: Set<URL> = [],
        focusedURL: URL? = nil,
        scrollToURL: URL? = nil,
        inlineRenameTargetURL: URL? = nil,
        inlineFilterText: String = "",
        settings: AppSettings = .default,
        theme: ThemePalette = ThemeTokens.dark,
        detectedApps: [DetectedExternalApp] = [],
        isLoading: Bool = false
    ) {
        self.slot = slot
        self.isActivePane = isActivePane
        self.directoryURL = directoryURL
        self.items = items
        self.folderSizes = folderSizes
        self.maxSiblingLogicalBytes = maxSiblingLogicalBytes
        self.viewMode = viewMode
        self.sortDescriptor = sortDescriptor
        self.columns = columns
        self.rowDensity = rowDensity
        self.selectedURLs = selectedURLs
        self.focusedURL = focusedURL
        self.scrollToURL = scrollToURL
        self.inlineRenameTargetURL = inlineRenameTargetURL
        self.inlineFilterText = inlineFilterText
        self.settings = settings
        self.theme = theme
        self.detectedApps = detectedApps
        self.isLoading = isLoading
    }
}

public struct BrowserPaneCallbacks: Sendable {
    public var onActivatePane: @MainActor @Sendable () -> Void
    public var onSelectionChange: @MainActor @Sendable (_ selected: Set<URL>, _ focused: URL?) -> Void
    public var onNavigateToDirectory: @MainActor @Sendable (_ destination: URL, _ inNewTab: Bool) -> Void
    public var onNavigateUp: @MainActor @Sendable () -> Void
    public var onOpenItems: @MainActor @Sendable (_ urls: [URL]) -> Void
    public var onSortChange: @MainActor @Sendable (_ descriptor: SortDescriptor) -> Void
    public var onColumnsChange: @MainActor @Sendable (_ columns: [DetailColumnConfig]) -> Void
    public var onInlineFilterChange: @MainActor @Sendable (_ query: String) -> Void
    public var onRequestStartInlineRename: @MainActor @Sendable (_ url: URL) -> Void
    public var onInlineRenameCommit: @MainActor @Sendable (_ url: URL, _ newName: String) -> Void
    public var onInlineRenameCancel: @MainActor @Sendable () -> Void
    public var onClipboardAction: @MainActor @Sendable (_ mode: ClipboardMode, _ urls: [URL]) -> Void
    public var onCancelCut: @MainActor @Sendable () -> Void
    public var onPasteRequest: @MainActor @Sendable (_ destinationDirectory: URL, _ forceMove: Bool) -> Void
    public var onDropURLs: @MainActor @Sendable (_ droppedURLs: [URL], _ targetDirectory: URL, _ copyInsteadOfMove: Bool) -> Void
    public var onStageToShelf: @MainActor @Sendable (_ urls: [URL]) -> Void
    public var onRequestNewFolder: @MainActor @Sendable (_ inDirectory: URL) -> Void
    public var onRequestNewFile: @MainActor @Sendable (_ inDirectory: URL, _ template: NewFileTemplate?) -> Void
    public var onRequestDuplicate: @MainActor @Sendable (_ urls: [URL]) -> Void
    public var onRequestBatchRename: @MainActor @Sendable (_ items: [FileItem]) -> Void
    public var onRequestTrash: @MainActor @Sendable (_ urls: [URL]) -> Void
    public var onRequestPermanentDelete: @MainActor @Sendable (_ urls: [URL]) -> Void
    public var onRequestOpenInTerminal: @MainActor @Sendable (_ directoryURL: URL, _ appID: String?) -> Void
    public var onRequestOpenInEditor: @MainActor @Sendable (_ targetURL: URL, _ appID: String?) -> Void
    public var onRequestCopyPath: @MainActor @Sendable (_ urls: [URL]) -> Void
    public var onRequestArchiveExtract: @MainActor @Sendable (_ archiveURL: URL) -> Void
    public var onRequestArchiveCreate: @MainActor @Sendable (_ urls: [URL], _ format: ArchiveFormat) -> Void
    public var onRequestSetTags: @MainActor @Sendable (_ urls: [URL], _ tags: [FinderTag]) -> Void
    public var onRequestShowInfo: @MainActor @Sendable (_ items: [FileItem]) -> Void
    public var onRequestToggleQuickLook: @MainActor @Sendable () -> Void
    public var onStatusMessage: @MainActor @Sendable (_ message: String) -> Void

    public init(
        onActivatePane: @escaping @MainActor @Sendable () -> Void = {},
        onSelectionChange: @escaping @MainActor @Sendable (Set<URL>, URL?) -> Void = { _, _ in },
        onNavigateToDirectory: @escaping @MainActor @Sendable (URL, Bool) -> Void = { _, _ in },
        onNavigateUp: @escaping @MainActor @Sendable () -> Void = {},
        onOpenItems: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in },
        onSortChange: @escaping @MainActor @Sendable (SortDescriptor) -> Void = { _ in },
        onColumnsChange: @escaping @MainActor @Sendable ([DetailColumnConfig]) -> Void = { _ in },
        onInlineFilterChange: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        onRequestStartInlineRename: @escaping @MainActor @Sendable (URL) -> Void = { _ in },
        onInlineRenameCommit: @escaping @MainActor @Sendable (URL, String) -> Void = { _, _ in },
        onInlineRenameCancel: @escaping @MainActor @Sendable () -> Void = {},
        onClipboardAction: @escaping @MainActor @Sendable (ClipboardMode, [URL]) -> Void = { _, _ in },
        onCancelCut: @escaping @MainActor @Sendable () -> Void = {},
        onPasteRequest: @escaping @MainActor @Sendable (URL, Bool) -> Void = { _, _ in },
        onDropURLs: @escaping @MainActor @Sendable ([URL], URL, Bool) -> Void = { _, _, _ in },
        onStageToShelf: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in },
        onRequestNewFolder: @escaping @MainActor @Sendable (URL) -> Void = { _ in },
        onRequestNewFile: @escaping @MainActor @Sendable (URL, NewFileTemplate?) -> Void = { _, _ in },
        onRequestDuplicate: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in },
        onRequestBatchRename: @escaping @MainActor @Sendable ([FileItem]) -> Void = { _ in },
        onRequestTrash: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in },
        onRequestPermanentDelete: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in },
        onRequestOpenInTerminal: @escaping @MainActor @Sendable (URL, String?) -> Void = { _, _ in },
        onRequestOpenInEditor: @escaping @MainActor @Sendable (URL, String?) -> Void = { _, _ in },
        onRequestCopyPath: @escaping @MainActor @Sendable ([URL]) -> Void = { _ in },
        onRequestArchiveExtract: @escaping @MainActor @Sendable (URL) -> Void = { _ in },
        onRequestArchiveCreate: @escaping @MainActor @Sendable ([URL], ArchiveFormat) -> Void = { _, _ in },
        onRequestSetTags: @escaping @MainActor @Sendable ([URL], [FinderTag]) -> Void = { _, _ in },
        onRequestShowInfo: @escaping @MainActor @Sendable ([FileItem]) -> Void = { _ in },
        onRequestToggleQuickLook: @escaping @MainActor @Sendable () -> Void = {},
        onStatusMessage: @escaping @MainActor @Sendable (String) -> Void = { _ in }
    ) {
        self.onActivatePane = onActivatePane
        self.onSelectionChange = onSelectionChange
        self.onNavigateToDirectory = onNavigateToDirectory
        self.onNavigateUp = onNavigateUp
        self.onOpenItems = onOpenItems
        self.onSortChange = onSortChange
        self.onColumnsChange = onColumnsChange
        self.onInlineFilterChange = onInlineFilterChange
        self.onRequestStartInlineRename = onRequestStartInlineRename
        self.onInlineRenameCommit = onInlineRenameCommit
        self.onInlineRenameCancel = onInlineRenameCancel
        self.onClipboardAction = onClipboardAction
        self.onCancelCut = onCancelCut
        self.onPasteRequest = onPasteRequest
        self.onDropURLs = onDropURLs
        self.onStageToShelf = onStageToShelf
        self.onRequestNewFolder = onRequestNewFolder
        self.onRequestNewFile = onRequestNewFile
        self.onRequestDuplicate = onRequestDuplicate
        self.onRequestBatchRename = onRequestBatchRename
        self.onRequestTrash = onRequestTrash
        self.onRequestPermanentDelete = onRequestPermanentDelete
        self.onRequestOpenInTerminal = onRequestOpenInTerminal
        self.onRequestOpenInEditor = onRequestOpenInEditor
        self.onRequestCopyPath = onRequestCopyPath
        self.onRequestArchiveExtract = onRequestArchiveExtract
        self.onRequestArchiveCreate = onRequestArchiveCreate
        self.onRequestSetTags = onRequestSetTags
        self.onRequestShowInfo = onRequestShowInfo
        self.onRequestToggleQuickLook = onRequestToggleQuickLook
        self.onStatusMessage = onStatusMessage
    }

    public static let noop = BrowserPaneCallbacks()
}
