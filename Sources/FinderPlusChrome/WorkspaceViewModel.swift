import Foundation
import AppKit
import SwiftUI
import Observation
import Darwin
import Darwin.Mach
import FinderPlusCore
import FinderPlusBrowserUI

// MARK: - Darwin Process Memory Footprint Sampler (`TASK_VM_INFO` `phys_footprint`)

public enum ProcessMemorySampler {
    /// Samples this process's physical memory footprint (`phys_footprint`) via Darwin `task_info`.
    public static func currentPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let taskPort = task_self_trap()
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(taskPort, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return UInt64(info.phys_footprint)
    }

    public static func formattedFootprintBadge(bytes: UInt64) -> String {
        formattedFootprintBadge(bytes: bytes, language: .english)
    }

    public static func formattedFootprintBadge(bytes: UInt64, language: AppLanguage) -> String {
        let megabytes = Double(bytes) / 1_048_576.0
        return language.isChinese
            ? String(format: "内存: %.1f MB", megabytes)
            : String(format: "RAM: %.1f MB", megabytes)
    }
}

// MARK: - Command Palette & Modal Sheet Presentation State

public enum CommandPaletteTab: String, Sendable, CaseIterable, Identifiable {
    case commands
    case search

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .commands: "Commands & Jump"
        case .search: "Everything Search"
        }
    }

    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .commands: L10n.tr(lang, zh: "命令与跳转", en: "Commands & Jump")
        case .search: L10n.tr(lang, zh: "全局搜索", en: "Everything Search")
        }
    }

    public func localizedShortPillTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .commands: L10n.tr(lang, zh: "命令 ⌘K", en: "Commands ⌘K")
        case .search: L10n.tr(lang, zh: "搜索 ⌘F", en: "Search ⌘F")
        }
    }
}

public enum SettingsSectionTab: String, Sendable, CaseIterable, Identifiable {
    case appearance
    case excludedDirectories
    case behavior
    case finderReplacement

    public var id: String { rawValue }

    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .appearance:
            L10n.tr(lang, zh: "常规与外观", en: "General & UI")
        case .excludedDirectories:
            L10n.tr(lang, zh: "排除扫描目录", en: "Excluded Dirs")
        case .behavior:
            L10n.tr(lang, zh: "排序与工具", en: "Sort & Tools")
        case .finderReplacement:
            L10n.tr(lang, zh: "系统访达替换", en: "Finder Replace")
        }
    }
}

public struct NewItemSheetRequest: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let directoryURL: URL
    public let isFolder: Bool
    public let initialTemplate: NewFileTemplate?

    public init(directoryURL: URL, isFolder: Bool, initialTemplate: NewFileTemplate? = nil) {
        self.directoryURL = directoryURL
        self.isFolder = isFolder
        self.initialTemplate = initialTemplate
    }
}

public struct PermanentDeleteTargetIdentity: Sendable, Hashable, Equatable {
    public let url: URL
    public let deviceID: Int32
    public let inode: UInt64
    public let fileType: UInt16
    public let parentDeviceID: Int32?
    public let parentInode: UInt64?
    public let resolvedParentPath: String?

    public init(
        url: URL,
        deviceID: Int32,
        inode: UInt64,
        fileType: UInt16,
        parentDeviceID: Int32? = nil,
        parentInode: UInt64? = nil,
        resolvedParentPath: String? = nil
    ) {
        self.url = url
        self.deviceID = deviceID
        self.inode = inode
        self.fileType = fileType
        self.parentDeviceID = parentDeviceID
        self.parentInode = parentInode
        self.resolvedParentPath = resolvedParentPath
    }

    public static func capture(at url: URL) -> PermanentDeleteTargetIdentity? {
        let standardized = url.standardizedFileURL
        var st = stat()
        guard Darwin.lstat(standardized.path, &st) == 0 else {
            return nil
        }

        let parentURL = standardized.deletingLastPathComponent().standardizedFileURL
        var parentStat = stat()
        let parentDev: Int32?
        let parentIno: UInt64?
        if Darwin.lstat(parentURL.path, &parentStat) == 0 {
            parentDev = parentStat.st_dev
            parentIno = parentStat.st_ino
        } else {
            parentDev = nil
            parentIno = nil
        }

        let resolvedParent: String? = parentURL.path.withCString { cPath in
            guard let resolved = Darwin.realpath(cPath, nil) else { return nil }
            defer { Darwin.free(resolved) }
            return String(cString: resolved)
        }

        return PermanentDeleteTargetIdentity(
            url: standardized,
            deviceID: st.st_dev,
            inode: st.st_ino,
            fileType: UInt16(st.st_mode) & UInt16(S_IFMT),
            parentDeviceID: parentDev,
            parentInode: parentIno,
            resolvedParentPath: resolvedParent
        )
    }
}

public struct PermanentDeleteRequest: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let urls: [URL]
    public let totalBytes: Int64
    public let targetIdentities: [URL: PermanentDeleteTargetIdentity]

    public init(
        urls: [URL],
        totalBytes: Int64,
        targetIdentities: [URL: PermanentDeleteTargetIdentity]? = nil
    ) {
        let standardized = urls.map(\.standardizedFileURL)
        self.urls = standardized
        self.totalBytes = totalBytes
        if let targetIdentities {
            self.targetIdentities = targetIdentities
        } else {
            var captured: [URL: PermanentDeleteTargetIdentity] = [:]
            for url in standardized {
                if let identity = PermanentDeleteTargetIdentity.capture(at: url) {
                    captured[url] = identity
                }
            }
            self.targetIdentities = captured
        }
    }
}

public struct BatchRenameRequest: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let items: [FileItem]

    public init(items: [FileItem]) {
        self.items = items
    }
}

public struct FileInfoRequest: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let items: [FileItem]

    public init(items: [FileItem]) {
        self.items = items
    }
}

// MARK: - Per-Pane Runtime State

public struct PaneRuntimeState: Sendable, Equatable {
    public var rawItems: [FileItem] = []
    public var displayedItems: [FileItem] = []
    public var totalCount: Int = 0
    public var hiddenCount: Int = 0
    public var folderSizes: [URL: FolderSizeState] = [:]
    public var maxSiblingLogicalBytes: Int64 = 0
    public var columns: [DetailColumnConfig] = DetailColumnConfig.defaultColumns
    public var gitStatus: GitRepositoryStatus?
    public var isLoading: Bool = false
    public var scanDurationMicroseconds: UInt64 = 0
    public var scrollToURL: URL?
    public var inlineRenameTargetURL: URL?
    public var errorMessage: String?

    public init() {}
}

// MARK: - WorkspaceViewModel

/// Central `@MainActor @Observable` multi-pane coordinator, reactive directory pipeline,
/// bi-directional clipboard bridge, Zero-`.DS_Store` persistence store, and power-modal router.
@MainActor
@Observable
public final class WorkspaceViewModel {
    // MARK: Services & Persistence
    public let services: FinderPlusServices

    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            persistSettings()
            applyAppearanceToApplication()
            BrowserUILanguageStore.shared.sync(settings.language)
            if settings.language != oldValue.language {
                UserDefaults.standard.set(settings.language.rawValue, forKey: "FinderPlusActiveLanguage")
                recomputeAllVisiblePanes()
            }

            if settings.showHiddenFiles != oldValue.showHiddenFiles
                || settings.foldersAlwaysOnTop != oldValue.foldersAlwaysOnTop
                || settings.naturalNumericSorting != oldValue.naturalNumericSorting
                || settings.treatPackagesAsFiles != oldValue.treatPackagesAsFiles
                || settings.logarithmicFolderSizeBars != oldValue.logarithmicFolderSizeBars {
                if settings.foldersAlwaysOnTop != oldValue.foldersAlwaysOnTop
                    || settings.naturalNumericSorting != oldValue.naturalNumericSorting
                    || settings.treatPackagesAsFiles != oldValue.treatPackagesAsFiles {
                    syncGlobalSortFlags()
                }
                recomputeAllVisiblePanes()
            }

            let folderSizeExclusionsChanged = settings.effectiveFolderSizeExcludedDirectories
                != oldValue.effectiveFolderSizeExcludedDirectories
            if folderSizeExclusionsChanged {
                syncExcludedDirectoriesToEngine(recalculateVisiblePanes: true)
            } else if settings.calculateFolderSizesAutomatically && !oldValue.calculateFolderSizesAutomatically {
                for slot in layout.visibleSlots {
                    startFolderSizeStream(for: slot, forceRefresh: false)
                }
            } else if !settings.calculateFolderSizesAutomatically && oldValue.calculateFolderSizesAutomatically {
                cancelAllAutomaticFolderSizeWork()
            }

            if settings.showGitStatusBadges != oldValue.showGitStatusBadges {
                if settings.showGitStatusBadges {
                    for slot in layout.visibleSlots {
                        let dirURL = activeTab(for: slot).directoryURL.standardizedFileURL
                        let expectedGen = scanGenerationBySlot[slot] ?? 0
                        startGitStatusEnrichment(for: dirURL, in: slot, expectedGeneration: expectedGen)
                    }
                } else {
                    cancelAllGitStatusWorkAndClearBadges()
                }
            }

            if settings.excludeDirectoriesInSearch != oldValue.excludeDirectoriesInSearch {
                includeExcludedDirectoriesInCurrentSearch = false
            }
            if settings.effectiveSearchExcludedDirectories != oldValue.effectiveSearchExcludedDirectories,
               isCommandPalettePresented,
               commandPaletteTab == .search,
               !commandPaletteQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                triggerLiveSearch()
            }

            onSettingsChanged?(settings)
        }
    }

    public var systemIsDark: Bool = WorkspaceViewModel.detectSystemIsDark()

    public var language: AppLanguage {
        settings.language.resolved
    }

    public var theme: ThemePalette {
        ThemeTokens.palette(for: settings.appearanceMode, systemIsDark: systemIsDark)
    }

    public var resolvedColorScheme: ColorScheme {
        theme.isDark ? .dark : .light
    }

    // MARK: Multi-Pane Layout, Tabs & Sync Browsing
    public var layout: PaneLayout
    public var activeSlot: PaneSlot = .primary
    public var syncBrowsingEnabled: Bool = false

    public var tabsBySlot: [PaneSlot: [PaneTabModel]] = [:]
    public var activeTabIndexBySlot: [PaneSlot: Int] = [:]
    public var paneStates: [PaneSlot: PaneRuntimeState] = [:]

    // MARK: Address Bar Focus Signal (`0ms` `Cmd+L` / `Shift+Cmd+G`)
    public var isEditingAddressBar: Bool = false
    public var addressBarEditDraft: String = ""
    public var addressBarFocusGeneration: UInt64 = 0

    // MARK: Inline Filter Focus Signal (`/`)
    public var isEditingInlineFilter: Bool = false

    // MARK: Sidebar, Volumes, Tags, Shelf & External Apps
    public var sidebarWidth: CGFloat = ThemeTokens.defaultSidebarWidth
    public var inspectorWidth: CGFloat = ThemeTokens.defaultInspectorWidth
    public var customFavorites: [SidebarItem] = []
    public var volumes: [VolumeInfo] = []
    public var activeTagFilter: FinderTag?
    public var savedWorkspaces: [SavedWorkspace] = []
    public var shelfItems: [ShelfItem] = []
    public var detectedApps: [DetectedExternalApp] = []
    public var finderReplacementStatus: FinderReplacementStatus = FinderReplacementStatus()

    // MARK: Clipboard (`Cmd+C` / `Cmd+X` / `Cmd+V` + Process-Local Cut Authorization)
    private struct LocalCutAuthorization: Sendable, Equatable {
        let operationID: UUID
        let pasteboardChangeCount: Int
        let sourceURLs: [URL]
    }

    public var clipboardOperation: ClipboardOperation?
    @ObservationIgnored private var localCutAuthorization: LocalCutAuthorization?
    @ObservationIgnored private var lastWrittenPasteboardChangeCount: Int = -1

    // MARK: Command Palette & Everything Search (`0ms` `Cmd+K` / `Cmd+F`)
    public var isCommandPalettePresented: Bool = false
    public var commandPaletteTab: CommandPaletteTab = .commands
    public var commandPaletteQuery: String = ""
    public var searchMode: SearchMode = .filename
    public var searchScopeSelection: SearchScopeChoice = .currentFolder
    public var includeExcludedDirectoriesInCurrentSearch: Bool = false
    public var skipExcludedInCurrentSearch: Bool {
        get { settings.excludeDirectoriesInSearch && !includeExcludedDirectoriesInCurrentSearch }
        set { includeExcludedDirectoriesInCurrentSearch = !newValue }
    }
    public var searchResults: [SearchResult] = []
    public var isSearching: Bool = false

    // MARK: Power Modals, Popovers, Progress HUD & Status Bar
    public var activeConflict: FileConflict?
    public var batchRenameRequest: BatchRenameRequest?
    public var newItemRequest: NewItemSheetRequest?
    public var fileInfoRequest: FileInfoRequest?
    public var permanentDeleteRequest: PermanentDeleteRequest?
    public var isSettingsPresented: Bool = false
    public var selectedSettingsSection: SettingsSectionTab = .appearance
    public var isFootprintsPopoverPresented: Bool = false
    public var isSaveWorkspacePresented: Bool = false

    public var operationHistory: [OperationRecord] = []
    public var activeProgress: FileOperationProgress?
    public var undoToastRecord: OperationRecord?
    public var transientStatusMessage: String?
    public var ramFootprintBytes: UInt64 = ProcessMemorySampler.currentPhysicalFootprintBytes()

    /// Optional hook allowing `FinderPlusApp` to react to menu-bar / hotkey setting toggles.
    @ObservationIgnored
    public var onSettingsChanged: ((AppSettings) -> Void)?

    // MARK: Internal Tasks, Generations, Scoped Reveals & Coalescing Buffers
    private struct PendingRevealKey: Hashable, Sendable {
        let slot: PaneSlot
        let tabID: UUID
        let directoryURL: URL
    }

    private struct PendingWatchBatch: Sendable {
        var firstEventAt: ContinuousClock.Instant
        var affectedDirectChildPaths: Set<String> = []
        var requiresRootRescan: Bool = false
        var requiresSubtreeSizeInvalidation: Bool = false
        var collapsedToFullInvalidation: Bool = false
    }

    private struct FolderSizeRefreshState: Sendable {
        var lastScanCompletedAt: ContinuousClock.Instant?
        var retryAfter: ContinuousClock.Instant?
        var consecutiveFailures: Int = 0
        var isDirty: Bool = false
        var lastKnownFileCount: Int = 0
        var lastKnownDirectoryCount: Int = 0
        var lastTouchedAt: ContinuousClock.Instant
    }

    private struct FolderSizeStreamEntry {
        let token: UUID
        let isManual: Bool
        let task: Task<Void, Never>
    }

    private struct SilentFolderRefreshEntry {
        let token: UUID
        let expectedGeneration: UInt64
        let directoryURL: URL
        let task: Task<Void, Never>
    }

    private struct TrailingFolderRefreshEntry {
        let token: UUID
        let fireAt: ContinuousClock.Instant
        let expectedGeneration: UInt64
        let directoryURL: URL
        let task: Task<Void, Never>
    }

    private struct GitStatusPathIndexCache {
        let status: GitRepositoryStatus
        let byNormalizedPath: [String: GitFileStatus]
    }

    private struct TransferStickyResolutions: Sendable {
        var directoryResolution: ConflictResolution?
        var fileResolution: ConflictResolution?
    }

    private static let maxFolderSizeRefreshStateEntries = 2_048
    private static let watchQuietWindowMs = 120
    private static let watchMaxWaitMs = 1_000
    private static let maxTrackedWatchChildPaths = 128

    @ObservationIgnored private var directoryViewStore: [String: DirectoryViewSettings] = [:]
    @ObservationIgnored private var scanGenerationBySlot: [PaneSlot: UInt64] = [:]
    @ObservationIgnored private var directorySessionGenerationBySlot: [PaneSlot: UInt64] = [:]
    @ObservationIgnored private var scanTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var watcherScanTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var folderSizeTasks: [PaneSlot: FolderSizeStreamEntry] = [:]
    @ObservationIgnored private var preCachedReadySizesBySlot: [PaneSlot: [URL: FolderSizeState]] = [:]
    @ObservationIgnored private var silentFolderSizeRefreshTasksBySlot: [PaneSlot: [URL: SilentFolderRefreshEntry]] = [:]
    @ObservationIgnored private var trailingFolderSizeRefreshTasksBySlot: [PaneSlot: [URL: TrailingFolderRefreshEntry]] = [:]
    @ObservationIgnored private var folderSizeRefreshStates: [URL: FolderSizeRefreshState] = [:]
    @ObservationIgnored private var pendingFolderSizesBySlot: [PaneSlot: [URL: FolderSizeState]] = [:]
    @ObservationIgnored private var folderSizeFlushTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var excludedDirectoriesSyncTask: Task<Void, Never>?
    @ObservationIgnored private var gitTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var gitPathIndexBySlot: [PaneSlot: GitStatusPathIndexCache] = [:]
    @ObservationIgnored private var watchTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var watchedDirectoryBySlot: [PaneSlot: URL] = [:]
    @ObservationIgnored private var pendingWatchBatchBySlot: [PaneSlot: PendingWatchBatch] = [:]
    @ObservationIgnored private var watchDebounceTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var watchMaxWaitTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var suspendedSlots: Set<PaneSlot> = []
    @ObservationIgnored private var pendingRevealTable: [PendingRevealKey: Set<URL>] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var activeSearchGeneration: UInt64 = 0
    @ObservationIgnored private var activeUndoTask: Task<Void, Never>?
    @ObservationIgnored private var isUndoingOperation: Bool = false
    @ObservationIgnored private var volumeStreamTask: Task<Void, Never>?
    @ObservationIgnored private var shelfStreamTask: Task<Void, Never>?
    @ObservationIgnored private var memorySamplerTask: Task<Void, Never>?
    @ObservationIgnored private var statusClearTask: Task<Void, Never>?
    @ObservationIgnored private var toastClearTask: Task<Void, Never>?
    @ObservationIgnored private var progressClearTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncNavigating: Bool = false
    @ObservationIgnored private var hasStartedLifecycle: Bool = false
    @ObservationIgnored private var effectiveAppearanceObservation: NSKeyValueObservation?
    @ObservationIgnored private var systemThemeObserver: NSObjectProtocol?
    @ObservationIgnored private var appDidBecomeActiveObserver: NSObjectProtocol?

    // Per-Transfer Isolated Merge-First Conflict Continuation Queue
    @ObservationIgnored private var activeConflictTransferID: UUID?
    @ObservationIgnored private var activeConflictContinuation: CheckedContinuation<ConflictDecision, Never>?
    @ObservationIgnored private var queuedConflicts: [(transferID: UUID, conflict: FileConflict, continuation: CheckedContinuation<ConflictDecision, Never>)] = []
    @ObservationIgnored private var stickyConflictByTransfer: [UUID: TransferStickyResolutions] = [:]

    public enum SearchScopeChoice: String, Sendable, CaseIterable, Identifiable {
        case currentFolder = "Current Folder"
        case home = "Home"
        case allVolumes = "All Volumes"

        public var id: String { rawValue }

        public func localizedTitle(_ lang: AppLanguage) -> String {
            switch self {
            case .currentFolder:
                L10n.tr(lang, zh: "当前目录", en: "Current Folder")
            case .home:
                L10n.tr(lang, zh: "主目录", en: "Home")
            case .allVolumes:
                L10n.tr(lang, zh: "全部磁盘", en: "All Volumes")
            }
        }
    }

    // MARK: - Initialization

    public init(
        services: FinderPlusServices,
        initialURLs: [URL] = [],
        initialLayout: PaneLayout? = nil
    ) {
        self.services = services
        let loadedSettings = Self.loadJSON(from: FinderPlusPaths.settingsFileURL) ?? AppSettings.default
        self.settings = loadedSettings
        self.includeExcludedDirectoriesInCurrentSearch = false
        UserDefaults.standard.set(loadedSettings.language.rawValue, forKey: "FinderPlusActiveLanguage")
        self.directoryViewStore = Self.loadJSON(from: FinderPlusPaths.directoryViewsFileURL) ?? [:]
        self.savedWorkspaces = Self.loadJSON(from: FinderPlusPaths.workspacesFileURL) ?? []
        self.customFavorites = Self.loadJSON(from: Self.customFavoritesFileURL) ?? []

        let resolvedLayout: PaneLayout
        if let initialLayout {
            resolvedLayout = initialLayout
        } else if initialURLs.count >= 4 {
            resolvedLayout = .quad
        } else if initialURLs.count >= 2 {
            resolvedLayout = .dualHorizontal
        } else {
            resolvedLayout = loadedSettings.defaultPaneLayout
        }
        self.layout = resolvedLayout

        let fallbackStartURL: URL = {
            let expanded = (loadedSettings.defaultStartDirectoryPath as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            }
            return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        }()

        // Initialize all 4 slots so switching layouts to Dual/Quad happens in 0ms!
        for slot in PaneSlot.allCases {
            paneStates[slot] = PaneRuntimeState()
            let candidateURL: URL
            if slot.rawValue < initialURLs.count {
                candidateURL = initialURLs[slot.rawValue].standardizedFileURL
            } else {
                candidateURL = fallbackStartURL
            }

            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir)
            let dirURL: URL
            let revealTarget: URL?
            if exists && !isDir.boolValue {
                dirURL = candidateURL.deletingLastPathComponent().standardizedFileURL
                revealTarget = candidateURL
            } else {
                dirURL = candidateURL
                revealTarget = nil
            }

            let savedDirView = directoryViewStore[dirURL.path]
            var defaultSort = savedDirView?.sortDescriptor ?? FileSortDescriptor.default
            defaultSort.foldersFirst = loadedSettings.foldersAlwaysOnTop
            defaultSort.naturalNumeric = loadedSettings.naturalNumericSorting
            defaultSort.treatPackagesAsFiles = loadedSettings.treatPackagesAsFiles

            let tab = PaneTabModel(
                directoryURL: dirURL,
                viewMode: savedDirView?.viewMode ?? loadedSettings.defaultViewMode,
                sortDescriptor: defaultSort
            )
            tabsBySlot[slot] = [tab]
            activeTabIndexBySlot[slot] = 0
            if let revealTarget {
                let key = PendingRevealKey(slot: slot, tabID: tab.id, directoryURL: dirURL)
                pendingRevealTable[key] = [revealTarget]
            }
            if let cols = savedDirView?.columns {
                paneStates[slot]?.columns = cols
            }
        }
    }

    // MARK: - Lifecycle Startup & Shutdown

    public func startIfNeeded() {
        guard !hasStartedLifecycle else { return }
        hasStartedLifecycle = true

        installAppearanceObservers()
        installAppActivationObserver()
        applyAppearanceToApplication()
        BrowserUILanguageStore.shared.sync(settings.language)

        if !FileManager.default.fileExists(atPath: FinderPlusPaths.settingsFileURL.path) {
            persistSettings()
        }

        let servicesRef = services
        syncExcludedDirectoriesToEngine(recalculateVisiblePanes: false)

        // Start live streams & initial data hydration
        Task { [weak self] in
            let apps = await servicesRef.externalApps.detectInstalledApps()
            let vols = await servicesRef.volumes.listVolumes()
            let shelf = await servicesRef.shelf.items()
            let status = await servicesRef.systemIntegration.currentStatus()
            let history = await servicesRef.fileOperations.operationHistory()
            guard let self else { return }
            self.detectedApps = apps
            self.volumes = vols
            self.shelfItems = shelf
            self.finderReplacementStatus = status
            self.operationHistory = history
        }

        // Re-acquire `weak self` inside every `for await` iteration so `self` is never retained across suspension!
        volumeStreamTask = Task { [weak self] in
            let stream = servicesRef.volumes.observeVolumes()
            for await updatedVolumes in stream {
                guard let self, !Task.isCancelled else { break }
                self.volumes = updatedVolumes
            }
        }

        shelfStreamTask = Task { [weak self] in
            let stream = servicesRef.shelf.observeItems()
            for await items in stream {
                guard let self, !Task.isCancelled else { break }
                self.shelfItems = items
            }
        }

        // Sample own physical RAM footprint every 3 seconds (`TASK_VM_INFO` `phys_footprint`)
        memorySamplerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { break }
                self.ramFootprintBytes = ProcessMemorySampler.currentPhysicalFootprintBytes()
            }
        }

        for slot in layout.visibleSlots {
            reloadDirectory(in: slot, preserveSelection: true)
        }
    }

    public func shutdown() {
        for task in scanTasks.values { task.cancel() }
        for task in watcherScanTasks.values { task.cancel() }
        for entry in folderSizeTasks.values { entry.task.cancel() }
        folderSizeTasks.removeAll()
        for slot in PaneSlot.allCases {
            cancelSilentFolderSizeRefreshes(in: slot)
        }
        for task in folderSizeFlushTasks.values { task.cancel() }
        excludedDirectoriesSyncTask?.cancel()
        for task in gitTasks.values { task.cancel() }
        for task in watchTasks.values { task.cancel() }
        for task in watchDebounceTasks.values { task.cancel() }
        for task in watchMaxWaitTasks.values { task.cancel() }
        watchMaxWaitTasks.removeAll()
        pendingWatchBatchBySlot.removeAll()
        searchTask?.cancel()
        activeUndoTask?.cancel()
        activeUndoTask = nil
        isUndoingOperation = false
        BrowserContextMenuChecksumManager.shared.cancelActiveChecksum()
        volumeStreamTask?.cancel()
        shelfStreamTask?.cancel()
        memorySamplerTask?.cancel()
        statusClearTask?.cancel()
        toastClearTask?.cancel()
        progressClearTask?.cancel()
        effectiveAppearanceObservation?.invalidate()
        effectiveAppearanceObservation = nil
        if let systemThemeObserver {
            DistributedNotificationCenter.default().removeObserver(systemThemeObserver)
            self.systemThemeObserver = nil
        }
        if let appDidBecomeActiveObserver {
            NotificationCenter.default.removeObserver(appDidBecomeActiveObserver)
            self.appDidBecomeActiveObserver = nil
        }

        // Resume any pending conflict continuations with `.skip` so tasks never leak on teardown
        if let activeCont = activeConflictContinuation {
            activeConflict = nil
            activeConflictTransferID = nil
            activeConflictContinuation = nil
            activeCont.resume(returning: ConflictDecision(resolution: .skip, applyToAll: true))
        }
        while !queuedConflicts.isEmpty {
            let entry = queuedConflicts.removeFirst()
            entry.continuation.resume(returning: ConflictDecision(resolution: .skip, applyToAll: true))
        }
        stickyConflictByTransfer.removeAll()

        let watcherRef = services.watcher
        Task {
            await watcherRef.stopAll()
        }
    }

    public static func detectSystemIsDark() -> Bool {
        if let app = NSApp, app.appearance == nil {
            let match = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua
        }
        let style = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String
        return style?.caseInsensitiveCompare("Dark") == .orderedSame
    }

    private func installAppearanceObservers() {
        if effectiveAppearanceObservation == nil, let app = NSApp {
            effectiveAppearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refreshSystemAppearanceFlag()
                }
            }
        }
        if systemThemeObserver == nil {
            systemThemeObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshSystemAppearanceFlag()
                }
            }
        }
    }

    private func installAppActivationObserver() {
        guard appDidBecomeActiveObserver == nil else { return }
        appDidBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleApplicationDidBecomeActive()
            }
        }
    }

    private func handleApplicationDidBecomeActive() {
        guard settings.calculateFolderSizesAutomatically else { return }
        for slot in layout.visibleSlots {
            let dirURL = activeTab(for: slot).directoryURL.standardizedFileURL
            guard let displayed = paneStates[slot]?.displayedItems, !displayed.isEmpty else { continue }
            var dirtyURLs: Set<URL> = []
            for item in displayed where item.isDirectory && !item.isPackage && !item.isSymlink {
                let stdURL = item.url.standardizedFileURL
                if folderSizeRefreshStates[stdURL]?.isDirty == true {
                    dirtyURLs.insert(stdURL)
                }
            }
            if !dirtyURLs.isEmpty {
                scheduleSilentWatcherFolderSizeRefreshes(
                    for: dirtyURLs,
                    in: slot,
                    directoryURL: dirURL
                )
            }
        }
    }

    public func refreshSystemAppearanceFlag() {
        let detected = Self.detectSystemIsDark()
        if systemIsDark != detected {
            systemIsDark = detected
        }
        syncWindowAppearances()
    }

    public func applyAppearanceToApplication() {
        guard let app = NSApp else { return }
        switch settings.appearanceMode {
        case .dark:
            app.appearance = NSAppearance(named: .darkAqua)
        case .light:
            app.appearance = NSAppearance(named: .aqua)
        case .system:
            // Keep NSApp.appearance = nil so NSApp.effectiveAppearance tracks macOS
            // Automatic Light/Dark transitions live via KVO.
            app.appearance = nil
        }
        refreshSystemAppearanceFlag()
    }

    private func syncWindowAppearances() {
        guard let app = NSApp else { return }
        let targetName: NSAppearance.Name = theme.isDark ? .darkAqua : .aqua
        let targetAppearance = NSAppearance(named: targetName)
        for window in app.windows {
            if window.appearance?.name != targetName {
                window.appearance = targetAppearance
            }
            if let sheet = window.attachedSheet, sheet.appearance?.name != targetName {
                sheet.appearance = targetAppearance
            }
        }
    }

    // MARK: - Active Pane & Tab Accessors

    public func tabs(for slot: PaneSlot) -> [PaneTabModel] {
        tabsBySlot[slot] ?? []
    }

    public func activeTabIndex(for slot: PaneSlot) -> Int {
        let count = tabs(for: slot).count
        guard count > 0 else { return 0 }
        let idx = activeTabIndexBySlot[slot] ?? 0
        return min(max(0, idx), count - 1)
    }

    public func activeTab(for slot: PaneSlot) -> PaneTabModel {
        let list = tabs(for: slot)
        guard !list.isEmpty else {
            return PaneTabModel(directoryURL: FileManager.default.homeDirectoryForCurrentUser)
        }
        return list[activeTabIndex(for: slot)]
    }

    public var currentTab: PaneTabModel {
        activeTab(for: activeSlot)
    }

    public var currentDirectoryURL: URL {
        currentTab.directoryURL
    }

    public var currentPaneState: PaneRuntimeState {
        paneStates[activeSlot] ?? PaneRuntimeState()
    }

    public var selectedItemsInActivePane: [FileItem] {
        let selected = currentTab.selectedURLs
        guard !selected.isEmpty else { return [] }
        return currentPaneState.displayedItems.filter { selected.contains($0.url) }
    }

    public var selectedFolderSizeStateForInspector: FolderSizeState? {
        guard selectedItemsInActivePane.count == 1,
              let first = selectedItemsInActivePane.first,
              first.isDirectory else {
            return nil
        }
        return currentPaneState.folderSizes[first.url]
    }

    public var activeVolumeInfo: VolumeInfo? {
        let path = currentDirectoryURL.standardizedFileURL.path
        return volumes
            .filter { vol in
                let mp = vol.mountPoint.path
                return mp == "/" || path == mp || path.hasPrefix(mp + "/")
            }
            .max(by: { $0.mountPoint.path.count < $1.mountPoint.path.count })
    }

    public var isModalOrPalettePresented: Bool {
        isCommandPalettePresented
            || activeConflict != nil
            || batchRenameRequest != nil
            || newItemRequest != nil
            || fileInfoRequest != nil
            || permanentDeleteRequest != nil
            || isSettingsPresented
            || isSaveWorkspacePresented
    }

    private func mutateActiveTab(in slot: PaneSlot, _ body: (inout PaneTabModel) -> Void) {
        guard var list = tabsBySlot[slot], !list.isEmpty else { return }
        let idx = activeTabIndex(for: slot)
        body(&list[idx])
        tabsBySlot[slot] = list
    }

    /// Immediately clears stale rows, sizes, git status, rename editors, and error state when a pane changes directory.
    private func clearPaneItemsForDirectoryTransition(in slot: PaneSlot) {
        directorySessionGenerationBySlot[slot] = (directorySessionGenerationBySlot[slot] ?? 0) &+ 1
        folderSizeTasks.removeValue(forKey: slot)?.task.cancel()
        preCachedReadySizesBySlot.removeValue(forKey: slot)
        cancelSilentFolderSizeRefreshes(in: slot)
        folderSizeFlushTasks[slot]?.cancel()
        folderSizeFlushTasks.removeValue(forKey: slot)
        pendingFolderSizesBySlot.removeValue(forKey: slot)
        gitTasks[slot]?.cancel()
        gitTasks.removeValue(forKey: slot)
        gitPathIndexBySlot.removeValue(forKey: slot)

        var state = paneStates[slot] ?? PaneRuntimeState()
        state.rawItems = []
        state.displayedItems = []
        state.totalCount = 0
        state.hiddenCount = 0
        state.folderSizes = [:]
        state.maxSiblingLogicalBytes = 0
        state.gitStatus = nil
        state.errorMessage = nil
        state.inlineRenameTargetURL = nil
        state.scrollToURL = nil
        paneStates[slot] = state
    }

    /// Suspends a hidden pane slot, cancelling its watcher, folder-size stream/refreshes,
    /// Git status task, and pending scan/debounce tasks so hidden panes consume zero background I/O.
    public func suspendPane(slot: PaneSlot) {
        suspendedSlots.insert(slot)
        scanGenerationBySlot[slot] = (scanGenerationBySlot[slot] ?? 0) &+ 1
        directorySessionGenerationBySlot[slot] = (directorySessionGenerationBySlot[slot] ?? 0) &+ 1

        scanTasks.removeValue(forKey: slot)?.cancel()
        watcherScanTasks.removeValue(forKey: slot)?.cancel()
        folderSizeTasks.removeValue(forKey: slot)?.task.cancel()
        preCachedReadySizesBySlot.removeValue(forKey: slot)
        cancelSilentFolderSizeRefreshes(in: slot)
        folderSizeFlushTasks.removeValue(forKey: slot)?.cancel()
        pendingFolderSizesBySlot.removeValue(forKey: slot)
        gitTasks.removeValue(forKey: slot)?.cancel()
        watchDebounceTasks.removeValue(forKey: slot)?.cancel()
        watchMaxWaitTasks.removeValue(forKey: slot)?.cancel()
        pendingWatchBatchBySlot.removeValue(forKey: slot)
        watchTasks.removeValue(forKey: slot)?.cancel()

        if let previous = watchedDirectoryBySlot.removeValue(forKey: slot) {
            let stillWatchedElsewhere = watchedDirectoryBySlot.contains { otherSlot, otherDir in
                otherSlot != slot && otherDir == previous && watchTasks[otherSlot] != nil
            }
            if !stillWatchedElsewhere {
                let watcherRef = services.watcher
                Task {
                    await watcherRef.stopWatching(directory: previous)
                }
            }
        }

        if var state = paneStates[slot] {
            state.isLoading = false
            // Clear any transient `.calculating` spinners from cancelled streams.
            state.folderSizes = state.folderSizes.filter { !$0.value.isCalculating }
            paneStates[slot] = state
        }
    }

    /// Resumes a pane slot that became visible again, re-establishing its watcher and refreshing
    /// its snapshot so stale contents from while it was hidden are never displayed.
    public func resumePane(slot: PaneSlot) {
        guard layout.visibleSlots.contains(slot) else { return }
        suspendedSlots.remove(slot)
        reloadDirectory(in: slot, preserveSelection: true)
    }

    // MARK: - Multi-Pane Layout & Focus (`0ms` Transitions)

    public func setLayout(_ newLayout: PaneLayout) {
        guard layout != newLayout else { return }
        let previousSlots = Set(layout.visibleSlots)
        let nextSlots = Set(newLayout.visibleSlots)
        let hiddenSlots = previousSlots.subtracting(nextSlots)
        let revealedSlots = nextSlots.subtracting(previousSlots)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            layout = newLayout
            if !newLayout.visibleSlots.contains(activeSlot) {
                activeSlot = newLayout.visibleSlots.first ?? .primary
            }
        }

        for slot in hiddenSlots {
            suspendPane(slot: slot)
        }
        for slot in revealedSlots {
            resumePane(slot: slot)
        }
    }

    public func activatePane(_ slot: PaneSlot) {
        guard activeSlot != slot, layout.visibleSlots.contains(slot) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isEditingAddressBar = false
            activeSlot = slot
        }
        QuickLookPanelBridge.shared.updateSelection(Array(activeTab(for: slot).selectedURLs))
    }

    public func focusNextPane() {
        let visible = layout.visibleSlots
        guard visible.count > 1 else { return }
        let currentIdx = visible.firstIndex(of: activeSlot) ?? 0
        let nextSlot = visible[(currentIdx + 1) % visible.count]
        activatePane(nextSlot)
    }

    // MARK: - Per-Pane Multi-Tab Management (`Cmd+T`, `Cmd+W`, `Ctrl+Tab`)

    @discardableResult
    public func createNewTab(
        in slot: PaneSlot? = nil,
        directoryURL: URL? = nil,
        selectNewTab: Bool = true,
        revealTargets: Set<URL> = []
    ) -> PaneTabModel {
        let targetSlot = slot ?? activeSlot
        let baseTab = activeTab(for: targetSlot)
        let dir = (directoryURL ?? baseTab.directoryURL).standardizedFileURL
        let savedView = directoryViewStore[dir.path]

        let newTab = PaneTabModel(
            directoryURL: dir,
            viewMode: savedView?.viewMode ?? baseTab.viewMode,
            sortDescriptor: savedView?.sortDescriptor ?? baseTab.sortDescriptor
        )

        if !revealTargets.isEmpty {
            let key = PendingRevealKey(slot: targetSlot, tabID: newTab.id, directoryURL: dir)
            pendingRevealTable[key] = revealTargets
        }

        let previousDir = baseTab.directoryURL.standardizedFileURL
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            var list = tabsBySlot[targetSlot] ?? []
            list.append(newTab)
            tabsBySlot[targetSlot] = list
            if selectNewTab {
                activeTabIndexBySlot[targetSlot] = list.count - 1
                activeSlot = targetSlot
            }
        }
        if selectNewTab {
            if previousDir != dir {
                clearPaneItemsForDirectoryTransition(in: targetSlot)
            }
            applyStoredColumns(for: dir, in: targetSlot)
            reloadDirectory(in: targetSlot, preserveSelection: false)
        }
        return newTab
    }

    public func closeTab(id: UUID? = nil, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        guard var list = tabsBySlot[targetSlot] else { return }
        if list.count <= 1 {
            if layout != .single && targetSlot != .primary && layout.paneCount == 2 {
                setLayout(.single)
            }
            return
        }
        let removeIdx: Int
        if let id, let found = list.firstIndex(where: { $0.id == id }) {
            removeIdx = found
        } else {
            removeIdx = activeTabIndex(for: targetSlot)
        }
        if list[removeIdx].isPinned && id == nil {
            showTransientStatus(
                L10n.tr(
                    settings.language,
                    zh: "标签页已固定 — 请先取消固定后再使用 ⌘W 关闭",
                    en: "Tab is pinned — unpin before closing with ⌘W"
                )
            )
            return
        }
        let removedTabID = list[removeIdx].id
        pendingRevealTable = pendingRevealTable.filter { $0.key.tabID != removedTabID }
        let oldDir = activeTab(for: targetSlot).directoryURL.standardizedFileURL

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            list.remove(at: removeIdx)
            tabsBySlot[targetSlot] = list
            let currentIdx = activeTabIndexBySlot[targetSlot] ?? 0
            let nextIdx = min(max(0, currentIdx >= removeIdx ? currentIdx - 1 : currentIdx), list.count - 1)
            activeTabIndexBySlot[targetSlot] = nextIdx
        }
        let newDir = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        if newDir != oldDir {
            clearPaneItemsForDirectoryTransition(in: targetSlot)
        }
        applyStoredColumns(for: newDir, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: true)
    }

    public func selectTab(id: UUID, in slot: PaneSlot) {
        guard let list = tabsBySlot[slot],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        let oldDir = activeTab(for: slot).directoryURL.standardizedFileURL
        var didSwitchTab = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            activeSlot = slot
            isEditingAddressBar = false
            if activeTabIndexBySlot[slot] != idx {
                activeTabIndexBySlot[slot] = idx
                didSwitchTab = true
            }
        }
        guard didSwitchTab else { return }
        let newDir = activeTab(for: slot).directoryURL.standardizedFileURL
        if newDir != oldDir {
            clearPaneItemsForDirectoryTransition(in: slot)
        }
        applyStoredColumns(for: newDir, in: slot)
        reloadDirectory(in: slot, preserveSelection: true)
    }

    public func selectNextTabInActivePane() {
        let list = tabs(for: activeSlot)
        guard list.count > 1 else { return }
        let oldDir = activeTab(for: activeSlot).directoryURL.standardizedFileURL
        let nextIdx = (activeTabIndex(for: activeSlot) + 1) % list.count
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            activeTabIndexBySlot[activeSlot] = nextIdx
        }
        let newDir = activeTab(for: activeSlot).directoryURL.standardizedFileURL
        if newDir != oldDir {
            clearPaneItemsForDirectoryTransition(in: activeSlot)
        }
        applyStoredColumns(for: newDir, in: activeSlot)
        reloadDirectory(in: activeSlot, preserveSelection: true)
    }

    public func togglePinTab(id: UUID, in slot: PaneSlot) {
        guard var list = tabsBySlot[slot],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].isPinned.toggle()
        tabsBySlot[slot] = list
    }

    public func closeOtherTabs(keeping id: UUID, in slot: PaneSlot) {
        guard let list = tabsBySlot[slot] else { return }
        let filtered = list.filter { $0.id == id || $0.isPinned }
        guard !filtered.isEmpty else { return }
        let keptIDs = Set(filtered.map(\.id))
        pendingRevealTable = pendingRevealTable.filter { keptIDs.contains($0.key.tabID) }
        let oldDir = activeTab(for: slot).directoryURL.standardizedFileURL
        tabsBySlot[slot] = filtered
        activeTabIndexBySlot[slot] = filtered.firstIndex(where: { $0.id == id }) ?? 0
        let newDir = activeTab(for: slot).directoryURL.standardizedFileURL
        if newDir != oldDir {
            clearPaneItemsForDirectoryTransition(in: slot)
        }
        reloadDirectory(in: slot, preserveSelection: true)
    }

    // MARK: - Navigation, History, Parent Auto-Select & Sync Browsing

    public func navigate(
        to destination: URL,
        in slot: PaneSlot? = nil,
        inNewTab: Bool = false,
        revealTargets: Set<URL> = []
    ) {
        let targetSlot = slot ?? activeSlot
        let standardized = destination.standardizedFileURL

        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), !isDir.boolValue {
            let parent = standardized.deletingLastPathComponent().standardizedFileURL
            navigate(to: parent, in: targetSlot, inNewTab: inNewTab, revealTargets: [standardized])
            return
        }

        if inNewTab {
            createNewTab(
                in: targetSlot,
                directoryURL: standardized,
                selectNewTab: true,
                revealTargets: revealTargets
            )
            return
        }

        let currentTabBefore = activeTab(for: targetSlot)
        let previousDir = currentTabBefore.directoryURL.standardizedFileURL
        isEditingAddressBar = false
        paneStates[targetSlot]?.inlineRenameTargetURL = nil

        if previousDir == standardized {
            if !revealTargets.isEmpty {
                applyRevealTargets(revealTargets, in: targetSlot)
            } else {
                reloadDirectory(in: targetSlot, preserveSelection: true)
            }
            return
        }

        // Clear stale rows & selection immediately before starting scan of new directory
        clearPaneItemsForDirectoryTransition(in: targetSlot)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            mutateActiveTab(in: targetSlot) { tab in
                tab.navigate(to: standardized)
                // Do not pre-select `lastExitedChildURL` until confirmed in scanned snapshot
                tab.selectedURLs = []
                tab.focusedURL = nil
                if let saved = directoryViewStore[standardized.path] {
                    tab.viewMode = saved.viewMode
                    tab.sortDescriptor = saved.sortDescriptor
                }
            }
        }

        if !revealTargets.isEmpty {
            let updatedTab = activeTab(for: targetSlot)
            let key = PendingRevealKey(slot: targetSlot, tabID: updatedTab.id, directoryURL: standardized)
            pendingRevealTable[key] = revealTargets
        }

        applyStoredColumns(for: standardized, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: false)

        // Dual/Multi-Pane Sync Browsing propagation
        if syncBrowsingEnabled && !isSyncNavigating && layout.paneCount >= 2 {
            propagateSyncNavigation(from: previousDir, to: standardized, originSlot: targetSlot)
        }
    }

    public func navigateBack(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        var moved = false
        let oldDir = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        mutateActiveTab(in: targetSlot) { tab in
            moved = tab.goBack()
        }
        guard moved else { return }
        let newDir = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        if newDir != oldDir {
            clearPaneItemsForDirectoryTransition(in: targetSlot)
        }
        applyStoredColumns(for: newDir, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: false)
        if syncBrowsingEnabled && !isSyncNavigating && layout.paneCount >= 2 {
            propagateSyncNavigation(from: oldDir, to: newDir, originSlot: targetSlot)
        }
    }

    public func navigateForward(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        var moved = false
        let oldDir = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        mutateActiveTab(in: targetSlot) { tab in
            moved = tab.goForward()
        }
        guard moved else { return }
        let newDir = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        if newDir != oldDir {
            clearPaneItemsForDirectoryTransition(in: targetSlot)
        }
        applyStoredColumns(for: newDir, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: false)
        if syncBrowsingEnabled && !isSyncNavigating && layout.paneCount >= 2 {
            propagateSyncNavigation(from: oldDir, to: newDir, originSlot: targetSlot)
        }
    }

    public func navigateUp(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        let current = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        guard current.path != "/" else { return }
        let parent = current.deletingLastPathComponent().standardizedFileURL
        navigate(to: parent, in: targetSlot, inNewTab: false)
    }

    private func propagateSyncNavigation(from oldDir: URL, to newDir: URL, originSlot: PaneSlot) {
        isSyncNavigating = true
        defer { isSyncNavigating = false }

        let oldPath = oldDir.standardizedFileURL.path
        let newPath = newDir.standardizedFileURL.path

        for siblingSlot in layout.visibleSlots where siblingSlot != originSlot {
            let siblingDir = activeTab(for: siblingSlot).directoryURL.standardizedFileURL
            var targetSiblingURL: URL?

            if oldDir.deletingLastPathComponent().standardizedFileURL == newDir {
                if siblingDir.path != "/" {
                    targetSiblingURL = siblingDir.deletingLastPathComponent().standardizedFileURL
                }
            } else if newPath.hasPrefix(oldPath == "/" ? "/" : oldPath + "/") {
                let relative = String(newPath.dropFirst(oldPath == "/" ? 1 : oldPath.count + 1))
                let candidate = siblingDir.appendingPathComponent(relative, isDirectory: true).standardizedFileURL
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    targetSiblingURL = candidate
                }
            }

            if let targetSiblingURL, targetSiblingURL != siblingDir {
                clearPaneItemsForDirectoryTransition(in: siblingSlot)
                mutateActiveTab(in: siblingSlot) { tab in
                    tab.navigate(to: targetSiblingURL)
                    tab.selectedURLs = []
                    tab.focusedURL = nil
                }
                applyStoredColumns(for: targetSiblingURL, in: siblingSlot)
                reloadDirectory(in: siblingSlot, preserveSelection: false)
            }
        }
    }

    /// Handles incoming `'misc'/'mvis'` (Reveal in Finder), `'aevt'/'odoc'` (Open), and CLI path requests.
    public func openOrRevealExternalURLs(_ urls: [URL], forceReveal: Bool = false) {
        let cleaned = urls.map(\.standardizedFileURL)
        guard !cleaned.isEmpty else { return }

        if cleaned.count == 2 && !forceReveal {
            var dir0: ObjCBool = false
            var dir1: ObjCBool = false
            if FileManager.default.fileExists(atPath: cleaned[0].path, isDirectory: &dir0), dir0.boolValue,
               FileManager.default.fileExists(atPath: cleaned[1].path, isDirectory: &dir1), dir1.boolValue {
                navigate(to: cleaned[0], in: .primary)
                if layout != .dualHorizontal {
                    setLayout(.dualHorizontal)
                }
                navigate(to: cleaned[1], in: .secondary)
                return
            }
        }

        var directoriesToOpen: [URL] = []
        var filesByParent: [URL: Set<URL>] = [:]

        for url in cleaned {
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if forceReveal || (exists && !isDir.boolValue) {
                let parent = url.deletingLastPathComponent().standardizedFileURL
                filesByParent[parent, default: []].insert(url)
            } else {
                directoriesToOpen.append(url)
            }
        }

        var openedFirst = false
        for (parent, targets) in filesByParent {
            navigate(to: parent, in: activeSlot, inNewTab: openedFirst, revealTargets: targets)
            openedFirst = true
        }
        for dir in directoriesToOpen {
            navigate(to: dir, in: activeSlot, inNewTab: openedFirst)
            openedFirst = true
        }
    }

    private func applyRevealTargets(_ targets: Set<URL>, in slot: PaneSlot) {
        let tab = activeTab(for: slot)
        let dir = tab.directoryURL.standardizedFileURL
        let key = PendingRevealKey(slot: slot, tabID: tab.id, directoryURL: dir)
        pendingRevealTable.removeValue(forKey: key)

        let state = paneStates[slot] ?? PaneRuntimeState()
        if state.isLoading || (state.rawItems.isEmpty && state.errorMessage == nil) {
            // Snapshot not yet hydrated — store scoped pending reveal and scan!
            pendingRevealTable[key] = targets
            reloadDirectory(in: slot, preserveSelection: true)
            return
        }

        let visibleURLs = Set(state.displayedItems.map(\.url))
        let validTargets = targets.intersection(visibleURLs)
        if validTargets.isEmpty {
            // Target may have just been created on disk; queue scoped reveal and rescan once
            pendingRevealTable[key] = targets
            reloadDirectory(in: slot, preserveSelection: true)
            return
        }

        let firstTarget = validTargets.first
        mutateActiveTab(in: slot) { t in
            t.selectedURLs = validTargets
            t.focusedURL = firstTarget
        }
        paneStates[slot]?.scrollToURL = firstTarget
        if slot == activeSlot {
            QuickLookPanelBridge.shared.updateSelection(Array(validTargets))
        }
    }

    // MARK: - Full Async Reactive Directory Pipeline

    public func reloadDirectory(in slot: PaneSlot? = nil, preserveSelection: Bool = true) {
        let targetSlot = slot ?? activeSlot
        let tab = activeTab(for: targetSlot)
        let expectedTabID = tab.id
        let directoryURL = tab.directoryURL.standardizedFileURL

        scanTasks[targetSlot]?.cancel()
        watcherScanTasks[targetSlot]?.cancel()
        watcherScanTasks.removeValue(forKey: targetSlot)
        folderSizeTasks.removeValue(forKey: targetSlot)?.task.cancel()
        preCachedReadySizesBySlot.removeValue(forKey: targetSlot)
        cancelSilentFolderSizeRefreshes(in: targetSlot)
        folderSizeFlushTasks[targetSlot]?.cancel()
        folderSizeFlushTasks.removeValue(forKey: targetSlot)
        pendingFolderSizesBySlot.removeValue(forKey: targetSlot)
        gitTasks[targetSlot]?.cancel()
        gitTasks.removeValue(forKey: targetSlot)

        let nextGeneration = (scanGenerationBySlot[targetSlot] ?? 0) &+ 1
        scanGenerationBySlot[targetSlot] = nextGeneration
        directorySessionGenerationBySlot[targetSlot] = (directorySessionGenerationBySlot[targetSlot] ?? 0) &+ 1

        paneStates[targetSlot, default: PaneRuntimeState()].isLoading = true
        paneStates[targetSlot]?.errorMessage = nil

        if layout.visibleSlots.contains(targetSlot) {
            ensureDirectoryWatcher(for: directoryURL, in: targetSlot)
        }

        let scannerRef = services.scanner
        let exclusionsSync = excludedDirectoriesSyncTask
        scanTasks[targetSlot] = Task { [weak self] in
            _ = await exclusionsSync?.value
            guard !Task.isCancelled else { return }
            do {
                let snapshot = try await scannerRef.scanDirectory(
                    at: directoryURL,
                    includeHidden: true
                )
                guard let self, !Task.isCancelled else { return }
                guard self.scanGenerationBySlot[targetSlot] == nextGeneration else { return }
                let activeNow = self.activeTab(for: targetSlot)
                guard activeNow.id == expectedTabID,
                      activeNow.directoryURL.standardizedFileURL == directoryURL else { return }

                var state = self.paneStates[targetSlot] ?? PaneRuntimeState()
                state.rawItems = snapshot.items
                state.scanDurationMicroseconds = snapshot.scanDurationMicroseconds
                state.isLoading = false
                state.errorMessage = nil

                let currentURLs = Set(snapshot.items.map(\.url))
                state.folderSizes = state.folderSizes.filter { currentURLs.contains($0.key) }
                if let renameURL = state.inlineRenameTargetURL, !currentURLs.contains(renameURL) {
                    state.inlineRenameTargetURL = nil
                }

                self.paneStates[targetSlot] = state
                self.recomputeDisplayedItems(in: targetSlot)

                let visibleURLs = Set(self.paneStates[targetSlot]?.displayedItems.map(\.url) ?? [])
                let revealKey = PendingRevealKey(
                    slot: targetSlot,
                    tabID: expectedTabID,
                    directoryURL: directoryURL
                )

                let currentTabNow = self.activeTab(for: targetSlot)
                if let pending = self.pendingRevealTable.removeValue(forKey: revealKey), !pending.isEmpty {
                    let valid = pending.intersection(visibleURLs)
                    let target = valid.first
                    self.mutateActiveTab(in: targetSlot) { t in
                        t.selectedURLs = valid
                        t.focusedURL = target
                    }
                    self.paneStates[targetSlot]?.scrollToURL = target
                    if targetSlot == self.activeSlot {
                        QuickLookPanelBridge.shared.updateSelection(Array(valid))
                    }
                } else if let exitedChild = currentTabNow.lastExitedChildURL {
                    let isVisible = visibleURLs.contains(exitedChild)
                    self.mutateActiveTab(in: targetSlot) { t in
                        t.selectedURLs = isVisible ? [exitedChild] : []
                        t.focusedURL = isVisible ? exitedChild : nil
                        t.lastExitedChildURL = nil
                    }
                    self.paneStates[targetSlot]?.scrollToURL = isVisible ? exitedChild : nil
                } else if preserveSelection {
                    let validSelected = currentTabNow.selectedURLs.intersection(visibleURLs)
                    let validFocused = currentTabNow.focusedURL.flatMap { visibleURLs.contains($0) ? $0 : nil }
                        ?? validSelected.first
                    self.mutateActiveTab(in: targetSlot) { t in
                        t.selectedURLs = validSelected
                        t.focusedURL = validFocused
                    }
                } else {
                    self.mutateActiveTab(in: targetSlot) { t in
                        t.selectedURLs = []
                        t.focusedURL = nil
                    }
                }

                if self.settings.showGitStatusBadges {
                    self.startGitStatusEnrichment(
                        for: directoryURL,
                        in: targetSlot,
                        expectedGeneration: nextGeneration
                    )
                }

                if self.settings.calculateFolderSizesAutomatically {
                    self.startFolderSizeStream(for: targetSlot, forceRefresh: false)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                guard self.scanGenerationBySlot[targetSlot] == nextGeneration else { return }
                guard self.activeTab(for: targetSlot).directoryURL.standardizedFileURL == directoryURL else { return }

                // Never leave stale rows from an older folder actionable under a failed scan!
                var failedState = self.paneStates[targetSlot] ?? PaneRuntimeState()
                failedState.rawItems = []
                failedState.displayedItems = []
                failedState.totalCount = 0
                failedState.hiddenCount = 0
                failedState.folderSizes = [:]
                failedState.maxSiblingLogicalBytes = 0
                failedState.gitStatus = nil
                failedState.inlineRenameTargetURL = nil
                failedState.scrollToURL = nil
                failedState.isLoading = false
                failedState.errorMessage = error.localizedDescription
                self.paneStates[targetSlot] = failedState

                self.mutateActiveTab(in: targetSlot) { t in
                    t.selectedURLs = []
                    t.focusedURL = nil
                }
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    private func recomputeAllVisiblePanes() {
        for slot in layout.visibleSlots {
            recomputeDisplayedItems(in: slot)
        }
    }

    public func recomputeDisplayedItems(in slot: PaneSlot) {
        guard var state = paneStates[slot] else { return }
        let tab = activeTab(for: slot)
        let cutSet = activeCutURLSet()

        // Single-pass prebuilt normalized Git path index (O(1) lookup per item, eliminating O(D * G) loops).
        let normalizedGitByPath: [String: GitFileStatus]
        if settings.showGitStatusBadges, let gitStatus = state.gitStatus, !gitStatus.fileStatuses.isEmpty {
            if let cached = gitPathIndexBySlot[slot], cached.status == gitStatus {
                normalizedGitByPath = cached.byNormalizedPath
            } else {
                let built = Self.buildNormalizedGitStatusIndex(from: gitStatus)
                gitPathIndexBySlot[slot] = GitStatusPathIndexCache(status: gitStatus, byNormalizedPath: built)
                normalizedGitByPath = built
            }
        } else {
            normalizedGitByPath = [:]
        }

        var hiddenCounter = 0
        var nonHiddenCounter = 0

        var maxBytes: Int64 = 0
        var working: [FileItem] = []
        working.reserveCapacity(state.rawItems.count)

        let filterLower = tab.inlineFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        for var item in state.rawItems {
            if item.isHidden {
                hiddenCounter += 1
                if !settings.showHiddenFiles {
                    continue
                }
            } else {
                nonHiddenCounter += 1
            }

            if let tagFilter = activeTagFilter {
                let matchesTag = item.finderTags.contains { tag in
                    if tagFilter.color != .none {
                        return tag.color == tagFilter.color
                    }
                    return tag.name.caseInsensitiveCompare(tagFilter.name) == .orderedSame
                }
                if !matchesTag { continue }
            }

            if !filterLower.isEmpty {
                if !Self.fuzzyOrSubstringMatches(name: item.name, queryLower: filterLower) {
                    continue
                }
            }

            item.cutState = cutSet.contains(item.url.standardizedFileURL) ? .cutPending : .normal

            if settings.showGitStatusBadges, !normalizedGitByPath.isEmpty {
                let itemPath = Self.normalizedPathKey(for: item.url)
                if let resolvedStatus = normalizedGitByPath[itemPath] {
                    item.gitStatus = resolvedStatus
                }
            } else {
                item.gitStatus = .unmodified
            }

            if item.isDirectory, !item.isSymlink, let sizeBytes = state.folderSizes[item.url]?.logicalBytes {
                item.size = sizeBytes
            }

            if item.size > maxBytes {
                maxBytes = item.size
            }

            working.append(item)
        }

        if maxBytes != state.maxSiblingLogicalBytes || settings.logarithmicFolderSizeBars {
            var updatedSizes: [URL: FolderSizeState] = [:]
            updatedSizes.reserveCapacity(state.folderSizes.count)
            for (url, szState) in state.folderSizes {
                updatedSizes[url] = szState.withMaxSibling(
                    maxBytes,
                    logarithmic: settings.logarithmicFolderSizeBars
                )
            }
            state.folderSizes = updatedSizes
        }

        state.maxSiblingLogicalBytes = maxBytes
        state.hiddenCount = hiddenCounter
        state.totalCount = settings.showHiddenFiles ? (nonHiddenCounter + hiddenCounter) : nonHiddenCounter

        var effectiveSort = tab.sortDescriptor
        effectiveSort.foldersFirst = settings.foldersAlwaysOnTop
        effectiveSort.naturalNumeric = settings.naturalNumericSorting
        effectiveSort.treatPackagesAsFiles = settings.treatPackagesAsFiles

        state.displayedItems = effectiveSort.sorted(working, folderSizes: state.folderSizes)
        paneStates[slot] = state

        // Prune hidden / filtered-out items from selection so destructive commands never hit invisible items!
        if !state.isLoading {
            let visibleURLs = Set(state.displayedItems.map(\.url))
            let prunedSelection = tab.selectedURLs.intersection(visibleURLs)
            let prunedFocused: URL? = if let f = tab.focusedURL, visibleURLs.contains(f) {
                f
            } else {
                prunedSelection.first
            }
            if prunedSelection != tab.selectedURLs || prunedFocused != tab.focusedURL {
                mutateActiveTab(in: slot) { t in
                    t.selectedURLs = prunedSelection
                    t.focusedURL = prunedFocused
                }
                if slot == activeSlot {
                    QuickLookPanelBridge.shared.updateSelection(Array(prunedSelection))
                }
            }
        }
    }

    private static func fuzzyOrSubstringMatches(name: String, queryLower: String) -> Bool {
        let lowerName = name.lowercased()
        if lowerName.contains(queryLower) { return true }
        var qIdx = queryLower.startIndex
        for ch in lowerName {
            if ch == queryLower[qIdx] {
                qIdx = queryLower.index(after: qIdx)
                if qIdx == queryLower.endIndex { return true }
            }
        }
        return false
    }

    nonisolated private static func normalizedPathKey(for url: URL) -> String {
        let p = url.standardizedFileURL.path
        if p.count > 1 && p.hasSuffix("/") {
            return String(p.dropLast())
        }
        return p
    }

    /// Builds a normalized `[String: GitFileStatus]` map with ancestor directory aggregation in a single pass
    /// (`O(G * depth)`), eliminating `O(D * G)` prefix scans on the main thread.
    nonisolated private static func buildNormalizedGitStatusIndex(
        from gitStatus: GitRepositoryStatus
    ) -> [String: GitFileStatus] {
        let repoRootPath = normalizedPathKey(for: gitStatus.rootURL)
        var byPath: [String: GitFileStatus] = [:]
        byPath.reserveCapacity(gitStatus.fileStatuses.count * 2)

        for (rawURL, status) in gitStatus.fileStatuses {
            var currentPath = normalizedPathKey(for: rawURL)
            if let existing = byPath[currentPath] {
                if status < existing {
                    byPath[currentPath] = status
                }
            } else {
                byPath[currentPath] = status
            }

            // Propagate highest-priority status up ancestor directories within the repo root.
            while currentPath.count > repoRootPath.count, currentPath != "/" {
                guard let slashIdx = currentPath.lastIndex(of: "/") else { break }
                let parentPath = slashIdx == currentPath.startIndex ? "/" : String(currentPath[..<slashIdx])
                if let existingParent = byPath[parentPath] {
                    if status < existingParent {
                        byPath[parentPath] = status
                    } else {
                        // Ancestor already carries an equal or higher-priority status; stop climbing.
                        break
                    }
                } else {
                    byPath[parentPath] = status
                }
                if parentPath == repoRootPath {
                    break
                }
                currentPath = parentPath
            }
        }
        return byPath
    }

    private func startGitStatusEnrichment(
        for directoryURL: URL,
        in slot: PaneSlot,
        expectedGeneration: UInt64
    ) {
        gitTasks[slot]?.cancel()
        guard settings.showGitStatusBadges, layout.visibleSlots.contains(slot) else {
            gitTasks.removeValue(forKey: slot)
            return
        }
        let gitRef = services.gitStatus
        gitTasks[slot] = Task { [weak self] in
            let status = await gitRef.statusSummary(for: directoryURL)
            let prebuiltIndex: [String: GitFileStatus]? = await Task.detached(priority: .utility) {
                guard let status, !status.fileStatuses.isEmpty else { return nil }
                return WorkspaceViewModel.buildNormalizedGitStatusIndex(from: status)
            }.value
            guard let self, !Task.isCancelled else { return }
            guard self.settings.showGitStatusBadges else { return }
            guard self.scanGenerationBySlot[slot] == expectedGeneration else { return }
            guard self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else { return }
            self.paneStates[slot]?.gitStatus = status
            if let status, let prebuiltIndex {
                self.gitPathIndexBySlot[slot] = GitStatusPathIndexCache(
                    status: status,
                    byNormalizedPath: prebuiltIndex
                )
            } else {
                self.gitPathIndexBySlot.removeValue(forKey: slot)
            }
            self.recomputeDisplayedItems(in: slot)
        }
    }

    private func cancelAllGitStatusWorkAndClearBadges() {
        for task in gitTasks.values {
            task.cancel()
        }
        gitTasks.removeAll()
        gitPathIndexBySlot.removeAll()
        for slot in PaneSlot.allCases {
            paneStates[slot]?.gitStatus = nil
        }
        recomputeAllVisiblePanes()
    }

    private func cancelAllAutomaticFolderSizeWork() {
        var urlsToCancel: [URL] = []
        for slot in PaneSlot.allCases {
            cancelSilentFolderSizeRefreshes(in: slot)
            let isManual = folderSizeTasks[slot]?.isManual ?? false
            if !isManual {
                folderSizeTasks.removeValue(forKey: slot)?.task.cancel()
                preCachedReadySizesBySlot.removeValue(forKey: slot)
                folderSizeFlushTasks.removeValue(forKey: slot)?.cancel()
                pendingFolderSizesBySlot.removeValue(forKey: slot)
                if var state = paneStates[slot] {
                    for (url, sz) in state.folderSizes where sz.isCalculating {
                        urlsToCancel.append(url)
                    }
                    state.folderSizes = state.folderSizes.filter { !$0.value.isCalculating }
                    paneStates[slot] = state
                }
            }
        }
        if !urlsToCancel.isEmpty {
            let folderSizesRef = services.folderSizes
            Task {
                await folderSizesRef.cancelCalculations(for: urlsToCancel)
            }
        }
        recomputeAllVisiblePanes()
    }

    // MARK: - 120Hz Coalesced Folder-Size Streaming (`~32ms` Flush, Symlinks & CloudStorage Auto-Excluded)

    private static func isAutomaticSizingExcluded(folderURL: URL) -> Bool {
        let stdPath = normalizedPathKey(for: folderURL)
        let cloudStoragePath = normalizedPathKey(
            for: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/CloudStorage", isDirectory: true)
        )
        return stdPath == cloudStoragePath
    }

    private func updateFolderRefreshState(
        for rawURL: URL,
        _ mutate: (inout FolderSizeRefreshState) -> Void
    ) {
        let url = rawURL.standardizedFileURL
        let now = ContinuousClock.now
        var state = folderSizeRefreshStates[url] ?? FolderSizeRefreshState(lastTouchedAt: now)
        state.lastTouchedAt = now
        mutate(&state)
        folderSizeRefreshStates[url] = state
        pruneFolderRefreshStatesIfNeeded()
    }

    private func pruneFolderRefreshStatesIfNeeded() {
        guard folderSizeRefreshStates.count > Self.maxFolderSizeRefreshStateEntries else { return }
        var protected: Set<URL> = []
        for slot in layout.visibleSlots {
            if let items = paneStates[slot]?.displayedItems {
                for item in items where item.isDirectory {
                    protected.insert(item.url.standardizedFileURL)
                }
            }
        }
        let targetCount = Self.maxFolderSizeRefreshStateEntries - 256
        let removable = folderSizeRefreshStates
            .filter { !protected.contains($0.key) }
            .sorted { $0.value.lastTouchedAt < $1.value.lastTouchedAt }
        var toDrop = folderSizeRefreshStates.count - targetCount
        for (url, _) in removable where toDrop > 0 {
            folderSizeRefreshStates.removeValue(forKey: url)
            toDrop -= 1
        }
        if toDrop > 0 {
            let remaining = folderSizeRefreshStates
                .sorted { $0.value.lastTouchedAt < $1.value.lastTouchedAt }
            for (url, _) in remaining.prefix(toDrop) {
                folderSizeRefreshStates.removeValue(forKey: url)
            }
        }
    }

    private func recordFolderSizeSuccess(
        for rawURL: URL,
        fileCount: Int,
        directoryCount: Int
    ) {
        let now = ContinuousClock.now
        updateFolderRefreshState(for: rawURL) { state in
            state.lastScanCompletedAt = now
            state.retryAfter = nil
            state.consecutiveFailures = 0
            state.lastKnownFileCount = fileCount
            state.lastKnownDirectoryCount = directoryCount
        }
    }

    private func recordFolderSizeFailure(for rawURL: URL) {
        let now = ContinuousClock.now
        updateFolderRefreshState(for: rawURL) { state in
            state.consecutiveFailures += 1
            let exponent = min(max(0, state.consecutiveFailures - 1), 3)
            let backoffSeconds = min(300.0 * pow(2.0, Double(exponent)), 2_400.0)
            state.lastScanCompletedAt = now
            state.retryAfter = now.advanced(by: .seconds(backoffSeconds))
        }
    }

    private func clearFolderRefreshBackoff(for rawURL: URL) {
        let url = rawURL.standardizedFileURL
        guard var state = folderSizeRefreshStates[url] else { return }
        state.retryAfter = nil
        state.consecutiveFailures = 0
        state.isDirty = false
        state.lastScanCompletedAt = nil
        state.lastTouchedAt = ContinuousClock.now
        folderSizeRefreshStates[url] = state
    }

    private func isInFailureBackoff(for rawURL: URL, now: ContinuousClock.Instant = .now) -> Bool {
        let url = rawURL.standardizedFileURL
        guard let retryAfter = folderSizeRefreshStates[url]?.retryAfter else { return false }
        return now < retryAfter
    }

    public func startFolderSizeStream(for slot: PaneSlot? = nil, forceRefresh: Bool = false) {
        let targetSlot = slot ?? activeSlot
        guard forceRefresh || settings.calculateFolderSizesAutomatically else { return }
        guard layout.visibleSlots.contains(targetSlot) else { return }

        folderSizeTasks.removeValue(forKey: targetSlot)?.task.cancel()
        cancelSilentFolderSizeRefreshes(in: targetSlot)
        folderSizeFlushTasks[targetSlot]?.cancel()
        folderSizeFlushTasks.removeValue(forKey: targetSlot)
        pendingFolderSizesBySlot.removeValue(forKey: targetSlot)
        preCachedReadySizesBySlot.removeValue(forKey: targetSlot)

        guard let state = paneStates[targetSlot] else { return }
        let directoryURL = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        let expectedSessionGen = directorySessionGenerationBySlot[targetSlot] ?? 0
        let now = ContinuousClock.now

        // Exclude symlinks (`!isSymlink`) from recursive sizing; in automatic mode also skip
        // `~/Library/CloudStorage` root and folders currently under failure backoff.
        let folderURLs = state.displayedItems
            .filter { item in
                guard item.isDirectory && !item.isPackage && !item.isSymlink else { return false }
                let stdURL = item.url.standardizedFileURL
                if !forceRefresh {
                    if Self.isAutomaticSizingExcluded(folderURL: stdURL) {
                        return false
                    }
                    if isInFailureBackoff(for: stdURL, now: now) {
                        return false
                    }
                }
                return true
            }
            .map { $0.url.standardizedFileURL }
        guard !folderURLs.isEmpty else { return }

        if forceRefresh {
            for url in folderURLs {
                clearFolderRefreshBackoff(for: url)
            }
        }

        let streamToken = UUID()
        let maxHint = state.maxSiblingLogicalBytes
        let excludedDirs = settings.effectiveFolderSizeExcludedDirectories
        let folderSizesRef = services.folderSizes

        let streamTask = Task { [weak self] in
            defer {
                if let self, self.folderSizeTasks[targetSlot]?.token == streamToken {
                    self.folderSizeTasks.removeValue(forKey: targetSlot)
                    self.preCachedReadySizesBySlot.removeValue(forKey: targetSlot)
                }
            }
            await folderSizesRef.setExcludedDirectories(excludedDirs)
            guard !Task.isCancelled else { return }
            if forceRefresh {
                for url in folderURLs {
                    guard !Task.isCancelled else { return }
                    await folderSizesRef.invalidate(at: url)
                }
            } else {
                // Snapshot already-cached `.ready` entries so cache hits do not reset watcher cooldowns.
                var preCached: [URL: FolderSizeState] = [:]
                for url in folderURLs {
                    guard !Task.isCancelled else { return }
                    let cached = await folderSizesRef.cachedSize(for: url)
                    if cached.isReady {
                        preCached[url] = cached
                    }
                }
                guard let self, !Task.isCancelled else { return }
                guard self.folderSizeTasks[targetSlot]?.token == streamToken,
                      self.directorySessionGenerationBySlot[targetSlot] == expectedSessionGen,
                      self.activeTab(for: targetSlot).directoryURL.standardizedFileURL == directoryURL else {
                    return
                }
                self.preCachedReadySizesBySlot[targetSlot] = preCached
            }

            let stream = folderSizesRef.streamFolderSizes(
                for: folderURLs,
                maxSiblingHint: maxHint
            )
            for await (folderURL, sizeState) in stream {
                guard let self, !Task.isCancelled else { break }
                guard self.folderSizeTasks[targetSlot]?.token == streamToken,
                      self.directorySessionGenerationBySlot[targetSlot] == expectedSessionGen,
                      self.activeTab(for: targetSlot).directoryURL.standardizedFileURL == directoryURL else {
                    break
                }
                self.enqueueFolderSizeUpdate(
                    url: folderURL.standardizedFileURL,
                    sizeState: sizeState,
                    in: targetSlot,
                    directoryURL: directoryURL,
                    expectedSessionGeneration: expectedSessionGen
                )
            }
            if let self, !Task.isCancelled,
               self.folderSizeTasks[targetSlot]?.token == streamToken,
               self.directorySessionGenerationBySlot[targetSlot] == expectedSessionGen,
               self.activeTab(for: targetSlot).directoryURL.standardizedFileURL == directoryURL {
                self.flushPendingFolderSizeUpdates(in: targetSlot)
                self.preCachedReadySizesBySlot.removeValue(forKey: targetSlot)
            }
        }
        folderSizeTasks[targetSlot] = FolderSizeStreamEntry(
            token: streamToken,
            isManual: forceRefresh,
            task: streamTask
        )
    }

    private func enqueueFolderSizeUpdate(
        url: URL,
        sizeState: FolderSizeState,
        in slot: PaneSlot,
        directoryURL: URL,
        expectedSessionGeneration: UInt64
    ) {
        pendingFolderSizesBySlot[slot, default: [:]][url.standardizedFileURL] = sizeState
        guard folderSizeFlushTasks[slot] == nil else { return }

        folderSizeFlushTasks[slot] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(32))
            guard let self, !Task.isCancelled else { return }
            self.folderSizeFlushTasks[slot] = nil
            guard self.directorySessionGenerationBySlot[slot] == expectedSessionGeneration,
                  self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
                self.pendingFolderSizesBySlot.removeValue(forKey: slot)
                return
            }
            self.flushPendingFolderSizeUpdates(in: slot)
        }
    }

    private static func sameReadyPayload(_ lhs: FolderSizeState?, _ rhs: FolderSizeState) -> Bool {
        guard case .ready(let l1, let a1, let f1, let d1, _) = lhs,
              case .ready(let l2, let a2, let f2, let d2, _) = rhs else {
            return false
        }
        return l1 == l2 && a1 == a2 && f1 == f2 && d1 == d2
    }

    private func flushPendingFolderSizeUpdates(in slot: PaneSlot) {
        folderSizeFlushTasks[slot]?.cancel()
        folderSizeFlushTasks[slot] = nil
        guard let buffered = pendingFolderSizesBySlot.removeValue(forKey: slot),
              !buffered.isEmpty,
              var state = paneStates[slot] else {
            return
        }

        let directoryURL = activeTab(for: slot).directoryURL.standardizedFileURL
        var dirtyCompletedURLs: Set<URL> = []

        for (rawURL, sz) in buffered {
            let url = rawURL.standardizedFileURL
            let previousState = state.folderSizes[url]

            if case .calculating(let incomingBytes, let incomingFiles) = sz,
               case .calculating(let existingBytes, let existingFiles) = previousState,
               incomingBytes < existingBytes {
                state.folderSizes[url] = .calculating(
                    partialBytes: existingBytes,
                    fileCount: max(existingFiles, incomingFiles)
                )
            } else {
                state.folderSizes[url] = sz
            }

            if case .ready(_, _, let fileCount, let dirCount, _) = sz {
                // Do NOT reset cooldown on sibling proportion updates or pre-existing LRU cache hits.
                let isProportionOnlyUpdate = Self.sameReadyPayload(previousState, sz)
                let preCachedState = preCachedReadySizesBySlot[slot]?.removeValue(forKey: url)
                let isPreCachedHit = Self.sameReadyPayload(preCachedState, sz)

                if !isProportionOnlyUpdate && !isPreCachedHit {
                    recordFolderSizeSuccess(for: url, fileCount: fileCount, directoryCount: dirCount)
                    if folderSizeRefreshStates[url]?.isDirty == true {
                        dirtyCompletedURLs.insert(url)
                    }
                } else if isPreCachedHit {
                    // Record item counts for accurate cooldown tiering without fabricating a fresh completion timestamp.
                    updateFolderRefreshState(for: url) { refresh in
                        refresh.lastKnownFileCount = fileCount
                        refresh.lastKnownDirectoryCount = dirCount
                    }
                    // If a watcher event marked this folder dirty before reload, ensure its trailing refresh stays armed!
                    if folderSizeRefreshStates[url]?.isDirty == true {
                        dirtyCompletedURLs.insert(url)
                    }
                }
            } else if case .failed = sz {
                if case .failed = previousState {
                    // Already recorded failure for this state.
                } else {
                    recordFolderSizeFailure(for: url)
                }
            }
        }

        // Update item `.size` in-place and recompute `maxSiblingLogicalBytes` without full resort
        // unless the active sort field is `.size`!
        var maxBytes: Int64 = 0
        for idx in state.displayedItems.indices {
            if state.displayedItems[idx].isDirectory && !state.displayedItems[idx].isSymlink,
               let known = state.folderSizes[state.displayedItems[idx].url.standardizedFileURL]?.logicalBytes {
                state.displayedItems[idx].size = known
            }
            if state.displayedItems[idx].size > maxBytes {
                maxBytes = state.displayedItems[idx].size
            }
        }

        var normalizedSizes: [URL: FolderSizeState] = [:]
        normalizedSizes.reserveCapacity(state.folderSizes.count)
        for (url, sz) in state.folderSizes {
            normalizedSizes[url] = sz.withMaxSibling(
                maxBytes,
                logarithmic: settings.logarithmicFolderSizeBars
            )
        }
        state.folderSizes = normalizedSizes
        state.maxSiblingLogicalBytes = maxBytes

        let tab = activeTab(for: slot)
        if tab.sortDescriptor.field == .size {
            var effectiveSort = tab.sortDescriptor
            effectiveSort.foldersFirst = settings.foldersAlwaysOnTop
            effectiveSort.naturalNumeric = settings.naturalNumericSorting
            effectiveSort.treatPackagesAsFiles = settings.treatPackagesAsFiles
            state.displayedItems = effectiveSort.sorted(
                state.displayedItems,
                folderSizes: state.folderSizes
            )
        }

        paneStates[slot] = state

        if settings.calculateFolderSizesAutomatically && !dirtyCompletedURLs.isEmpty {
            scheduleSilentWatcherFolderSizeRefreshes(
                for: dirtyCompletedURLs,
                in: slot,
                directoryURL: directoryURL
            )
        }
    }

    public func calculateAllFolderSizesNow() {
        startFolderSizeStream(for: activeSlot, forceRefresh: true)
        showTransientStatus(
            L10n.tr(settings.language, zh: "正在计算当前所有文件夹大小…", en: "Calculating folder sizes…")
        )
    }

    // MARK: - Language Switching & Excluded Scan Directories Helpers

    private func syncExcludedDirectoriesToEngine(recalculateVisiblePanes: Bool) {
        excludedDirectoriesSyncTask?.cancel()
        let effectiveExcluded = settings.effectiveFolderSizeExcludedDirectories
        let folderSizesRef = services.folderSizes

        if recalculateVisiblePanes {
            folderSizeRefreshStates.removeAll()
            for slot in PaneSlot.allCases {
                directorySessionGenerationBySlot[slot] = (directorySessionGenerationBySlot[slot] ?? 0) &+ 1
                folderSizeTasks.removeValue(forKey: slot)?.task.cancel()
                preCachedReadySizesBySlot.removeValue(forKey: slot)
                cancelSilentFolderSizeRefreshes(in: slot)
                folderSizeFlushTasks[slot]?.cancel()
                folderSizeFlushTasks.removeValue(forKey: slot)
                pendingFolderSizesBySlot.removeValue(forKey: slot)
                if var state = paneStates[slot] {
                    state.folderSizes = [:]
                    state.maxSiblingLogicalBytes = 0
                    for idx in state.rawItems.indices where state.rawItems[idx].isDirectory && !state.rawItems[idx].isSymlink {
                        state.rawItems[idx].size = 0
                    }
                    paneStates[slot] = state
                }
            }
            recomputeAllVisiblePanes()
        }

        excludedDirectoriesSyncTask = Task { [weak self] in
            await folderSizesRef.setExcludedDirectories(effectiveExcluded)
            guard let self, !Task.isCancelled else { return }
            if recalculateVisiblePanes && self.settings.calculateFolderSizesAutomatically {
                for slot in self.layout.visibleSlots {
                    self.startFolderSizeStream(for: slot, forceRefresh: false)
                }
            }
        }
    }

    public func toggleLanguage() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            settings.language = settings.language.toggled
        }
        showTransientStatus(
            L10n.tr(settings.language, zh: "已切换为简体中文", en: "Switched to English")
        )
    }

    public func setLanguage(_ language: AppLanguage) {
        guard settings.language != language else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            settings.language = language
        }
        showTransientStatus(
            L10n.tr(settings.language, zh: "已切换为简体中文", en: "Switched to English")
        )
    }

    private static func normalizeExcludedDirectoryToken(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2 {
            if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
                s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        s = s
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    public func addExcludedDirectoryNames(_ rawInput: String) {
        let separators = CharacterSet(charactersIn: ",;、\n\r")
        let candidates = rawInput.components(separatedBy: separators)
        var seen = Set<String>()
        var updated: [String] = []
        var added: [String] = []

        for existing in settings.excludedDirectoryNames {
            let cleaned = Self.normalizeExcludedDirectoryToken(existing)
            if !cleaned.isEmpty, cleaned != ".", cleaned != "..", seen.insert(cleaned).inserted {
                updated.append(cleaned)
            }
        }

        for part in candidates {
            let cleaned = Self.normalizeExcludedDirectoryToken(part)
            guard !cleaned.isEmpty,
                  cleaned != ".",
                  cleaned != "..",
                  seen.insert(cleaned).inserted else {
                continue
            }
            updated.append(cleaned)
            added.append(cleaned)
        }

        guard updated != settings.excludedDirectoryNames else { return }
        settings.excludedDirectoryNames = updated
        if !added.isEmpty {
            let joined = added.joined(separator: ", ")
            showTransientStatus(
                L10n.tr(language, zh: "已添加排除扫描目录: \(joined)", en: "Added excluded directory: \(joined)")
            )
        }
    }

    public func addExcludedDirectory(_ rawName: String) {
        addExcludedDirectoryNames(rawName)
    }

    public func removeExcludedDirectoryName(_ name: String) {
        let normalizedTarget = Self.normalizeExcludedDirectoryToken(name)
        let beforeCount = settings.excludedDirectoryNames.count
        settings.excludedDirectoryNames.removeAll { entry in
            if entry == name { return true }
            let trimmed = Self.normalizeExcludedDirectoryToken(entry)
            return !normalizedTarget.isEmpty && trimmed == normalizedTarget
        }
        if settings.excludedDirectoryNames.count < beforeCount {
            let label = normalizedTarget.isEmpty ? name : normalizedTarget
            showTransientStatus(
                L10n.tr(language, zh: "已移除排除目录: \(label)", en: "Removed excluded directory: \(label)")
            )
        }
    }

    public func removeExcludedDirectory(_ name: String) {
        removeExcludedDirectoryName(name)
    }

    public func resetExcludedDirectoriesToDefaults() {
        settings.excludedDirectoryNames = AppSettings.defaultExcludedDirectoryNames
        showTransientStatus(
            L10n.tr(
                settings.language,
                zh: "已恢复默认排除目录列表（\(AppSettings.defaultExcludedDirectoryNames.count) 项）",
                en: "Reset excluded directories to defaults (\(AppSettings.defaultExcludedDirectoryNames.count))"
            )
        )
    }

    public func toggleSkipExcludedInCurrentSearch() {
        includeExcludedDirectoriesInCurrentSearch.toggle()
        triggerLiveSearch()
    }

    // MARK: - FSEvents Live Watcher with Quiet Window (120ms) + Max-Wait Ceiling (1s)

    private func ensureDirectoryWatcher(for directoryURL: URL, in slot: PaneSlot) {
        guard layout.visibleSlots.contains(slot) else { return }
        let standardized = directoryURL.standardizedFileURL
        if watchedDirectoryBySlot[slot] == standardized, watchTasks[slot] != nil {
            return
        }
        watchTasks.removeValue(forKey: slot)?.cancel()
        watchDebounceTasks.removeValue(forKey: slot)?.cancel()
        watchMaxWaitTasks.removeValue(forKey: slot)?.cancel()
        pendingWatchBatchBySlot.removeValue(forKey: slot)

        if let previous = watchedDirectoryBySlot[slot], previous != standardized {
            let stillWatchedElsewhere = watchedDirectoryBySlot.contains { otherSlot, otherDir in
                otherSlot != slot && otherDir == previous && watchTasks[otherSlot] != nil
            }
            if !stillWatchedElsewhere {
                let watcherRef = services.watcher
                Task {
                    await watcherRef.stopWatching(directory: previous)
                }
            }
        }
        watchedDirectoryBySlot[slot] = standardized

        let watcherRef = services.watcher
        watchTasks[slot] = Task { [weak self] in
            let stream = watcherRef.watch(directory: standardized)
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                self.scheduleDebouncedAutoReload(for: slot, directoryURL: standardized, event: event)
            }
        }
    }

    private func scheduleDebouncedAutoReload(
        for slot: PaneSlot,
        directoryURL: URL,
        event: DirectoryChangeEvent
    ) {
        guard layout.visibleSlots.contains(slot),
              activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
            return
        }

        let now = ContinuousClock.now
        var batch = pendingWatchBatchBySlot[slot] ?? PendingWatchBatch(firstEventAt: now)
        let standardizedAffected = event.affectedURLs.map(\.standardizedFileURL)

        if event.flags.contains(.rootChanged) {
            batch.requiresRootRescan = true
            batch.requiresSubtreeSizeInvalidation = true
            batch.collapsedToFullInvalidation = true
            batch.affectedDirectChildPaths.removeAll()
        } else if event.flags.contains(.mustRescanSubdirectories) {
            batch.requiresSubtreeSizeInvalidation = true
            if standardizedAffected.isEmpty {
                batch.requiresRootRescan = true
                batch.collapsedToFullInvalidation = true
                batch.affectedDirectChildPaths.removeAll()
            } else {
                for affected in standardizedAffected {
                    if Self.isRootOrDirectChild(affected, of: directoryURL) {
                        batch.requiresRootRescan = true
                        if Self.normalizedPathKey(for: affected) == Self.normalizedPathKey(for: directoryURL) {
                            batch.collapsedToFullInvalidation = true
                            batch.affectedDirectChildPaths.removeAll()
                        }
                    }
                    if !batch.collapsedToFullInvalidation,
                       let childPath = Self.immediateChildPath(of: directoryURL, containing: affected) {
                        batch.affectedDirectChildPaths.insert(childPath)
                    }
                }
            }
        } else if standardizedAffected.isEmpty {
            batch.requiresRootRescan = true
        } else {
            for affected in standardizedAffected {
                if Self.isRootOrDirectChild(affected, of: directoryURL) {
                    batch.requiresRootRescan = true
                }
                if !batch.collapsedToFullInvalidation,
                   let childPath = Self.immediateChildPath(of: directoryURL, containing: affected) {
                    batch.affectedDirectChildPaths.insert(childPath)
                }
            }
        }

        if batch.affectedDirectChildPaths.count > Self.maxTrackedWatchChildPaths {
            batch.collapsedToFullInvalidation = true
            batch.requiresRootRescan = true
            batch.requiresSubtreeSizeInvalidation = true
            batch.affectedDirectChildPaths.removeAll()
        }

        pendingWatchBatchBySlot[slot] = batch

        // Quiet-window debounce timer (~120ms, resets on each incoming event).
        watchDebounceTasks[slot]?.cancel()
        watchDebounceTasks[slot] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.watchQuietWindowMs))
            guard let self, !Task.isCancelled else { return }
            await self.flushPendingWatchBatch(
                for: slot,
                directoryURL: directoryURL,
                triggeredByMaxWait: false
            )
        }

        // Max-wait ceiling timer (~1s, started once per batch and NEVER reset so continuous events cannot starve flushes).
        if watchMaxWaitTasks[slot] == nil {
            watchMaxWaitTasks[slot] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Self.watchMaxWaitMs))
                guard let self, !Task.isCancelled else { return }
                await self.flushPendingWatchBatch(
                    for: slot,
                    directoryURL: directoryURL,
                    triggeredByMaxWait: true
                )
            }
        }
    }

    private func flushPendingWatchBatch(
        for slot: PaneSlot,
        directoryURL: URL,
        triggeredByMaxWait: Bool
    ) async {
        // Never cancel the currently executing timer task; only cancel the peer timer.
        if triggeredByMaxWait {
            watchMaxWaitTasks.removeValue(forKey: slot)
            watchDebounceTasks.removeValue(forKey: slot)?.cancel()
        } else {
            watchDebounceTasks.removeValue(forKey: slot)
            watchMaxWaitTasks.removeValue(forKey: slot)?.cancel()
        }
        guard let consumed = pendingWatchBatchBySlot.removeValue(forKey: slot) else { return }
        guard layout.visibleSlots.contains(slot),
              activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
            return
        }

        let hasDirectListingChange = consumed.requiresRootRescan || consumed.collapsedToFullInvalidation
        let currentState = paneStates[slot]
        let displayedDirsByPath: [String: FileItem] = Dictionary(
            uniqueKeysWithValues: (currentState?.displayedItems ?? [])
                .filter { $0.isDirectory && !$0.isPackage && !$0.isSymlink }
                .map { (Self.normalizedPathKey(for: $0.url), $0) }
        )
        let excludedDirs = settings.effectiveFolderSizeExcludedDirectories

        var affectedVisibleChildDirs: Set<URL> = []
        if consumed.collapsedToFullInvalidation {
            for item in displayedDirsByPath.values where !AppSettings.isExcludedDirectoryName(item.name, in: excludedDirs) {
                affectedVisibleChildDirs.insert(item.url.standardizedFileURL)
            }
        } else {
            for childPath in consumed.affectedDirectChildPaths {
                if let item = displayedDirsByPath[childPath],
                   !AppSettings.isExcludedDirectoryName(item.name, in: excludedDirs) {
                    affectedVisibleChildDirs.insert(item.url.standardizedFileURL)
                }
            }
        }

        let isFullSubtreeInvalidation = consumed.requiresSubtreeSizeInvalidation
            && (consumed.collapsedToFullInvalidation || consumed.affectedDirectChildPaths.isEmpty)
        let hasScopedSubtreeInvalidation = consumed.requiresSubtreeSizeInvalidation
            && !isFullSubtreeInvalidation
            && !affectedVisibleChildDirs.isEmpty

        let shouldRefreshGit = settings.showGitStatusBadges
            && (hasDirectListingChange || currentState?.gitStatus != nil)

        // Ignore pure deep-descendant background noise inside hidden or excluded subtrees
        // (for example `/private/var/log/...` while viewing `/`).
        if !hasDirectListingChange
            && !isFullSubtreeInvalidation
            && !hasScopedSubtreeInvalidation
            && affectedVisibleChildDirs.isEmpty
            && !shouldRefreshGit {
            return
        }

        // P1-11: On `mustRescanSubdirectories` / dropped events / collapsed bursts, invalidate
        // affected subtree folder sizes in Engine and clear stale cached sizes in pane state.
        var invalidatedAllSubtreeSizes = false
        if isFullSubtreeInvalidation {
            let folderSizesRef = services.folderSizes
            await folderSizesRef.invalidate(at: directoryURL)
            for item in displayedDirsByPath.values {
                let childURL = item.url.standardizedFileURL
                await folderSizesRef.invalidate(at: childURL)
            }
            guard layout.visibleSlots.contains(slot),
                  activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
                return
            }
            if var state = paneStates[slot] {
                state.folderSizes.removeAll()
                state.maxSiblingLogicalBytes = 0
                for idx in state.rawItems.indices where state.rawItems[idx].isDirectory && !state.rawItems[idx].isSymlink {
                    state.rawItems[idx].size = 0
                }
                paneStates[slot] = state
                recomputeDisplayedItems(in: slot)
            }
            invalidatedAllSubtreeSizes = true
        } else if hasScopedSubtreeInvalidation {
            let folderSizesRef = services.folderSizes
            for childURL in affectedVisibleChildDirs {
                await folderSizesRef.invalidate(at: childURL)
            }
            guard layout.visibleSlots.contains(slot),
                  activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
                return
            }
            if var state = paneStates[slot] {
                for childURL in affectedVisibleChildDirs {
                    state.folderSizes.removeValue(forKey: childURL)
                }
                for idx in state.rawItems.indices
                where state.rawItems[idx].isDirectory
                    && !state.rawItems[idx].isSymlink
                    && affectedVisibleChildDirs.contains(state.rawItems[idx].url.standardizedFileURL) {
                    state.rawItems[idx].size = 0
                }
                paneStates[slot] = state
                recomputeDisplayedItems(in: slot)
            }
        }

        if shouldRefreshGit {
            await services.gitStatus.invalidate(for: directoryURL)
            guard layout.visibleSlots.contains(slot),
                  activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
                return
            }
        }

        if hasDirectListingChange {
            refreshDirectoryListingFromWatcher(
                in: slot,
                expectedDirectoryURL: directoryURL,
                refreshGit: shouldRefreshGit,
                restartFolderSizeStream: invalidatedAllSubtreeSizes
            )
        } else {
            if shouldRefreshGit {
                let expectedGen = scanGenerationBySlot[slot] ?? 0
                startGitStatusEnrichment(
                    for: directoryURL,
                    in: slot,
                    expectedGeneration: expectedGen
                )
            }
            if invalidatedAllSubtreeSizes && settings.calculateFolderSizesAutomatically {
                startFolderSizeStream(for: slot, forceRefresh: false)
            }
        }

        if settings.calculateFolderSizesAutomatically && !invalidatedAllSubtreeSizes && !affectedVisibleChildDirs.isEmpty {
            scheduleSilentWatcherFolderSizeRefreshes(
                for: affectedVisibleChildDirs,
                in: slot,
                directoryURL: directoryURL
            )
        }
    }

    private func refreshDirectoryListingFromWatcher(
        in slot: PaneSlot,
        expectedDirectoryURL directoryURL: URL,
        refreshGit: Bool,
        restartFolderSizeStream: Bool = false
    ) {
        // P1-12: Unify scan generation counter between normal scans and watcher scans so an
        // older normal scan can never overwrite a newer watcher snapshot.
        scanTasks.removeValue(forKey: slot)?.cancel()
        watcherScanTasks.removeValue(forKey: slot)?.cancel()

        let expectedTabID = activeTab(for: slot).id
        let nextGen = (scanGenerationBySlot[slot] ?? 0) &+ 1
        scanGenerationBySlot[slot] = nextGen
        if restartFolderSizeStream {
            directorySessionGenerationBySlot[slot] = (directorySessionGenerationBySlot[slot] ?? 0) &+ 1
            folderSizeTasks.removeValue(forKey: slot)?.task.cancel()
            preCachedReadySizesBySlot.removeValue(forKey: slot)
            cancelSilentFolderSizeRefreshes(in: slot)
            folderSizeFlushTasks.removeValue(forKey: slot)?.cancel()
            pendingFolderSizesBySlot.removeValue(forKey: slot)
        }
        let scannerRef = services.scanner

        watcherScanTasks[slot] = Task { [weak self] in
            do {
                let snapshot = try await scannerRef.scanDirectory(
                    at: directoryURL,
                    includeHidden: true
                )
                guard let self, !Task.isCancelled else { return }
                guard self.scanGenerationBySlot[slot] == nextGen else { return }
                let activeNow = self.activeTab(for: slot)
                guard activeNow.id == expectedTabID,
                      activeNow.directoryURL.standardizedFileURL == directoryURL else { return }

                var state = self.paneStates[slot] ?? PaneRuntimeState()
                let previousURLs = Set(state.rawItems.map(\.url))
                state.rawItems = snapshot.items
                state.scanDurationMicroseconds = snapshot.scanDurationMicroseconds
                state.isLoading = false
                state.errorMessage = nil

                let currentURLs = Set(snapshot.items.map(\.url))
                if restartFolderSizeStream {
                    state.folderSizes = [:]
                    state.maxSiblingLogicalBytes = 0
                } else {
                    state.folderSizes = state.folderSizes.filter { currentURLs.contains($0.key) }
                }
                if let renameURL = state.inlineRenameTargetURL, !currentURLs.contains(renameURL) {
                    state.inlineRenameTargetURL = nil
                }

                self.paneStates[slot] = state
                self.recomputeDisplayedItems(in: slot)

                // Preserve pending reveal targets if this watcher scan superseded an in-flight initial scan.
                let revealKey = PendingRevealKey(
                    slot: slot,
                    tabID: expectedTabID,
                    directoryURL: directoryURL
                )
                if let pending = self.pendingRevealTable[revealKey], !pending.isEmpty {
                    let visibleURLs = Set(self.paneStates[slot]?.displayedItems.map(\.url) ?? [])
                    let valid = pending.intersection(visibleURLs)
                    if !valid.isEmpty {
                        self.pendingRevealTable.removeValue(forKey: revealKey)
                        let target = valid.first
                        self.mutateActiveTab(in: slot) { t in
                            t.selectedURLs = valid
                            t.focusedURL = target
                        }
                        self.paneStates[slot]?.scrollToURL = target
                        if slot == self.activeSlot {
                            QuickLookPanelBridge.shared.updateSelection(Array(valid))
                        }
                    }
                }

                if refreshGit {
                    self.startGitStatusEnrichment(
                        for: directoryURL,
                        in: slot,
                        expectedGeneration: nextGen
                    )
                }

                if self.settings.calculateFolderSizesAutomatically {
                    if restartFolderSizeStream {
                        self.startFolderSizeStream(for: slot, forceRefresh: false)
                    } else {
                        let excludedDirs = self.settings.effectiveFolderSizeExcludedDirectories
                        let newlyAddedFolderURLs = Set(
                            (self.paneStates[slot]?.displayedItems ?? [])
                                .filter { item in
                                    item.isDirectory
                                        && !item.isPackage
                                        && !item.isSymlink
                                        && !Self.isAutomaticSizingExcluded(folderURL: item.url)
                                        && !AppSettings.isExcludedDirectoryName(item.name, in: excludedDirs)
                                        && (!previousURLs.contains(item.url) || self.paneStates[slot]?.folderSizes[item.url.standardizedFileURL] == nil)
                                }
                                .map { $0.url.standardizedFileURL }
                        )
                        if !newlyAddedFolderURLs.isEmpty {
                            self.scheduleSilentWatcherFolderSizeRefreshes(
                                for: newlyAddedFolderURLs,
                                in: slot,
                                directoryURL: directoryURL
                            )
                        }
                    }
                }
            } catch {
                // Keep current listing intact on transient watcher rescan error.
            }
        }
    }

    private func scheduleSilentWatcherFolderSizeRefreshes(
        for folderURLs: Set<URL>,
        in slot: PaneSlot,
        directoryURL: URL
    ) {
        guard settings.calculateFolderSizesAutomatically,
              layout.visibleSlots.contains(slot),
              activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
            return
        }

        let expectedSessionGen = directorySessionGenerationBySlot[slot] ?? 0
        let folderSizesRef = services.folderSizes
        let now = ContinuousClock.now
        let isAppInBackground = (NSApp != nil && NSApp?.isActive == false)

        for rawURL in folderURLs {
            let folderURL = rawURL.standardizedFileURL

            // P2-01: Skip `~/Library/CloudStorage` root from automatic background sizing.
            if Self.isAutomaticSizingExcluded(folderURL: folderURL) {
                continue
            }

            let currentSizeState = paneStates[slot]?.folderSizes[folderURL]

            // Never cancel or restart an already in-flight walk; mark `isDirty = true` so the
            // final change is guaranteed to be recalculated after the in-flight scan finishes!
            if (currentSizeState?.isCalculating == true)
                || silentFolderSizeRefreshTasksBySlot[slot]?[folderURL] != nil {
                updateFolderRefreshState(for: folderURL) { $0.isDirty = true }
                continue
            }

            var refreshState = folderSizeRefreshStates[folderURL]
            if case .failed = currentSizeState, refreshState?.retryAfter == nil {
                recordFolderSizeFailure(for: folderURL)
                refreshState = folderSizeRefreshStates[folderURL]
            }

            // P1-03: Check exponential/long failure backoff first across all automatic refreshes.
            if let retryAfter = refreshState?.retryAfter, now < retryAfter {
                updateFolderRefreshState(for: folderURL) { $0.isDirty = true }
                scheduleTrailingFolderSizeRefresh(
                    for: folderURL,
                    at: retryAfter,
                    in: slot,
                    directoryURL: directoryURL,
                    expectedSessionGeneration: expectedSessionGen
                )
                continue
            }

            // P1-02: Compute tier cooldown (5s/30s/120s/300s) + background throttling; if still inside
            // cooldown, record `isDirty = true` and schedule a single trailing timer for expiry!
            let fileCount: Int
            let dirCount: Int
            if case .ready(_, _, let fc, let dc, _) = currentSizeState {
                fileCount = fc
                dirCount = dc
            } else if let refreshState {
                fileCount = refreshState.lastKnownFileCount
                dirCount = refreshState.lastKnownDirectoryCount
            } else {
                fileCount = 0
                dirCount = 0
            }

            if let completedAt = refreshState?.lastScanCompletedAt {
                let baseCooldown = Self.watcherFolderSizeCooldownSeconds(
                    fileCount: fileCount,
                    directoryCount: dirCount
                )
                let effectiveCooldown = isAppInBackground ? max(baseCooldown * 4.0, 60.0) : baseCooldown
                let cooldownDeadline = completedAt.advanced(by: .seconds(effectiveCooldown))
                if now < cooldownDeadline {
                    updateFolderRefreshState(for: folderURL) { $0.isDirty = true }
                    scheduleTrailingFolderSizeRefresh(
                        for: folderURL,
                        at: cooldownDeadline,
                        in: slot,
                        directoryURL: directoryURL,
                        expectedSessionGeneration: expectedSessionGen
                    )
                    continue
                }
            }

            // Ready to launch silent refresh: clear `isDirty` BEFORE starting so any event arriving
            // mid-scan sets `isDirty = true` again and triggers a trailing refresh upon completion.
            trailingFolderSizeRefreshTasksBySlot[slot]?.removeValue(forKey: folderURL)?.task.cancel()
            updateFolderRefreshState(for: folderURL) { $0.isDirty = false }

            let shouldForceRefresh = (currentSizeState?.isReady == true)
                || (refreshState?.lastScanCompletedAt != nil)
            let token = UUID()

            let task = Task { [weak self] in
                defer {
                    if let self,
                       self.silentFolderSizeRefreshTasksBySlot[slot]?[folderURL]?.token == token {
                        self.silentFolderSizeRefreshTasksBySlot[slot]?.removeValue(forKey: folderURL)
                    }
                }
                let info: FolderSizeInfo
                do {
                    info = try await folderSizesRef.calculateFolderSize(
                        at: folderURL,
                        forceRefresh: shouldForceRefresh
                    )
                } catch {
                    guard let self,
                          !Task.isCancelled,
                          !(error is CancellationError),
                          (error as? FinderPlusError) != .operationCancelled,
                          self.silentFolderSizeRefreshTasksBySlot[slot]?[folderURL]?.token == token,
                          self.directorySessionGenerationBySlot[slot] == expectedSessionGen,
                          self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
                        return
                    }
                    self.recordFolderSizeFailure(for: folderURL)
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      self.silentFolderSizeRefreshTasksBySlot[slot]?[folderURL]?.token == token,
                      self.directorySessionGenerationBySlot[slot] == expectedSessionGen,
                      self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else {
                    return
                }
                guard !info.isSkipped else { return }
                self.recordFolderSizeSuccess(
                    for: folderURL,
                    fileCount: info.fileCount,
                    directoryCount: info.directoryCount
                )
                let maxHint = self.paneStates[slot]?.maxSiblingLogicalBytes ?? 0
                let readyState = FolderSizeState.ready(
                    from: info,
                    maxSiblingBytes: max(maxHint, info.logicalBytes)
                )
                self.enqueueFolderSizeUpdate(
                    url: folderURL,
                    sizeState: readyState,
                    in: slot,
                    directoryURL: directoryURL,
                    expectedSessionGeneration: expectedSessionGen
                )

                // If another watcher event arrived while this scan was in-flight, schedule a trailing refresh!
                if self.folderSizeRefreshStates[folderURL]?.isDirty == true,
                   self.settings.calculateFolderSizesAutomatically {
                    let nextBase = Self.watcherFolderSizeCooldownSeconds(
                        fileCount: info.fileCount,
                        directoryCount: info.directoryCount
                    )
                    let bg = (NSApp != nil && NSApp?.isActive == false)
                    let nextCooldown = bg ? max(nextBase * 4.0, 60.0) : nextBase
                    let nextDeadline = ContinuousClock.now.advanced(by: .seconds(nextCooldown))
                    self.scheduleTrailingFolderSizeRefresh(
                        for: folderURL,
                        at: nextDeadline,
                        in: slot,
                        directoryURL: directoryURL,
                        expectedSessionGeneration: expectedSessionGen
                    )
                }
            }
            silentFolderSizeRefreshTasksBySlot[slot, default: [:]][folderURL] = SilentFolderRefreshEntry(
                token: token,
                expectedGeneration: expectedSessionGen,
                directoryURL: directoryURL,
                task: task
            )
        }
    }

    private func scheduleTrailingFolderSizeRefresh(
        for folderURL: URL,
        at fireAt: ContinuousClock.Instant,
        in slot: PaneSlot,
        directoryURL: URL,
        expectedSessionGeneration: UInt64
    ) {
        // Keep a single trailing timer per `(slot, folderURL)`; replace only if deadline moved earlier
        // (e.g., app returned to foreground) or generation/directory changed.
        if let existing = trailingFolderSizeRefreshTasksBySlot[slot]?[folderURL],
           existing.expectedGeneration == expectedSessionGeneration,
           existing.directoryURL == directoryURL,
           existing.fireAt <= fireAt {
            return
        }
        trailingFolderSizeRefreshTasksBySlot[slot]?.removeValue(forKey: folderURL)?.task.cancel()

        let token = UUID()
        let task = Task { [weak self] in
            let remaining = ContinuousClock.now.duration(to: fireAt)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            guard let self, !Task.isCancelled else { return }
            guard self.trailingFolderSizeRefreshTasksBySlot[slot]?[folderURL]?.token == token else { return }
            self.trailingFolderSizeRefreshTasksBySlot[slot]?.removeValue(forKey: folderURL)
            guard self.settings.calculateFolderSizesAutomatically,
                  self.layout.visibleSlots.contains(slot),
                  self.directorySessionGenerationBySlot[slot] == expectedSessionGeneration,
                  self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL,
                  self.folderSizeRefreshStates[folderURL]?.isDirty == true else {
                return
            }
            self.scheduleSilentWatcherFolderSizeRefreshes(
                for: [folderURL],
                in: slot,
                directoryURL: directoryURL
            )
        }
        trailingFolderSizeRefreshTasksBySlot[slot, default: [:]][folderURL] = TrailingFolderRefreshEntry(
            token: token,
            fireAt: fireAt,
            expectedGeneration: expectedSessionGeneration,
            directoryURL: directoryURL,
            task: task
        )
    }

    private func cancelSilentFolderSizeRefreshes(in slot: PaneSlot) {
        if let entries = silentFolderSizeRefreshTasksBySlot.removeValue(forKey: slot) {
            for entry in entries.values {
                entry.task.cancel()
            }
        }
        if let trailing = trailingFolderSizeRefreshTasksBySlot.removeValue(forKey: slot) {
            for entry in trailing.values {
                entry.task.cancel()
            }
        }
    }

    private static func isRootOrDirectChild(_ candidate: URL, of directory: URL) -> Bool {
        let dirPath = directory.standardizedFileURL.path
        let candPath = candidate.standardizedFileURL.path
        if candPath == dirPath { return true }
        let prefix = dirPath.hasSuffix("/") ? dirPath : (dirPath + "/")
        guard candPath.hasPrefix(prefix) else { return false }
        let rel = candPath.dropFirst(prefix.count)
        return !rel.isEmpty && !rel.contains("/")
    }

    private static func immediateChildPath(of directory: URL, containing candidate: URL) -> String? {
        let dirPath = directory.standardizedFileURL.path
        let candPath = candidate.standardizedFileURL.path
        let prefix = dirPath.hasSuffix("/") ? dirPath : (dirPath + "/")
        guard candPath.hasPrefix(prefix) else { return nil }
        let rel = candPath.dropFirst(prefix.count)
        guard !rel.isEmpty else { return nil }
        if let slashIdx = rel.firstIndex(of: "/") {
            let firstComponent = String(rel[..<slashIdx])
            return prefix + firstComponent
        }
        return candPath
    }

    private static func watcherFolderSizeCooldownSeconds(fileCount: Int, directoryCount: Int) -> TimeInterval {
        if fileCount < 1_000 && directoryCount < 200 {
            return 5.0
        } else if fileCount < 10_000 {
            return 30.0
        } else if fileCount < 50_000 {
            return 120.0
        } else {
            return 300.0
        }
    }

    // MARK: - View Mode, Sorting, Columns & Zero-`.DS_Store` Persistence

    public func setViewMode(_ mode: ViewMode, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            mutateActiveTab(in: targetSlot) { tab in
                tab.viewMode = mode
            }
        }
        saveDirectoryViewSettings(for: targetSlot)
    }

    public func setSortDescriptor(_ descriptor: FileSortDescriptor, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        mutateActiveTab(in: targetSlot) { tab in
            tab.sortDescriptor = descriptor
        }
        if descriptor.foldersFirst != settings.foldersAlwaysOnTop {
            settings.foldersAlwaysOnTop = descriptor.foldersFirst
        }
        recomputeDisplayedItems(in: targetSlot)
        saveDirectoryViewSettings(for: targetSlot)
    }

    public func setColumns(_ columns: [DetailColumnConfig], in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        paneStates[targetSlot]?.columns = columns
        saveDirectoryViewSettings(for: targetSlot)
    }

    public func setInlineFilter(_ text: String, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        mutateActiveTab(in: targetSlot) { tab in
            tab.inlineFilterText = text
        }
        if text.isEmpty {
            isEditingInlineFilter = false
        }
        recomputeDisplayedItems(in: targetSlot)
    }

    public func setTagFilter(_ tag: FinderTag?) {
        if activeTagFilter == tag {
            activeTagFilter = nil
        } else {
            activeTagFilter = tag
        }
        recomputeAllVisiblePanes()
    }

    public func updateSelection(selected: Set<URL>, focused: URL?, in slot: PaneSlot) {
        mutateActiveTab(in: slot) { tab in
            tab.selectedURLs = selected
            tab.focusedURL = focused
        }
        paneStates[slot]?.scrollToURL = nil
        if slot == activeSlot {
            QuickLookPanelBridge.shared.updateSelection(Array(selected))
        }
    }

    public func selectAllInActivePane() {
        let allURLs = Set(currentPaneState.displayedItems.map(\.url))
        let first = currentPaneState.displayedItems.first?.url
        updateSelection(selected: allURLs, focused: first, in: activeSlot)
    }

    private func syncGlobalSortFlags() {
        for slot in PaneSlot.allCases {
            guard var list = tabsBySlot[slot] else { continue }
            for idx in list.indices {
                list[idx].sortDescriptor.foldersFirst = settings.foldersAlwaysOnTop
                list[idx].sortDescriptor.naturalNumeric = settings.naturalNumericSorting
                list[idx].sortDescriptor.treatPackagesAsFiles = settings.treatPackagesAsFiles
            }
            tabsBySlot[slot] = list
        }
    }

    private func applyStoredColumns(for directoryURL: URL, in slot: PaneSlot) {
        if let saved = directoryViewStore[directoryURL.standardizedFileURL.path] {
            paneStates[slot]?.columns = saved.columns
        } else {
            paneStates[slot]?.columns = DetailColumnConfig.defaultColumns
        }
    }

    private func saveDirectoryViewSettings(for slot: PaneSlot) {
        let tab = activeTab(for: slot)
        let key = tab.directoryURL.standardizedFileURL.path
        let cols = paneStates[slot]?.columns ?? DetailColumnConfig.defaultColumns
        directoryViewStore[key] = DirectoryViewSettings(
            viewMode: tab.viewMode,
            sortDescriptor: tab.sortDescriptor,
            columns: cols
        )
        Self.saveJSON(directoryViewStore, to: FinderPlusPaths.directoryViewsFileURL)
    }

    private func persistSettings() {
        Self.saveJSON(settings, to: FinderPlusPaths.settingsFileURL)
    }

    // MARK: - Saved Workspaces & Custom Favorites Persistence

    public func saveCurrentWorkspace(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var snapshotTabs: [PaneSlot: [PaneTabModel]] = [:]
        for slot in PaneSlot.allCases {
            snapshotTabs[slot] = tabsBySlot[slot] ?? []
        }
        let workspace = SavedWorkspace(
            name: trimmed,
            layout: layout,
            activeSlot: activeSlot,
            tabsBySlot: snapshotTabs,
            syncBrowsingEnabled: syncBrowsingEnabled
        )
        savedWorkspaces.removeAll { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        savedWorkspaces.append(workspace)
        Self.saveJSON(savedWorkspaces, to: FinderPlusPaths.workspacesFileURL)
        showTransientStatus(
            L10n.tr(settings.language, zh: "已保存工作区「\(trimmed)」", en: "Saved workspace “\(trimmed)”")
        )
    }

    public func activateSavedWorkspace(_ workspace: SavedWorkspace) {
        let previousSlots = Set(layout.visibleSlots)
        let nextSlots = Set(workspace.layout.visibleSlots)
        let hiddenSlots = previousSlots.subtracting(nextSlots)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            layout = workspace.layout
            syncBrowsingEnabled = workspace.syncBrowsingEnabled
            for (slot, savedTabs) in workspace.tabsBySlot where !savedTabs.isEmpty {
                clearPaneItemsForDirectoryTransition(in: slot)
                tabsBySlot[slot] = savedTabs
                activeTabIndexBySlot[slot] = 0
            }
            activeSlot = workspace.layout.visibleSlots.contains(workspace.activeSlot)
                ? workspace.activeSlot
                : (workspace.layout.visibleSlots.first ?? .primary)
        }
        for slot in hiddenSlots {
            suspendPane(slot: slot)
        }
        for slot in layout.visibleSlots {
            suspendedSlots.remove(slot)
            applyStoredColumns(for: activeTab(for: slot).directoryURL, in: slot)
            reloadDirectory(in: slot, preserveSelection: true)
        }
        showTransientStatus(
            L10n.tr(settings.language, zh: "已加载工作区「\(workspace.name)」", en: "Loaded workspace “\(workspace.name)”")
        )
    }

    public func deleteSavedWorkspace(_ workspace: SavedWorkspace) {
        savedWorkspaces.removeAll { $0.id == workspace.id }
        Self.saveJSON(savedWorkspaces, to: FinderPlusPaths.workspacesFileURL)
    }

    public func pinFavoriteFolder(_ url: URL) {
        guard url.isFileURL else { return }
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir),
              isDir.boolValue else { return }

        let allDefaultPaths = Set(SidebarItem.defaultFavorites().compactMap { $0.url?.standardizedFileURL.path })
        let existingCustomPaths = Set(customFavorites.compactMap { $0.url?.standardizedFileURL.path })
        guard !allDefaultPaths.contains(standardized.path),
              !existingCustomPaths.contains(standardized.path) else {
            showTransientStatus(
                L10n.tr(
                    settings.language,
                    zh: "「\(standardized.lastPathComponent)」已在个人收藏中",
                    en: "“\(standardized.lastPathComponent)” is already in Favorites"
                )
            )
            return
        }

        let item = SidebarItem(
            id: "fav:custom:\(standardized.path)",
            title: standardized.lastPathComponent.isEmpty ? "/" : standardized.lastPathComponent,
            url: standardized,
            section: .favorites,
            sfSymbol: "folder.fill",
            isPinned: true
        )
        customFavorites.append(item)
        Self.saveJSON(customFavorites, to: Self.customFavoritesFileURL)
        showTransientStatus(
            L10n.tr(
                settings.language,
                zh: "已将「\(item.title)」固定到个人收藏",
                en: "Pinned “\(item.title)” to Favorites"
            )
        )
    }

    public func unpinFavoriteFolder(id: String) {
        customFavorites.removeAll { $0.id == id }
        Self.saveJSON(customFavorites, to: Self.customFavoritesFileURL)
    }

    private static var customFavoritesFileURL: URL {
        FinderPlusPaths.appSupportDirectory.appendingPathComponent("favorites.json")
    }

    // MARK: - Dual-Mode Address Bar Control (`0ms` Raw Path Edit)

    public func beginAddressBarEditing() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            addressBarEditDraft = currentDirectoryURL.path
            isEditingAddressBar = true
            addressBarFocusGeneration &+= 1
        }
    }

    public func cancelAddressBarEditing() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isEditingAddressBar = false
        }
    }

    public func commitAddressBarInput(_ rawInput: String) {
        guard let resolved = PathUtilities.resolveAddressInput(
            rawInput,
            relativeTo: currentDirectoryURL
        ) else {
            cancelAddressBarEditing()
            return
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) {
            cancelAddressBarEditing()
            if isDir.boolValue {
                navigate(to: resolved, in: activeSlot)
            } else {
                navigate(
                    to: resolved.deletingLastPathComponent(),
                    in: activeSlot,
                    revealTargets: [resolved]
                )
            }
        } else {
            showTransientStatus(
                L10n.tr(
                    settings.language,
                    zh: "路径不存在: \(resolved.path)",
                    en: "Path does not exist: \(resolved.path)"
                )
            )
        }
    }

    // MARK: - True `Cmd+X` Cut, `Cmd+C` Copy & Safe Process-Local Cut Ownership

    public func setClipboard(mode: ClipboardMode, urls: [URL]) {
        let cleaned = urls.map(\.standardizedFileURL)
        guard !cleaned.isEmpty else { return }

        let op = ClipboardOperation(mode: mode, sourceURLs: cleaned)
        clipboardOperation = op

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(cleaned.map { $0 as NSURL })
        if let encoded = try? JSONEncoder().encode(op) {
            pb.setData(encoded, forType: NSPasteboard.PasteboardType(ClipboardOperation.pasteboardTypeName))
        }
        let writtenChangeCount = pb.changeCount
        lastWrittenPasteboardChangeCount = writtenChangeCount

        if mode == .cut {
            localCutAuthorization = LocalCutAuthorization(
                operationID: UUID(),
                pasteboardChangeCount: writtenChangeCount,
                sourceURLs: cleaned
            )
        } else {
            localCutAuthorization = nil
        }

        recomputeAllVisiblePanes()
        let verb = mode == .cut ? "Cut" : "Copied"
        showTransientStatus(
            L10n.tr(
                settings.language,
                zh: mode == .cut ? "已剪切 \(cleaned.count) 项" : "已复制 \(cleaned.count) 项",
                en: "\(verb) \(cleaned.count) item\(cleaned.count == 1 ? "" : "s")"
            )
        )
    }

    public func copySelectedItems() {
        let urls = selectedItemsInActivePane.map(\.url)
        setClipboard(mode: .copy, urls: urls)
    }

    public func cutSelectedItems() {
        let urls = selectedItemsInActivePane.map(\.url)
        setClipboard(mode: .cut, urls: urls)
    }

    public func cancelCut() {
        guard localCutAuthorization != nil || clipboardOperation?.isCut == true else { return }
        let priorAuth = localCutAuthorization
        localCutAuthorization = nil
        clipboardOperation = nil

        // Rewrite `NSPasteboard.general` to plain copied NSURLs (without cut marker) if still ours,
        // guaranteeing `Esc` followed by `Cmd+V` never moves files!
        if let auth = priorAuth {
            let pb = NSPasteboard.general
            if pb.changeCount == auth.pasteboardChangeCount {
                pb.clearContents()
                pb.writeObjects(auth.sourceURLs.map { $0 as NSURL })
                lastWrittenPasteboardChangeCount = pb.changeCount
                clipboardOperation = .copy(auth.sourceURLs)
            }
        }

        recomputeAllVisiblePanes()
        showTransientStatus(L10n.tr(settings.language, zh: "已取消剪切", en: "Cancelled cut"))
    }

    public var hasActiveAuthorizedCut: Bool {
        !activeCutURLSet().isEmpty
    }

    public var activeAuthorizedCutCount: Int {
        activeCutURLSet().count
    }

    private func activeCutURLSet() -> Set<URL> {
        guard let auth = localCutAuthorization else { return [] }
        let pb = NSPasteboard.general
        if pb.changeCount != auth.pasteboardChangeCount {
            return []
        }
        return Set(auth.sourceURLs)
    }

    /// Resolves clipboard operation for `Cmd+V` / `Option+Cmd+V`.
    /// `.cut` moves are strictly authorized ONLY by in-process `localCutAuthorization`
    /// (or explicit user `forceMove` `Option+Cmd+V`) — external pasteboard payloads can NEVER trigger moves!
    private func resolvePasteboardClipboardOperation(
        forceMove: Bool
    ) -> (operation: ClipboardOperation, matchedCutAuth: LocalCutAuthorization?)? {
        let pb = NSPasteboard.general

        if let auth = localCutAuthorization, pb.changeCount == auth.pasteboardChangeCount {
            return (.cut(auth.sourceURLs), auth)
        }

        if pb.changeCount == lastWrittenPasteboardChangeCount,
           let op = clipboardOperation,
           !op.sourceURLs.isEmpty {
            return (forceMove ? .cut(op.sourceURLs) : .copy(op.sourceURLs), nil)
        }

        let externalURLs = (pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL])?.map(\.standardizedFileURL) ?? []

        guard !externalURLs.isEmpty else { return nil }
        return (forceMove ? .cut(externalURLs) : .copy(externalURLs), nil)
    }

    public func pasteIntoDirectory(_ destinationDirectory: URL? = nil, forceMove: Bool = false) {
        let targetDir = (destinationDirectory ?? currentDirectoryURL).standardizedFileURL
        guard let resolved = resolvePasteboardClipboardOperation(forceMove: forceMove) else {
            showTransientStatus(
                L10n.tr(settings.language, zh: "剪贴板中没有可粘贴的文件", en: "Clipboard has no files to paste")
            )
            return
        }
        let op = resolved.operation
        let cutAuthSnapshot = resolved.matchedCutAuth

        let transferID = UUID()
        let conflictHandler = makeConflictHandler(transferID: transferID)
        let progressHandler = makeProgressHandler()

        Task { [weak self] in
            guard let self else { return }
            defer { self.clearTransferConflictState(transferID) }
            do {
                let results = try await self.services.fileOperations.executePaste(
                    op,
                    into: targetDir,
                    conflictHandler: conflictHandler,
                    progressHandler: progressHandler
                )
                if let cutAuthSnapshot {
                    if self.localCutAuthorization?.operationID == cutAuthSnapshot.operationID {
                        self.localCutAuthorization = nil
                        self.clipboardOperation = nil
                    }
                    let pb = NSPasteboard.general
                    if pb.changeCount == cutAuthSnapshot.pasteboardChangeCount {
                        pb.clearContents()
                        self.lastWrittenPasteboardChangeCount = pb.changeCount
                    }
                }
                self.finishOperationProgress()
                await self.refreshHistoryAndVisiblePanes(selecting: Set(results), inDirectory: targetDir)
                let verb = op.isCut ? "Moved" : "Pasted"
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: op.isCut ? "已移动 \(results.count) 项" : "已粘贴 \(results.count) 项",
                        en: "\(verb) \(results.count) item\(results.count == 1 ? "" : "s")"
                    )
                )
            } catch {
                self.finishOperationProgress()
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    // MARK: - File Operations, Inline Rename, Drag & Drop, Archives & Undo

    public func openItems(_ urls: [URL], in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        guard !urls.isEmpty else { return }

        if urls.count == 1, let single = urls.first {
            let item = paneStates[targetSlot]?.displayedItems.first(where: { $0.url == single })
            var isDir: ObjCBool = false
            let existsAsDir = FileManager.default.fileExists(atPath: single.path, isDirectory: &isDir) && isDir.boolValue
            let isPackage = item?.isPackage ?? (single.pathExtension.lowercased() == "app")
            if existsAsDir && !isPackage {
                navigate(to: single, in: targetSlot)
                return
            }
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.externalApps.openWithDefaultApp(urls: urls)
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func startInlineRename(for url: URL? = nil, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        let visibleURLs = Set(paneStates[targetSlot]?.displayedItems.map(\.url) ?? [])
        let candidate = url ?? activeTab(for: targetSlot).focusedURL ?? activeTab(for: targetSlot).selectedURLs.first
        guard let candidate, visibleURLs.contains(candidate) else { return }
        paneStates[targetSlot]?.inlineRenameTargetURL = candidate
    }

    public func cancelInlineRename(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        paneStates[targetSlot]?.inlineRenameTargetURL = nil
    }

    public func commitInlineRename(url: URL, newName: String, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        paneStates[targetSlot]?.inlineRenameTargetURL = nil

        // Preserve legal leading/trailing spaces in macOS filenames; strip only CR/LF
        let sanitized = newName
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard !sanitized.isEmpty,
              sanitized != ".",
              sanitized != "..",
              !sanitized.contains("/"),
              !sanitized.contains("\0") else {
            if !sanitized.isEmpty {
                showTransientStatus(L10n.tr(settings.language, zh: "文件名无效", en: "Invalid filename"))
            }
            return
        }
        guard sanitized != url.lastPathComponent else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let renamedURL = try await self.services.fileOperations.renameItem(at: url, to: sanitized)
                await self.refreshHistoryAndVisiblePanes(
                    selecting: [renamedURL],
                    inDirectory: renamedURL.deletingLastPathComponent()
                )
                self.showTransientStatus(
                    L10n.tr(self.settings.language, zh: "已重命名为「\(sanitized)」", en: "Renamed to “\(sanitized)”")
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    /// Computes whether a Sidebar/Breadcrumb file drop should Copy instead of Move.
    ///
    /// When `sourceAllowsMove` is `nil` (SwiftUI `.onDrop`, which does not expose
    /// `NSDraggingInfo.draggingSourceOperationMask`), safely defaults to Copy unless the user
    /// explicitly holds Command (and not Option). When `sourceAllowsMove` is `false`, always copies.
    /// When `sourceAllowsMove` is `true`, uses standard same-volume Move / cross-volume Copy rules.
    nonisolated public static func shouldCopyForDrop(
        urls: [URL],
        into destination: URL,
        modifierFlags: NSEvent.ModifierFlags,
        sourceAllowsMove: Bool? = nil
    ) -> Bool {
        guard destination.isFileURL,
              !urls.isEmpty,
              urls.allSatisfy(\.isFileURL) else {
            return true
        }
        if modifierFlags.contains(.option) {
            return true
        }
        guard let sourceAllowsMove else {
            // Unverified drag source operation mask: default to Copy unless user explicitly holds Command.
            return !modifierFlags.contains(.command)
        }
        guard sourceAllowsMove else {
            return true
        }
        if modifierFlags.contains(.command) {
            return false
        }
        guard let destVolume = (try? destination.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject else {
            return true
        }
        for src in urls {
            guard let srcVolume = (try? src.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject,
                  srcVolume.isEqual(destVolume) else {
                return true
            }
        }
        return false
    }

    public func handleDrop(urls: [URL], into targetDirectory: URL, copyInsteadOfMove: Bool) {
        guard targetDirectory.isFileURL else { return }
        let targetStandardized = targetDirectory.standardizedFileURL
        let cleaned = urls.filter(\.isFileURL).map(\.standardizedFileURL).filter { src in
            // Block dropping a folder onto itself or into its own descendant
            if src == targetStandardized || targetStandardized.path.hasPrefix(src.path + "/") {
                return false
            }
            // Only skip same-parent drops on Move; Option-drag Copy in the same folder duplicates items!
            if !copyInsteadOfMove && src.deletingLastPathComponent().standardizedFileURL == targetStandardized {
                return false
            }
            return true
        }
        guard !cleaned.isEmpty else { return }

        let transferID = UUID()
        let conflictHandler = makeConflictHandler(transferID: transferID)
        let progressHandler = makeProgressHandler()

        Task { [weak self] in
            guard let self else { return }
            defer { self.clearTransferConflictState(transferID) }
            do {
                let results: [URL]
                if copyInsteadOfMove {
                    results = try await self.services.fileOperations.copyItems(
                        from: cleaned,
                        to: targetStandardized,
                        conflictHandler: conflictHandler,
                        progressHandler: progressHandler
                    )
                } else {
                    results = try await self.services.fileOperations.moveItems(
                        from: cleaned,
                        to: targetStandardized,
                        conflictHandler: conflictHandler
                    ) { progress in
                        progressHandler(progress)
                    }
                }
                self.finishOperationProgress()
                await self.refreshHistoryAndVisiblePanes(selecting: Set(results), inDirectory: targetStandardized)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: copyInsteadOfMove ? "已复制 \(results.count) 项" : "已移动 \(results.count) 项",
                        en: "\(copyInsteadOfMove ? "Copied" : "Moved") \(results.count) item\(results.count == 1 ? "" : "s")"
                    )
                )
            } catch {
                self.finishOperationProgress()
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func requestNewFolder(in directoryURL: URL? = nil) {
        newItemRequest = NewItemSheetRequest(
            directoryURL: (directoryURL ?? currentDirectoryURL).standardizedFileURL,
            isFolder: true
        )
    }

    public func requestNewFile(in directoryURL: URL? = nil, template: NewFileTemplate? = nil) {
        let dir = (directoryURL ?? currentDirectoryURL).standardizedFileURL
        if let template {
            guard let uniqueName = disambiguatedName(base: template.defaultFilename, in: dir) else {
                showTransientStatus(
                    L10n.tr(
                        settings.language,
                        zh: "无法为新建文件分配唯一文件名",
                        en: "Could not allocate a unique filename for new file"
                    )
                )
                return
            }
            createItemNow(
                named: uniqueName,
                isFolder: false,
                template: template,
                in: dir,
                beginInlineRename: true
            )
        } else {
            newItemRequest = NewItemSheetRequest(
                directoryURL: dir,
                isFolder: false,
                initialTemplate: NewFileTemplate.builtInTemplates.first
            )
        }
    }

    public func createItemNow(
        named name: String,
        isFolder: Bool,
        template: NewFileTemplate? = nil,
        in directoryURL: URL,
        beginInlineRename: Bool = false
    ) {
        let sanitized = name
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard !sanitized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let createdURL: URL
                if isFolder {
                    createdURL = try await self.services.fileOperations.createFolder(
                        named: sanitized,
                        in: directoryURL
                    )
                } else {
                    let chosen = template ?? NewFileTemplate.builtInTemplates[0]
                    createdURL = try await self.services.fileOperations.createFile(
                        named: sanitized,
                        template: chosen,
                        in: directoryURL
                    )
                }
                await self.refreshHistoryAndVisiblePanes(selecting: [createdURL], inDirectory: directoryURL)
                if beginInlineRename && self.currentDirectoryURL == directoryURL.standardizedFileURL {
                    try? await Task.sleep(for: .milliseconds(30))
                    self.startInlineRename(for: createdURL, in: self.activeSlot)
                }
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已创建「\(createdURL.lastPathComponent)」",
                        en: "Created “\(createdURL.lastPathComponent)”"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    private static func pathEntryExists(at url: URL) -> Bool {
        var st = stat()
        if Darwin.lstat(url.standardizedFileURL.path, &st) == 0 {
            return true
        }
        return FileManager.default.fileExists(atPath: url.standardizedFileURL.path)
    }

    /// Generates a non-colliding filename inside `directory`.
    /// Never silently returns an already-existing `base` name after exhausting `2...999`;
    /// falls back to timestamp+UUID suffixes and returns `nil` if every candidate still collides.
    private func disambiguatedName(base: String, in directory: URL) -> String? {
        var candidate = base
        if !Self.pathEntryExists(at: directory.appendingPathComponent(candidate)) {
            return candidate
        }
        let split = FileItem.splitFilename(base)
        for counter in 2...999 {
            candidate = split.ext.isEmpty
                ? "\(split.stem) \(counter)"
                : "\(split.stem) \(counter).\(split.ext)"
            if !Self.pathEntryExists(at: directory.appendingPathComponent(candidate)) {
                return candidate
            }
        }
        let timestamp = Int(Date().timeIntervalSince1970)
        for _ in 0..<16 {
            let token = UUID().uuidString.prefix(8).lowercased()
            candidate = split.ext.isEmpty
                ? "\(split.stem) \(timestamp)-\(token)"
                : "\(split.stem) \(timestamp)-\(token).\(split.ext)"
            if !Self.pathEntryExists(at: directory.appendingPathComponent(candidate)) {
                return candidate
            }
        }
        return nil
    }

    public func duplicateItems(_ urls: [URL]? = nil) {
        let targets = urls ?? selectedItemsInActivePane.map(\.url)
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await self.services.fileOperations.duplicateItems(at: targets)
                await self.refreshHistoryAndVisiblePanes(
                    selecting: Set(created),
                    inDirectory: created.first?.deletingLastPathComponent()
                )
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已创建 \(created.count) 项副本",
                        en: "Duplicated \(created.count) item\(created.count == 1 ? "" : "s")"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func requestBatchRename(_ items: [FileItem]? = nil) {
        let targets = items ?? selectedItemsInActivePane
        guard !targets.isEmpty else {
            showTransientStatus(
                L10n.tr(settings.language, zh: "请先选择要批量重命名的项目", en: "Select items to batch rename")
            )
            return
        }
        batchRenameRequest = BatchRenameRequest(items: targets)
    }

    public func moveToTrash(_ urls: [URL]? = nil) {
        let targets = urls ?? selectedItemsInActivePane.map(\.url)
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let trashed = try await self.services.fileOperations.trashItems(at: targets)
                await self.refreshHistoryAndVisiblePanes(selecting: [], inDirectory: nil, showUndoToast: true)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已将 \(trashed.count) 项移到废纸篓",
                        en: "Moved \(trashed.count) item\(trashed.count == 1 ? "" : "s") to Trash"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func requestPermanentDelete(_ urls: [URL]? = nil) {
        let targets = (urls ?? selectedItemsInActivePane.map(\.url))
            .filter(\.isFileURL)
            .map(\.standardizedFileURL)
        guard !targets.isEmpty else { return }
        let itemMap = Dictionary(
            uniqueKeysWithValues: currentPaneState.displayedItems.map { ($0.url.standardizedFileURL, $0.size) }
        )
        let bytes = targets.reduce(Int64(0)) { $0 + (itemMap[$1] ?? 0) }
        let request = PermanentDeleteRequest(urls: targets, totalBytes: bytes)
        if !settings.confirmPermanentDelete {
            confirmPermanentDelete(request)
            return
        }
        permanentDeleteRequest = request
    }

    public func confirmPermanentDelete(_ urls: [URL]) {
        let standardized = urls.map(\.standardizedFileURL)
        if let active = permanentDeleteRequest, active.urls == standardized {
            confirmPermanentDelete(active)
            return
        }
        confirmPermanentDelete(PermanentDeleteRequest(urls: standardized, totalBytes: 0))
    }

    public func confirmPermanentDelete(_ request: PermanentDeleteRequest) {
        permanentDeleteRequest = nil
        let targets = request.urls.filter(\.isFileURL).map(\.standardizedFileURL)
        guard !targets.isEmpty else { return }

        // P0-01: Re-verify `(st_dev, st_ino, fileType)` and parent directory identity before deleting.
        var mismatchedNames: [String] = []
        for url in targets {
            let currentIdentity = PermanentDeleteTargetIdentity.capture(at: url)
            if let expectedIdentity = request.targetIdentities[url] {
                if currentIdentity != expectedIdentity {
                    mismatchedNames.append(url.lastPathComponent)
                }
            } else if currentIdentity != nil {
                // Path did not exist when confirmation was created, but now an entry exists there!
                mismatchedNames.append(url.lastPathComponent)
            }
        }

        if !mismatchedNames.isEmpty {
            let summary = mismatchedNames.prefix(3).joined(separator: ", ")
            let suffix = mismatchedNames.count > 3 ? "…" : ""
            for slot in layout.visibleSlots {
                reloadDirectory(in: slot, preserveSelection: true)
            }
            showTransientStatus(
                L10n.tr(
                    settings.language,
                    zh: "已中止永久删除：「\(summary)\(suffix)」在确认期间已发生变化或被替换，请重新确认",
                    en: "Permanent delete aborted: “\(summary)\(suffix)” changed or was replaced during confirmation"
                )
            )
            return
        }

        let verifiedTargets: [VerifiedDeleteTarget] = targets.compactMap { url in
            guard let expected = request.targetIdentities[url] else { return nil }
            return VerifiedDeleteTarget(
                url: url,
                deviceID: expected.deviceID,
                inode: expected.inode,
                fileType: expected.fileType,
                parentDeviceID: expected.parentDeviceID,
                parentInode: expected.parentInode
            )
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                if verifiedTargets.count == targets.count {
                    try await self.services.fileOperations.deletePermanently(verifiedTargets: verifiedTargets)
                } else {
                    try await self.services.fileOperations.deletePermanently(at: targets)
                }
                await self.refreshHistoryAndVisiblePanes(selecting: [], inDirectory: nil)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已永久删除 \(targets.count) 项",
                        en: "Permanently deleted \(targets.count) item\(targets.count == 1 ? "" : "s")"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func undoLastOperation() {
        executeUndo(expectedRecordID: nil)
    }

    /// Verifies `expectedRecordID` is still the latest undoable record right before executing
    /// and prevents overlapping concurrent undo tasks.
    public func undoOperationFromToast(expectedRecordID: UUID) {
        executeUndo(expectedRecordID: expectedRecordID)
    }

    private func executeUndo(expectedRecordID: UUID?) {
        guard !isUndoingOperation else { return }
        isUndoingOperation = true

        activeUndoTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isUndoingOperation = false
                self.activeUndoTask = nil
            }
            do {
                if let undone = try await self.services.fileOperations.undoLastOperation(
                    expectedRecordID: expectedRecordID
                ) {
                    self.dismissUndoToast()
                    await self.refreshHistoryAndVisiblePanes(
                        selecting: Set(undone.sourceURLs),
                        inDirectory: undone.sourceURLs.first?.deletingLastPathComponent()
                    )
                    self.showTransientStatus(
                        L10n.tr(self.settings.language, zh: "已撤销: \(undone.summary)", en: "Undid: \(undone.summary)")
                    )
                } else {
                    self.dismissUndoToast()
                    if let expectedRecordID {
                        let history = await self.services.fileOperations.operationHistory()
                        self.operationHistory = history
                        if let latest = history.first(where: { $0.isUndoable && !$0.wasUndone }),
                           latest.id != expectedRecordID {
                            self.showTransientStatus(
                                L10n.tr(
                                    self.settings.language,
                                    zh: "已有更新的操作记录 — 请打开操作足迹 (⌘Y) 查看",
                                    en: "Newer operation recorded — open Footprints (⌘Y) to review"
                                )
                            )
                            return
                        }
                    }
                    self.showTransientStatus(
                        L10n.tr(self.settings.language, zh: "没有可撤销的操作", en: "Nothing to undo")
                    )
                }
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func stripDSStoreInCurrentDirectory(recursive: Bool = true) {
        let dir = currentDirectoryURL
        Task { [weak self] in
            guard let self else { return }
            do {
                let count = try await self.services.fileOperations.stripDSStoreFiles(in: dir, recursive: recursive)
                self.reloadDirectory(in: self.activeSlot, preserveSelection: true)
                self.showTransientStatus(
                    count == 0
                        ? L10n.tr(self.settings.language, zh: "当前目录未发现 .DS_Store 文件", en: "Zero .DS_Store files found")
                        : L10n.tr(
                            self.settings.language,
                            zh: "已清理 \(count) 个 .DS_Store 文件",
                            en: "Removed \(count) .DS_Store file\(count == 1 ? "" : "s")"
                        )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    // MARK: - Archives, Tags, Info, QuickLook & External Tools

    public func extractArchive(at archiveURL: URL) {
        let destDir = archiveURL.deletingLastPathComponent()
        Task { [weak self] in
            guard let self else { return }
            do {
                let extracted = try await self.services.archive.extractArchive(
                    at: archiveURL,
                    to: destDir,
                    progressHandler: nil
                )
                await self.refreshHistoryAndVisiblePanes(selecting: [extracted], inDirectory: destDir)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已解压「\(archiveURL.lastPathComponent)」",
                        en: "Extracted “\(archiveURL.lastPathComponent)”"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func createArchive(from urls: [URL], format: ArchiveFormat, in destinationDirectory: URL? = nil) {
        let validURLs = urls.filter(\.isFileURL).map(\.standardizedFileURL)
        guard !validURLs.isEmpty else { return }
        let dir = (destinationDirectory ?? validURLs[0].deletingLastPathComponent()).standardizedFileURL
        guard dir.isFileURL else { return }
        let stem = validURLs.count == 1
            ? FileItem.splitFilename(validURLs[0].lastPathComponent).stem
            : "Archive"
        guard let archiveName = disambiguatedName(base: "\(stem).\(format.fileExtension)", in: dir) else {
            showTransientStatus(
                L10n.tr(
                    settings.language,
                    zh: "无法为压缩包分配唯一文件名，已取消压缩以避免覆盖现有文件",
                    en: "Could not allocate a unique archive filename; cancelled to avoid overwriting existing files"
                )
            )
            return
        }
        let destArchiveURL = dir.appendingPathComponent(archiveName)

        Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await self.services.archive.createArchive(
                    from: validURLs,
                    destinationArchiveURL: destArchiveURL,
                    format: format,
                    stripDSStore: self.settings.stripDSStoreWhenArchiving,
                    progressHandler: nil
                )
                await self.refreshHistoryAndVisiblePanes(selecting: [created], inDirectory: dir)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已创建压缩包「\(created.lastPathComponent)」",
                        en: "Created archive “\(created.lastPathComponent)”"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func setFinderTags(_ tags: [FinderTag], for urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.fileOperations.setFinderTags(tags, for: urls)
                await self.refreshHistoryAndVisiblePanes(selecting: Set(urls), inDirectory: nil)
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func showFileInfo(for items: [FileItem]? = nil) {
        let targets: [FileItem]
        if let items, !items.isEmpty {
            targets = items
        } else if !selectedItemsInActivePane.isEmpty {
            targets = selectedItemsInActivePane
        } else {
            let dir = currentDirectoryURL
            targets = [FileItem(url: dir, isDirectory: true)]
        }
        fileInfoRequest = FileInfoRequest(items: targets)
    }

    public func toggleQuickLook() {
        let urls = selectedItemsInActivePane.map(\.url)
        guard !urls.isEmpty else { return }
        QuickLookPanelBridge.shared.togglePanel(for: urls)
    }

    public func openInTerminal(directoryURL: URL? = nil, appID: String? = nil) {
        let dir: URL
        if let directoryURL {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDir), !isDir.boolValue {
                dir = directoryURL.deletingLastPathComponent()
            } else {
                dir = directoryURL
            }
        } else if let selectedFolder = selectedItemsInActivePane.first(where: { $0.isDirectory && !$0.isPackage }),
                  selectedItemsInActivePane.count == 1 {
            dir = selectedFolder.url
        } else {
            dir = currentDirectoryURL
        }
        let chosenID = appID ?? settings.preferredTerminalAppID
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.externalApps.openInTerminal(
                    directoryURL: dir,
                    preferredAppID: chosenID
                )
                self.showTransientStatus(
                    L10n.tr(self.settings.language, zh: "已在终端中打开", en: "Opened in Terminal")
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func openInEditor(targetURL: URL? = nil, line: Int? = nil, appID: String? = nil) {
        let target = targetURL ?? selectedItemsInActivePane.first?.url ?? currentDirectoryURL
        let chosenID = appID ?? settings.preferredEditorAppID
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.externalApps.openInEditor(
                    targetURL: target,
                    line: line,
                    preferredAppID: chosenID
                )
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已在编辑器中打开「\(target.lastPathComponent)」",
                        en: "Opened “\(target.lastPathComponent)” in Editor"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func copyPOSIXPaths(_ urls: [URL]? = nil) {
        let targets: [URL]
        if let urls, !urls.isEmpty {
            targets = urls
        } else if !selectedItemsInActivePane.isEmpty {
            targets = selectedItemsInActivePane.map(\.url)
        } else {
            targets = [currentDirectoryURL]
        }
        let text = targets.map(\.path).joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showTransientStatus(
            targets.count == 1
                ? L10n.tr(settings.language, zh: "已复制路径: \(targets[0].path)", en: "Copied path: \(targets[0].path)")
                : L10n.tr(
                    settings.language,
                    zh: "已复制 \(targets.count) 条完整路径",
                    en: "Copied \(targets.count) POSIX paths"
                )
        )
    }

    public func ejectVolume(_ mountPoint: URL) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.volumes.ejectVolume(at: mountPoint)
                self.volumes = await self.services.volumes.listVolumes()
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已推出「\(mountPoint.lastPathComponent)」",
                        en: "Ejected “\(mountPoint.lastPathComponent)”"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    // MARK: - Stash Shelf Operations (`Shift+Cmd+S`, `Shift+Cmd+B`)

    public func stageToShelf(_ urls: [URL]? = nil) {
        let targets = (urls ?? selectedItemsInActivePane.map(\.url))
            .filter(\.isFileURL)
            .map(\.standardizedFileURL)
        guard !targets.isEmpty else { return }
        if !settings.showStashShelf {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                settings.showStashShelf = true
            }
        }
        Task { [weak self] in
            guard let self else { return }
            self.shelfItems = await self.services.shelf.add(urls: targets)
            self.showTransientStatus(
                L10n.tr(
                    self.settings.language,
                    zh: "已将 \(targets.count) 项加入暂存架",
                    en: "Staged \(targets.count) item\(targets.count == 1 ? "" : "s") on Shelf"
                )
            )
        }
    }

    public func removeShelfItem(_ id: UUID) {
        Task { [weak self] in
            guard let self else { return }
            await self.services.shelf.remove(ids: [id])
            self.shelfItems = await self.services.shelf.items()
        }
    }

    public func clearShelf() {
        Task { [weak self] in
            guard let self else { return }
            await self.services.shelf.clear()
            self.shelfItems = await self.services.shelf.items()
        }
    }

    public func moveAllShelfItemsHere() {
        let dest = currentDirectoryURL
        let transferID = UUID()
        let conflictHandler = makeConflictHandler(transferID: transferID)
        Task { [weak self] in
            guard let self else { return }
            defer { self.clearTransferConflictState(transferID) }
            do {
                let moved = try await self.services.shelf.moveAll(
                    to: dest,
                    using: self.services.fileOperations,
                    conflictHandler: conflictHandler
                )
                self.shelfItems = await self.services.shelf.items()
                await self.refreshHistoryAndVisiblePanes(selecting: Set(moved), inDirectory: dest)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已从暂存架移动 \(moved.count) 项到此处",
                        en: "Moved \(moved.count) item\(moved.count == 1 ? "" : "s") from Shelf"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func copyAllShelfItemsHere() {
        let dest = currentDirectoryURL
        let transferID = UUID()
        let conflictHandler = makeConflictHandler(transferID: transferID)
        Task { [weak self] in
            guard let self else { return }
            defer { self.clearTransferConflictState(transferID) }
            do {
                let copied = try await self.services.shelf.copyAll(
                    to: dest,
                    using: self.services.fileOperations,
                    conflictHandler: conflictHandler
                )
                await self.refreshHistoryAndVisiblePanes(selecting: Set(copied), inDirectory: dest)
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已从暂存架复制 \(copied.count) 项到此处",
                        en: "Copied \(copied.count) item\(copied.count == 1 ? "" : "s") from Shelf"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func zipAllShelfItemsHere() {
        let urls = shelfItems.map(\.url)
        guard !urls.isEmpty else { return }
        createArchive(from: urls, format: .zip, in: currentDirectoryURL)
    }

    // MARK: - `0ms` Unified `Cmd+K` Command Palette & `Cmd+F` Everything Search

    public func presentCommandPalette(tab: CommandPaletteTab = .commands, initialQuery: String? = nil) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !isCommandPalettePresented || (tab == .search && commandPaletteTab != .search) {
                includeExcludedDirectoriesInCurrentSearch = false
            }
            commandPaletteTab = tab
            if let initialQuery {
                commandPaletteQuery = initialQuery
            } else if !isCommandPalettePresented {
                commandPaletteQuery = ""
            }
            isCommandPalettePresented = true
        }
        if tab == .search && !commandPaletteQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            triggerLiveSearch()
        }
    }

    public func cancelLiveSearch(clearResults: Bool = false) {
        activeSearchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        if clearResults {
            searchResults = []
        }
    }

    public func dismissCommandPalette() {
        cancelLiveSearch(clearResults: false)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isCommandPalettePresented = false
        }
    }

    public func triggerLiveSearch() {
        activeSearchGeneration &+= 1
        let generation = activeSearchGeneration
        searchTask?.cancel()
        searchTask = nil
        let raw = commandPaletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCommandPalettePresented, commandPaletteTab == .search, !raw.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }

        let root: URL
        let scope: SearchScope
        switch searchScopeSelection {
        case .currentFolder:
            root = currentDirectoryURL.standardizedFileURL
            scope = .currentSubtree
        case .home:
            root = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
            scope = .userHome
        case .allVolumes:
            root = URL(fileURLWithPath: "/", isDirectory: true).standardizedFileURL
            scope = .entireMac
        }

        let activeExcludedDirs: Set<String> = includeExcludedDirectoriesInCurrentSearch
            ? Set<String>()
            : settings.effectiveSearchExcludedDirectories

        var parsed = SearchQuery.parseEverythingSyntax(
            raw,
            rootURL: root,
            mode: searchMode,
            scope: scope,
            excludedDirectoryNames: activeExcludedDirs
        )
        parsed.includeHidden = settings.showHiddenFiles || raw.hasPrefix(".")

        isSearching = true
        searchResults = []
        let searchRef = services.search

        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            // P1-19: Never call global `cancelActiveSearches()` from cancelled/older tasks;
            // each search relies on its own Task cancellation + `AsyncThrowingStream.onTermination`.
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled else { return }

            let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                guard let self,
                      !Task.isCancelled,
                      self.activeSearchGeneration == generation,
                      self.isCommandPalettePresented,
                      self.commandPaletteTab == .search else {
                    return false
                }
                return true
            }
            guard stillCurrent else { return }

            var ranker = IncrementalSearchRanker(rootURL: root, maxResults: parsed.maxResults)
            var publishedBatchCount = 0
            var lastPublishNanos: UInt64 = 0
            var hasUnpublishedChanges = false

            do {
                for try await batch in searchRef.search(parsed) {
                    guard !Task.isCancelled else { break }
                    guard !batch.isEmpty else { continue }

                    let changed = ranker.ingest(batch)
                    if changed {
                        hasUnpublishedChanges = true
                    }

                    let now = DispatchTime.now().uptimeNanoseconds
                    let shouldPublishNow = publishedBatchCount == 0
                        || (hasUnpublishedChanges && (now - lastPublishNanos) >= 28_000_000)

                    if shouldPublishNow {
                        let snapshot = ranker.currentResults()
                        publishedBatchCount += 1
                        lastPublishNanos = now
                        hasUnpublishedChanges = false

                        let keepGoing = await MainActor.run { [weak self] () -> Bool in
                            guard let self,
                                  !Task.isCancelled,
                                  self.activeSearchGeneration == generation else {
                                return false
                            }
                            self.searchResults = snapshot
                            return true
                        }
                        if !keepGoing {
                            break
                        }
                    }

                    if ranker.count >= parsed.maxResults {
                        break
                    }
                }

                let finalSnapshot = hasUnpublishedChanges ? ranker.currentResults() : nil
                await MainActor.run { [weak self] in
                    guard let self,
                          !Task.isCancelled,
                          self.activeSearchGeneration == generation else {
                        return
                    }
                    if let finalSnapshot {
                        self.searchResults = finalSnapshot
                    }
                    self.isSearching = false
                }
            } catch {
                let partialSnapshot = hasUnpublishedChanges ? ranker.currentResults() : nil
                await MainActor.run { [weak self] in
                    guard let self,
                          !Task.isCancelled,
                          self.activeSearchGeneration == generation else {
                        return
                    }
                    if let partialSnapshot {
                        self.searchResults = partialSnapshot
                    }
                    self.isSearching = false
                }
            }
        }
    }

    /// Off-`@MainActor` incremental top-K search ranker with precomputed `(standardizedPath, relativeDepth)` keys
    /// and binary-search insertion ($O(\log N)$ comparisons per item, zero repeated URL standardization or path splitting).
    nonisolated private struct IncrementalSearchRanker: Sendable {
        struct DedupeKey: Hashable, Sendable {
            let standardizedPath: String
            let matchedLineNumber: Int?
        }

        struct Entry: Sendable {
            let key: DedupeKey
            let result: SearchResult
            let score: Double
            let relativeDepth: Int
            let isDirectory: Bool
            let name: String
            let lineNumber: Int

            @inline(__always)
            static func ranksBefore(_ a: Entry, _ b: Entry) -> Bool {
                if a.score != b.score {
                    return a.score > b.score
                }
                if a.relativeDepth != b.relativeDepth {
                    return a.relativeDepth < b.relativeDepth
                }
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory && !b.isDirectory
                }
                let nameOrder = NaturalStringComparator.compare(a.name, b.name)
                if nameOrder != .orderedSame {
                    return nameOrder == .orderedAscending
                }
                if a.lineNumber != b.lineNumber {
                    return a.lineNumber < b.lineNumber
                }
                return a.key.standardizedPath < b.key.standardizedPath
            }
        }

        let rootPath: String
        let rootPrefix: String
        let maxResults: Int
        private var sorted: [Entry] = []
        private var byKey: [DedupeKey: Entry] = [:]

        init(rootURL: URL, maxResults: Int) {
            let stdRoot = Self.cleanPath(rootURL.standardizedFileURL.path)
            self.rootPath = stdRoot
            self.rootPrefix = stdRoot == "/" ? "/" : (stdRoot + "/")
            self.maxResults = max(1, maxResults)
            let cap = min(256, self.maxResults)
            self.sorted.reserveCapacity(cap)
            self.byKey.reserveCapacity(cap)
        }

        var count: Int { sorted.count }

        private static func cleanPath(_ raw: String) -> String {
            if raw.count > 1 && raw.hasSuffix("/") {
                return String(raw.dropLast())
            }
            return raw
        }

        private func computeDepth(for stdPath: String) -> Int {
            if stdPath == rootPath {
                return 0
            }
            if stdPath.hasPrefix(rootPrefix) {
                let sub = stdPath.dropFirst(rootPrefix.count)
                guard !sub.isEmpty else { return 0 }
                var slashes = 0
                for b in sub.utf8 where b == 0x2F {
                    slashes += 1
                }
                return slashes + 1
            }
            var slashes = 0
            for b in stdPath.dropFirst().utf8 where b == 0x2F {
                slashes += 1
            }
            return slashes + 1
        }

        private func lowerBoundIndex(for entry: Entry) -> Int {
            var lo = 0
            var hi = sorted.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if Entry.ranksBefore(entry, sorted[mid]) {
                    hi = mid
                } else {
                    lo = mid + 1
                }
            }
            return lo
        }

        mutating func ingest(_ batch: [SearchResult]) -> Bool {
            var mutated = false
            for res in batch {
                let stdPath = Self.cleanPath(res.item.url.standardizedFileURL.path)
                let key = DedupeKey(standardizedPath: stdPath, matchedLineNumber: res.matchedLineNumber)
                let entry = Entry(
                    key: key,
                    result: res,
                    score: res.score,
                    relativeDepth: computeDepth(for: stdPath),
                    isDirectory: res.item.isDirectory,
                    name: res.item.name,
                    lineNumber: res.matchedLineNumber ?? 0
                )

                if let existing = byKey[key] {
                    guard Entry.ranksBefore(entry, existing) else { continue }
                    if let oldIdx = sorted.firstIndex(where: { $0.key == key }) {
                        sorted.remove(at: oldIdx)
                    }
                    let insertIdx = lowerBoundIndex(for: entry)
                    sorted.insert(entry, at: insertIdx)
                    byKey[key] = entry
                    mutated = true
                    continue
                }

                if sorted.count >= maxResults {
                    guard let worst = sorted.last, Entry.ranksBefore(entry, worst) else {
                        continue
                    }
                    let evicted = sorted.removeLast()
                    byKey.removeValue(forKey: evicted.key)
                }

                let insertIdx = lowerBoundIndex(for: entry)
                sorted.insert(entry, at: insertIdx)
                byKey[key] = entry
                mutated = true
            }
            return mutated
        }

        func currentResults() -> [SearchResult] {
            sorted.map(\.result)
        }
    }

    public func executeShortcutAction(_ action: ShortcutActionID) {
        switch action {
        case .openOrEnter:
            openItems(selectedItemsInActivePane.map(\.url))
        case .goToParentDirectory:
            navigateUp()
        case .navigateBack:
            navigateBack()
        case .navigateForward:
            navigateForward()
        case .editAddressBar:
            beginAddressBarEditing()
        case .jumpHome:
            navigate(to: FileManager.default.homeDirectoryForCurrentUser)
        case .jumpDesktop:
            navigate(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true))
        case .jumpDownloads:
            navigate(to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true))
        case .jumpApplications:
            navigate(to: URL(fileURLWithPath: "/Applications", isDirectory: true))
        case .jumpRootVolumes:
            navigate(to: URL(fileURLWithPath: "/Volumes", isDirectory: true))
        case .focusInlineFilter:
            isEditingInlineFilter = true
        case .fullSearch:
            presentCommandPalette(tab: .search)
        case .inlineRename:
            startInlineRename()
        case .batchRename:
            requestBatchRename()
        case .copyItems:
            copySelectedItems()
        case .cutItems:
            cutSelectedItems()
        case .pasteItems:
            pasteIntoDirectory(forceMove: false)
        case .moveCopiedItemsHere:
            pasteIntoDirectory(forceMove: true)
        case .duplicateItems:
            duplicateItems()
        case .newFolder:
            requestNewFolder()
        case .newFileFromTemplate:
            requestNewFile()
        case .moveToTrash:
            moveToTrash()
        case .permanentDelete:
            requestPermanentDelete()
        case .undoOperation:
            undoLastOperation()
        case .toggleOperationHistory:
            isFootprintsPopoverPresented.toggle()
        case .quickLookPreview:
            toggleQuickLook()
        case .showFileInfo:
            showFileInfo()
        case .toggleInspectorPane:
            settings.showInspectorSidebar.toggle()
        case .switchActivePane:
            focusNextPane()
        case .layoutSingle:
            setLayout(.single)
        case .layoutDualHorizontal:
            setLayout(.dualHorizontal)
        case .layoutDualVertical:
            setLayout(.dualVertical)
        case .layoutQuad:
            setLayout(.quad)
        case .newTab:
            createNewTab()
        case .closeTab:
            closeTab()
        case .nextTab:
            selectNextTabInActivePane()
        case .toggleStashShelf:
            settings.showStashShelf.toggle()
        case .stageSelectionToShelf:
            stageToShelf()
        case .openInTerminal:
            openInTerminal()
        case .openInEditor:
            openInEditor()
        case .copyFullPOSIXPath:
            copyPOSIXPaths()
        case .viewModeDetails:
            setViewMode(.details)
        case .viewModeGrid:
            setViewMode(.grid)
        case .viewModeColumns:
            setViewMode(.columns)
        case .toggleHiddenFiles:
            settings.showHiddenFiles.toggle()
        case .calculateAllFolderSizes:
            calculateAllFolderSizesNow()
        case .openCommandPalette:
            presentCommandPalette(tab: .commands)
        case .globalSummon:
            NSApp?.activate()
        }
    }

    // MARK: - Per-Transfer Isolated Merge-First Conflict Resolution

    private func clearTransferConflictState(_ transferID: UUID) {
        stickyConflictByTransfer.removeValue(forKey: transferID)
    }

    public func makeConflictHandler(transferID: UUID = UUID()) -> ConflictHandler {
        return { [weak self] conflict in
            guard let self else {
                return ConflictDecision(resolution: conflict.defaultResolution, applyToAll: false)
            }
            return await self.promptForConflict(conflict, transferID: transferID)
        }
    }

    public func promptForConflict(_ conflict: FileConflict, transferID: UUID = UUID()) async -> ConflictDecision {
        if let sticky = stickyResolution(for: conflict, transferID: transferID) {
            return ConflictDecision(resolution: sticky, applyToAll: true)
        }

        return await withCheckedContinuation { continuation in
            if activeConflict == nil && activeConflictContinuation == nil {
                activeConflict = conflict
                activeConflictTransferID = transferID
                activeConflictContinuation = continuation
            } else {
                queuedConflicts.append((transferID: transferID, conflict: conflict, continuation: continuation))
            }
        }
    }

    private func stickyResolution(for conflict: FileConflict, transferID: UUID) -> ConflictResolution? {
        guard let perTransfer = stickyConflictByTransfer[transferID] else { return nil }
        return conflict.isDirectoryConflict ? perTransfer.directoryResolution : perTransfer.fileResolution
    }

    public func resolveActiveConflict(resolution: ConflictResolution, applyToAll: Bool) {
        guard let conflict = activeConflict,
              let continuation = activeConflictContinuation else { return }
        let resolvedTransferID = activeConflictTransferID

        if applyToAll, let resolvedTransferID {
            var entry = stickyConflictByTransfer[resolvedTransferID] ?? TransferStickyResolutions()
            if conflict.isDirectoryConflict {
                entry.directoryResolution = resolution
            } else {
                entry.fileResolution = resolution
            }
            stickyConflictByTransfer[resolvedTransferID] = entry
        }

        activeConflict = nil
        activeConflictTransferID = nil
        activeConflictContinuation = nil
        continuation.resume(returning: ConflictDecision(resolution: resolution, applyToAll: applyToAll))

        // Drain same-transfer sticky conflicts; present independent transfers cleanly!
        while !queuedConflicts.isEmpty {
            let next = queuedConflicts.removeFirst()
            if let sticky = stickyResolution(for: next.conflict, transferID: next.transferID) {
                next.continuation.resume(returning: ConflictDecision(resolution: sticky, applyToAll: true))
                continue
            }
            activeConflict = next.conflict
            activeConflictTransferID = next.transferID
            activeConflictContinuation = next.continuation
            break
        }
    }

    // MARK: - System Integration (Finder Replacement & Atomic Rollback)

    public func refreshFinderReplacementStatus() {
        Task { [weak self] in
            guard let self else { return }
            self.finderReplacementStatus = await self.services.systemIntegration.currentStatus()
        }
    }

    public func activateAsDefaultFileManager() {
        Task { [weak self] in
            guard let self else { return }
            do {
                self.finderReplacementStatus = try await self.services.systemIntegration.activateAsDefaultFileManager(
                    installCLI: true,
                    allowQuitFinder: self.settings.allowQuittingAppleFinder,
                    hideFinderDesktop: self.settings.hideAppleFinderDesktopIcons
                )
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已将 FinderPlus 设为 macOS 默认文件管理器",
                        en: "FinderPlus activated as default macOS file manager"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func restoreAppleFinder() {
        Task { [weak self] in
            guard let self else { return }
            do {
                self.finderReplacementStatus = try await self.services.systemIntegration.restoreAppleFinder()
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已恢复苹果原生访达为默认文件管理器",
                        en: "Restored Apple Finder as default file manager"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func installCLILauncherOnly() {
        let execURL = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "/usr/local/bin/FinderPlus")
        Task { [weak self] in
            guard let self else { return }
            do {
                let paths = try await self.services.systemIntegration.installCLILauncher(executableURL: execURL)
                self.finderReplacementStatus = await self.services.systemIntegration.currentStatus()
                let summary = paths.map(\.path).joined(separator: ", ")
                self.showTransientStatus(
                    L10n.tr(
                        self.settings.language,
                        zh: "已安装 fp 命令行启动器: \(summary)",
                        en: "Installed fp CLI: \(summary)"
                    )
                )
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    // MARK: - BrowserPaneConfiguration & Callbacks Factory

    public func makePaneConfiguration(for slot: PaneSlot) -> BrowserPaneConfiguration {
        let tab = activeTab(for: slot)
        let state = paneStates[slot] ?? PaneRuntimeState()
        return BrowserPaneConfiguration(
            slot: slot,
            isActivePane: activeSlot == slot,
            directoryURL: tab.directoryURL,
            items: state.displayedItems,
            folderSizes: state.folderSizes,
            maxSiblingLogicalBytes: state.maxSiblingLogicalBytes,
            viewMode: tab.viewMode,
            sortDescriptor: tab.sortDescriptor,
            columns: state.columns,
            rowDensity: settings.rowDensity,
            selectedURLs: tab.selectedURLs,
            focusedURL: tab.focusedURL,
            scrollToURL: state.scrollToURL,
            inlineRenameTargetURL: state.inlineRenameTargetURL,
            inlineFilterText: tab.inlineFilterText,
            settings: settings,
            theme: theme,
            detectedApps: detectedApps,
            isLoading: state.isLoading
        )
    }

    public func makePaneCallbacks(for slot: PaneSlot) -> BrowserPaneCallbacks {
        BrowserPaneCallbacks(
            onActivatePane: { [weak self] in
                self?.activatePane(slot)
            },
            onSelectionChange: { [weak self] selected, focused in
                self?.updateSelection(selected: selected, focused: focused, in: slot)
            },
            onNavigateToDirectory: { [weak self] destination, inNewTab in
                self?.activatePane(slot)
                self?.navigate(to: destination, in: slot, inNewTab: inNewTab)
            },
            onNavigateUp: { [weak self] in
                self?.activatePane(slot)
                self?.navigateUp(in: slot)
            },
            onOpenItems: { [weak self] urls in
                self?.activatePane(slot)
                self?.openItems(urls, in: slot)
            },
            onSortChange: { [weak self] descriptor in
                self?.setSortDescriptor(descriptor, in: slot)
            },
            onColumnsChange: { [weak self] columns in
                self?.setColumns(columns, in: slot)
            },
            onInlineFilterChange: { [weak self] query in
                self?.setInlineFilter(query, in: slot)
            },
            onRequestStartInlineRename: { [weak self] url in
                self?.activatePane(slot)
                self?.startInlineRename(for: url, in: slot)
            },
            onInlineRenameCommit: { [weak self] url, newName in
                self?.commitInlineRename(url: url, newName: newName, in: slot)
            },
            onInlineRenameCancel: { [weak self] in
                self?.cancelInlineRename(in: slot)
            },
            onClipboardAction: { [weak self] mode, urls in
                self?.activatePane(slot)
                self?.setClipboard(mode: mode, urls: urls)
            },
            onCancelCut: { [weak self] in
                self?.cancelCut()
            },
            onPasteRequest: { [weak self] destDir, forceMove in
                self?.activatePane(slot)
                self?.pasteIntoDirectory(destDir, forceMove: forceMove)
            },
            onDropURLs: { [weak self] droppedURLs, targetDir, copyInsteadOfMove in
                self?.handleDrop(urls: droppedURLs, into: targetDir, copyInsteadOfMove: copyInsteadOfMove)
            },
            onStageToShelf: { [weak self] urls in
                self?.stageToShelf(urls)
            },
            onRequestNewFolder: { [weak self] dir in
                self?.activatePane(slot)
                self?.requestNewFolder(in: dir)
            },
            onRequestNewFile: { [weak self] dir, template in
                self?.activatePane(slot)
                self?.requestNewFile(in: dir, template: template)
            },
            onRequestDuplicate: { [weak self] urls in
                self?.activatePane(slot)
                self?.duplicateItems(urls)
            },
            onRequestBatchRename: { [weak self] items in
                self?.activatePane(slot)
                self?.requestBatchRename(items)
            },
            onRequestTrash: { [weak self] urls in
                self?.activatePane(slot)
                self?.moveToTrash(urls)
            },
            onRequestPermanentDelete: { [weak self] urls in
                self?.activatePane(slot)
                self?.requestPermanentDelete(urls)
            },
            onRequestOpenInTerminal: { [weak self] dir, appID in
                self?.openInTerminal(directoryURL: dir, appID: appID)
            },
            onRequestOpenInEditor: { [weak self] target, appID in
                self?.openInEditor(targetURL: target, appID: appID)
            },
            onRequestCopyPath: { [weak self] urls in
                self?.copyPOSIXPaths(urls)
            },
            onRequestArchiveExtract: { [weak self] archiveURL in
                self?.extractArchive(at: archiveURL)
            },
            onRequestArchiveCreate: { [weak self] urls, format in
                self?.createArchive(from: urls, format: format)
            },
            onRequestSetTags: { [weak self] urls, tags in
                self?.setFinderTags(tags, for: urls)
            },
            onRequestShowInfo: { [weak self] items in
                self?.showFileInfo(for: items)
            },
            onRequestToggleQuickLook: { [weak self] in
                self?.activatePane(slot)
                self?.toggleQuickLook()
            },
            onStatusMessage: { [weak self] msg in
                self?.showTransientStatus(msg)
            }
        )
    }

    // MARK: - Progress HUD, Toasts & Refresh Helpers

    public func makeProgressHandler() -> (@Sendable (FileOperationProgress) -> Void) {
        return { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.updateOperationProgress(progress)
            }
        }
    }

    private func updateOperationProgress(_ progress: FileOperationProgress) {
        progressClearTask?.cancel()
        activeProgress = progress
    }

    private func finishOperationProgress() {
        progressClearTask?.cancel()
        progressClearTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.activeProgress = nil
        }
    }

    public func refreshHistoryAndVisiblePanes(
        selecting selectedURLs: Set<URL>,
        inDirectory targetDirectory: URL?,
        showUndoToast: Bool = false
    ) async {
        operationHistory = await services.fileOperations.operationHistory()
        if showUndoToast, let latest = operationHistory.first(where: { $0.isUndoable && !$0.wasUndone }) {
            presentUndoToast(for: latest)
        }

        let targetDirStandardized = targetDirectory?.standardizedFileURL
        for slot in layout.visibleSlots {
            let tab = activeTab(for: slot)
            let slotDir = tab.directoryURL.standardizedFileURL
            if let targetDirStandardized,
               slotDir == targetDirStandardized,
               !selectedURLs.isEmpty {
                let key = PendingRevealKey(slot: slot, tabID: tab.id, directoryURL: slotDir)
                pendingRevealTable[key] = selectedURLs
            }
            reloadDirectory(in: slot, preserveSelection: true)
        }
    }

    private func presentUndoToast(for record: OperationRecord) {
        toastClearTask?.cancel()
        undoToastRecord = record
        toastClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled else { return }
            if self.undoToastRecord?.id == record.id {
                self.undoToastRecord = nil
            }
        }
    }

    public func dismissUndoToast() {
        toastClearTask?.cancel()
        undoToastRecord = nil
    }

    public func showTransientStatus(_ message: String) {
        statusClearTask?.cancel()
        transientStatusMessage = message
        statusClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard let self, !Task.isCancelled else { return }
            self.transientStatusMessage = nil
        }
    }

    // MARK: - Zero-`.DS_Store` JSON Storage Helpers

    private static func loadJSON<T: Decodable>(from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func saveJSON<T: Encodable>(_ value: T, to url: URL) {
        do {
            try FinderPlusPaths.ensureDirectoryExists()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(value)
            try data.write(to: url, options: [.atomic])
        } catch {
            // Best-effort non-blocking user preferences write
        }
    }
}
