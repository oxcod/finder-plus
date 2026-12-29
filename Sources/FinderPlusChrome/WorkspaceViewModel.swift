import Foundation
import AppKit
import SwiftUI
import Observation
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
        let megabytes = Double(bytes) / 1_048_576.0
        return String(format: "RAM: %.1f MB", megabytes)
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

public struct PermanentDeleteRequest: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let urls: [URL]
    public let totalBytes: Int64

    public init(urls: [URL], totalBytes: Int64) {
        self.urls = urls
        self.totalBytes = totalBytes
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
            if settings.calculateFolderSizesAutomatically && !oldValue.calculateFolderSizesAutomatically {
                for slot in layout.visibleSlots {
                    startFolderSizeStream(for: slot, forceRefresh: false)
                }
            }
            onSettingsChanged?(settings)
        }
    }

    public var systemIsDark: Bool = true

    public var theme: ThemePalette {
        ThemeTokens.palette(for: settings.appearanceMode, systemIsDark: systemIsDark)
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

    // MARK: Clipboard (`Cmd+C` / `Cmd+X` / `Cmd+V` + `NSPasteboard.general` Interop)
    public var clipboardOperation: ClipboardOperation?
    private var lastWrittenPasteboardChangeCount: Int = -1

    // MARK: Command Palette & Everything Search (`0ms` `Cmd+K` / `Cmd+F`)
    public var isCommandPalettePresented: Bool = false
    public var commandPaletteTab: CommandPaletteTab = .commands
    public var commandPaletteQuery: String = ""
    public var searchMode: SearchMode = .filename
    public var searchScopeSelection: SearchScopeChoice = .currentFolder
    public var searchResults: [SearchResult] = []
    public var isSearching: Bool = false

    // MARK: Power Modals, Popovers, Progress HUD & Status Bar
    public var activeConflict: FileConflict?
    public var batchRenameRequest: BatchRenameRequest?
    public var newItemRequest: NewItemSheetRequest?
    public var fileInfoRequest: FileInfoRequest?
    public var permanentDeleteRequest: PermanentDeleteRequest?
    public var isSettingsPresented: Bool = false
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

    // MARK: Internal Tasks & Persistence Tables
    @ObservationIgnored private var directoryViewStore: [String: DirectoryViewSettings] = [:]
    @ObservationIgnored private var scanTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var folderSizeTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var gitTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var watchTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var watchedDirectoryBySlot: [PaneSlot: URL] = [:]
    @ObservationIgnored private var watchDebounceTasks: [PaneSlot: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingRevealBySlot: [PaneSlot: Set<URL>] = [:]
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var volumeStreamTask: Task<Void, Never>?
    @ObservationIgnored private var shelfStreamTask: Task<Void, Never>?
    @ObservationIgnored private var memorySamplerTask: Task<Void, Never>?
    @ObservationIgnored private var statusClearTask: Task<Void, Never>?
    @ObservationIgnored private var toastClearTask: Task<Void, Never>?
    @ObservationIgnored private var progressClearTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncNavigating: Bool = false
    @ObservationIgnored private var hasStartedLifecycle: Bool = false

    // Merge-First Conflict Continuation Queue
    @ObservationIgnored private var activeConflictContinuation: CheckedContinuation<ConflictDecision, Never>?
    @ObservationIgnored private var queuedConflicts: [(FileConflict, CheckedContinuation<ConflictDecision, Never>)] = []
    @ObservationIgnored private var stickyDirectoryConflictResolution: ConflictResolution?
    @ObservationIgnored private var stickyFileConflictResolution: ConflictResolution?

    public enum SearchScopeChoice: String, Sendable, CaseIterable, Identifiable {
        case currentFolder = "Current Folder"
        case home = "Home"
        case allVolumes = "All Volumes"

        public var id: String { rawValue }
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
            if exists && !isDir.boolValue {
                dirURL = candidateURL.deletingLastPathComponent().standardizedFileURL
                pendingRevealBySlot[slot] = [candidateURL]
            } else {
                dirURL = candidateURL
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
            if let cols = savedDirView?.columns {
                paneStates[slot]?.columns = cols
            }
        }
    }

    // MARK: - Lifecycle Startup & Shutdown

    public func startIfNeeded() {
        guard !hasStartedLifecycle else { return }
        hasStartedLifecycle = true

        refreshSystemAppearanceFlag()
        applyAppearanceToApplication()

        if !FileManager.default.fileExists(atPath: FinderPlusPaths.settingsFileURL.path) {
            persistSettings()
        }

        // Start live streams & initial data hydration
        Task { [weak self] in
            guard let self else { return }
            self.detectedApps = await self.services.externalApps.detectInstalledApps()
            self.volumes = await self.services.volumes.listVolumes()
            self.shelfItems = await self.services.shelf.items()
            self.finderReplacementStatus = await self.services.systemIntegration.currentStatus()
            self.operationHistory = await self.services.fileOperations.operationHistory()
        }

        volumeStreamTask = Task { [weak self] in
            guard let self else { return }
            for await updatedVolumes in self.services.volumes.observeVolumes() {
                guard !Task.isCancelled else { break }
                self.volumes = updatedVolumes
            }
        }

        shelfStreamTask = Task { [weak self] in
            guard let self else { return }
            for await items in self.services.shelf.observeItems() {
                guard !Task.isCancelled else { break }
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
        for task in folderSizeTasks.values { task.cancel() }
        for task in gitTasks.values { task.cancel() }
        for task in watchTasks.values { task.cancel() }
        for task in watchDebounceTasks.values { task.cancel() }
        searchTask?.cancel()
        volumeStreamTask?.cancel()
        shelfStreamTask?.cancel()
        memorySamplerTask?.cancel()
        statusClearTask?.cancel()
        toastClearTask?.cancel()
        progressClearTask?.cancel()
        Task {
            await services.watcher.stopAll()
        }
    }

    public func refreshSystemAppearanceFlag() {
        if let app = NSApp {
            let match = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            systemIsDark = (match != .aqua)
        }
    }

    public func applyAppearanceToApplication() {
        guard let app = NSApp else { return }
        switch settings.appearanceMode {
        case .dark:
            app.appearance = NSAppearance(named: .darkAqua)
        case .light:
            app.appearance = NSAppearance(named: .aqua)
        case .system:
            app.appearance = nil
        }
        refreshSystemAppearanceFlag()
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

    // MARK: - Multi-Pane Layout & Focus (`0ms` Transitions)

    public func setLayout(_ newLayout: PaneLayout) {
        guard layout != newLayout else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let previousSlots = Set(layout.visibleSlots)
            layout = newLayout
            if !newLayout.visibleSlots.contains(activeSlot) {
                activeSlot = newLayout.visibleSlots.first ?? .primary
            }
            for slot in newLayout.visibleSlots where !previousSlots.contains(slot) {
                // Seed newly revealed pane from active pane directory if still untouched
                if (paneStates[slot]?.rawItems.isEmpty ?? true) {
                    reloadDirectory(in: slot, preserveSelection: true)
                }
            }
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

    public func createNewTab(in slot: PaneSlot? = nil, directoryURL: URL? = nil, selectNewTab: Bool = true) {
        let targetSlot = slot ?? activeSlot
        let baseTab = activeTab(for: targetSlot)
        let dir = (directoryURL ?? baseTab.directoryURL).standardizedFileURL
        let savedView = directoryViewStore[dir.path]

        let newTab = PaneTabModel(
            directoryURL: dir,
            viewMode: savedView?.viewMode ?? baseTab.viewMode,
            sortDescriptor: savedView?.sortDescriptor ?? baseTab.sortDescriptor
        )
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
            applyStoredColumns(for: dir, in: targetSlot)
            reloadDirectory(in: targetSlot, preserveSelection: false)
        }
    }

    public func closeTab(id: UUID? = nil, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        guard var list = tabsBySlot[targetSlot] else { return }
        if list.count <= 1 {
            // If closing last tab in a secondary pane, collapse or reset cleanly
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
            showTransientStatus("Tab is pinned — unpin before closing with ⌘W")
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            list.remove(at: removeIdx)
            tabsBySlot[targetSlot] = list
            let currentIdx = activeTabIndexBySlot[targetSlot] ?? 0
            let nextIdx = min(max(0, currentIdx >= removeIdx ? currentIdx - 1 : currentIdx), list.count - 1)
            activeTabIndexBySlot[targetSlot] = nextIdx
        }
        applyStoredColumns(for: activeTab(for: targetSlot).directoryURL, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: true)
    }

    public func selectTab(id: UUID, in slot: PaneSlot) {
        guard let list = tabsBySlot[slot],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            activeSlot = slot
            isEditingAddressBar = false
            guard activeTabIndexBySlot[slot] != idx else { return }
            activeTabIndexBySlot[slot] = idx
        }
        applyStoredColumns(for: activeTab(for: slot).directoryURL, in: slot)
        reloadDirectory(in: slot, preserveSelection: true)
    }

    public func selectNextTabInActivePane() {
        let list = tabs(for: activeSlot)
        guard list.count > 1 else { return }
        let nextIdx = (activeTabIndex(for: activeSlot) + 1) % list.count
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            activeTabIndexBySlot[activeSlot] = nextIdx
        }
        applyStoredColumns(for: activeTab(for: activeSlot).directoryURL, in: activeSlot)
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
        tabsBySlot[slot] = filtered
        activeTabIndexBySlot[slot] = filtered.firstIndex(where: { $0.id == id }) ?? 0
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
            // Destination is a file: open parent folder and select/scroll to the file!
            let parent = standardized.deletingLastPathComponent().standardizedFileURL
            navigate(to: parent, in: targetSlot, inNewTab: inNewTab, revealTargets: [standardized])
            return
        }

        if inNewTab {
            if !revealTargets.isEmpty {
                pendingRevealBySlot[targetSlot] = revealTargets
            }
            createNewTab(in: targetSlot, directoryURL: standardized, selectNewTab: true)
            return
        }

        let previousDir = activeTab(for: targetSlot).directoryURL
        isEditingAddressBar = false
        paneStates[targetSlot]?.inlineRenameTargetURL = nil

        if !revealTargets.isEmpty {
            pendingRevealBySlot[targetSlot] = revealTargets
        }

        if previousDir == standardized {
            if !revealTargets.isEmpty {
                applyRevealTargets(revealTargets, in: targetSlot)
            } else {
                reloadDirectory(in: targetSlot, preserveSelection: true)
            }
            return
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            mutateActiveTab(in: targetSlot) { tab in
                tab.navigate(to: standardized)
                if let saved = directoryViewStore[standardized.path] {
                    tab.viewMode = saved.viewMode
                    tab.sortDescriptor = saved.sortDescriptor
                }
            }
        }
        applyStoredColumns(for: standardized, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: true)

        // Dual/Multi-Pane Sync Browsing propagation
        if syncBrowsingEnabled && !isSyncNavigating && layout.paneCount >= 2 {
            propagateSyncNavigation(from: previousDir, to: standardized, originSlot: targetSlot)
        }
    }

    public func navigateBack(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        var moved = false
        let oldDir = activeTab(for: targetSlot).directoryURL
        mutateActiveTab(in: targetSlot) { tab in
            moved = tab.goBack()
        }
        guard moved else { return }
        let newDir = activeTab(for: targetSlot).directoryURL
        applyStoredColumns(for: newDir, in: targetSlot)
        reloadDirectory(in: targetSlot, preserveSelection: false)
        if syncBrowsingEnabled && !isSyncNavigating && layout.paneCount >= 2 {
            propagateSyncNavigation(from: oldDir, to: newDir, originSlot: targetSlot)
        }
    }

    public func navigateForward(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        var moved = false
        let oldDir = activeTab(for: targetSlot).directoryURL
        mutateActiveTab(in: targetSlot) { tab in
            moved = tab.goForward()
        }
        guard moved else { return }
        let newDir = activeTab(for: targetSlot).directoryURL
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
                // Ascended one level
                if siblingDir.path != "/" {
                    targetSiblingURL = siblingDir.deletingLastPathComponent().standardizedFileURL
                }
            } else if newPath.hasPrefix(oldPath == "/" ? "/" : oldPath + "/") {
                // Descended into relative child path
                let relative = String(newPath.dropFirst(oldPath == "/" ? 1 : oldPath.count + 1))
                let candidate = siblingDir.appendingPathComponent(relative, isDirectory: true).standardizedFileURL
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    targetSiblingURL = candidate
                }
            }

            if let targetSiblingURL, targetSiblingURL != siblingDir {
                mutateActiveTab(in: siblingSlot) { tab in
                    tab.navigate(to: targetSiblingURL)
                }
                applyStoredColumns(for: targetSiblingURL, in: siblingSlot)
                reloadDirectory(in: siblingSlot, preserveSelection: true)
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

        // Group files by parent directory for Reveal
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
        let firstTarget = targets.first
        mutateActiveTab(in: slot) { tab in
            tab.selectedURLs = targets
            tab.focusedURL = firstTarget
        }
        paneStates[slot]?.scrollToURL = firstTarget
        QuickLookPanelBridge.shared.updateSelection(Array(targets))
    }

    // MARK: - Full Async Reactive Directory Pipeline

    public func reloadDirectory(in slot: PaneSlot? = nil, preserveSelection: Bool = true) {
        let targetSlot = slot ?? activeSlot
        let tab = activeTab(for: targetSlot)
        let directoryURL = tab.directoryURL.standardizedFileURL

        scanTasks[targetSlot]?.cancel()
        folderSizeTasks[targetSlot]?.cancel()
        gitTasks[targetSlot]?.cancel()

        paneStates[targetSlot, default: PaneRuntimeState()].isLoading = true
        paneStates[targetSlot]?.errorMessage = nil

        ensureDirectoryWatcher(for: directoryURL, in: targetSlot)

        scanTasks[targetSlot] = Task { [weak self] in
            guard let self else { return }
            do {
                // Always scan with `includeHidden: true` so Status Bar knows exact hidden count
                // and `Cmd+Shift+.` toggles hidden visibility in `0ms` with ZERO disk re-scan!
                let snapshot = try await self.services.scanner.scanDirectory(
                    at: directoryURL,
                    includeHidden: true
                )
                guard !Task.isCancelled else { return }
                guard self.activeTab(for: targetSlot).directoryURL.standardizedFileURL == directoryURL else { return }

                var state = self.paneStates[targetSlot] ?? PaneRuntimeState()
                state.rawItems = snapshot.items
                state.scanDurationMicroseconds = snapshot.scanDurationMicroseconds
                state.isLoading = false

                // Prune stale folder size entries not in this directory
                let currentURLs = Set(snapshot.items.map(\.url))
                state.folderSizes = state.folderSizes.filter { currentURLs.contains($0.key) }
                if let renameURL = state.inlineRenameTargetURL, !currentURLs.contains(renameURL) {
                    state.inlineRenameTargetURL = nil
                }

                self.paneStates[targetSlot] = state
                self.recomputeDisplayedItems(in: targetSlot)

                // Reconcile selection / reveal targets / `lastExitedChildURL`
                let currentTabNow = self.activeTab(for: targetSlot)
                if let pending = self.pendingRevealBySlot.removeValue(forKey: targetSlot), !pending.isEmpty {
                    let valid = pending.intersection(currentURLs)
                    let target = valid.first ?? pending.first
                    self.mutateActiveTab(in: targetSlot) { t in
                        t.selectedURLs = valid.isEmpty ? pending : valid
                        t.focusedURL = target
                    }
                    self.paneStates[targetSlot]?.scrollToURL = target
                } else if let exitedChild = currentTabNow.lastExitedChildURL, currentURLs.contains(exitedChild) {
                    self.mutateActiveTab(in: targetSlot) { t in
                        t.selectedURLs = [exitedChild]
                        t.focusedURL = exitedChild
                        t.lastExitedChildURL = nil
                    }
                    self.paneStates[targetSlot]?.scrollToURL = exitedChild
                } else if preserveSelection {
                    let validSelected = currentTabNow.selectedURLs.intersection(currentURLs)
                    let validFocused = currentTabNow.focusedURL.flatMap { currentURLs.contains($0) ? $0 : nil }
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

                // Enrich Git badges asynchronously
                if self.settings.showGitStatusBadges {
                    self.startGitStatusEnrichment(for: directoryURL, in: targetSlot)
                }

                // Stream async recursive folder sizes asynchronously
                if self.settings.calculateFolderSizesAutomatically {
                    self.startFolderSizeStream(for: targetSlot, forceRefresh: false)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.paneStates[targetSlot]?.isLoading = false
                self.paneStates[targetSlot]?.errorMessage = error.localizedDescription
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
        let gitMap = state.gitStatus?.fileStatuses ?? [:]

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

            // Apply Finder tag filter if selected in Sidebar
            if let tagFilter = activeTagFilter {
                let matchesTag = item.finderTags.contains { tag in
                    if tagFilter.color != .none {
                        return tag.color == tagFilter.color
                    }
                    return tag.name.caseInsensitiveCompare(tagFilter.name) == .orderedSame
                }
                if !matchesTag { continue }
            }

            // Apply instant inline filter
            if !filterLower.isEmpty {
                if !Self.fuzzyOrSubstringMatches(name: item.name, queryLower: filterLower) {
                    continue
                }
            }

            // Apply `0.45` alpha Cut pending state across ALL panes!
            item.cutState = cutSet.contains(item.url.standardizedFileURL) ? .cutPending : .normal

            // Enrich Git badge (direct file match or aggregated descendant status for directories)
            if settings.showGitStatusBadges, !gitMap.isEmpty {
                if let direct = gitMap[item.url.standardizedFileURL] {
                    item.gitStatus = direct
                } else if item.isDirectory {
                    let prefix = item.url.standardizedFileURL.path + "/"
                    var bestStatus: GitFileStatus?
                    for (changedURL, status) in gitMap where changedURL.path.hasPrefix(prefix) {
                        if let currentBest = bestStatus {
                            if status < currentBest { bestStatus = status }
                        } else {
                            bestStatus = status
                        }
                    }
                    if let bestStatus {
                        item.gitStatus = bestStatus
                    }
                }
            }

            // Apply calculated folder size if available
            if item.isDirectory, let sizeBytes = state.folderSizes[item.url]?.logicalBytes {
                item.size = sizeBytes
            }

            if item.size > maxBytes {
                maxBytes = item.size
            }

            working.append(item)
        }

        // Re-normalize folder size proportions against `maxSiblingLogicalBytes`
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
    }

    private static func fuzzyOrSubstringMatches(name: String, queryLower: String) -> Bool {
        let lowerName = name.lowercased()
        if lowerName.contains(queryLower) { return true }
        // Subsequence fuzzy fallback
        var qIdx = queryLower.startIndex
        for ch in lowerName {
            if ch == queryLower[qIdx] {
                qIdx = queryLower.index(after: qIdx)
                if qIdx == queryLower.endIndex { return true }
            }
        }
        return false
    }

    private func startGitStatusEnrichment(for directoryURL: URL, in slot: PaneSlot) {
        gitTasks[slot]?.cancel()
        gitTasks[slot] = Task { [weak self] in
            guard let self else { return }
            let status = await self.services.gitStatus.statusSummary(for: directoryURL)
            guard !Task.isCancelled else { return }
            guard self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else { return }
            self.paneStates[slot]?.gitStatus = status
            self.recomputeDisplayedItems(in: slot)
        }
    }

    public func startFolderSizeStream(for slot: PaneSlot? = nil, forceRefresh: Bool = false) {
        let targetSlot = slot ?? activeSlot
        folderSizeTasks[targetSlot]?.cancel()

        guard let state = paneStates[targetSlot] else { return }
        let directoryURL = activeTab(for: targetSlot).directoryURL.standardizedFileURL
        let folderURLs = state.displayedItems
            .filter { $0.isDirectory && !$0.isPackage }
            .map(\.url)
        guard !folderURLs.isEmpty else { return }

        let maxHint = state.maxSiblingLogicalBytes

        folderSizeTasks[targetSlot] = Task { [weak self] in
            guard let self else { return }
            if forceRefresh {
                for url in folderURLs {
                    await self.services.folderSizes.invalidate(at: url)
                }
            }
            let stream = self.services.folderSizes.streamFolderSizes(
                for: folderURLs,
                maxSiblingHint: maxHint
            )
            for await (folderURL, sizeState) in stream {
                guard !Task.isCancelled else { break }
                guard self.activeTab(for: targetSlot).directoryURL.standardizedFileURL == directoryURL else { break }
                let currentMax = max(
                    self.paneStates[targetSlot]?.maxSiblingLogicalBytes ?? 0,
                    sizeState.logicalBytes ?? 0
                )
                self.paneStates[targetSlot]?.folderSizes[folderURL] = sizeState.withMaxSibling(
                    currentMax,
                    logarithmic: self.settings.logarithmicFolderSizeBars
                )
                self.recomputeDisplayedItems(in: targetSlot)
            }
        }
    }

    public func calculateAllFolderSizesNow() {
        startFolderSizeStream(for: activeSlot, forceRefresh: true)
        showTransientStatus("Calculating folder sizes…")
    }

    private func ensureDirectoryWatcher(for directoryURL: URL, in slot: PaneSlot) {
        let standardized = directoryURL.standardizedFileURL
        if watchedDirectoryBySlot[slot] == standardized, watchTasks[slot] != nil {
            return
        }
        watchTasks[slot]?.cancel()
        watchDebounceTasks[slot]?.cancel()
        if let previous = watchedDirectoryBySlot[slot], previous != standardized {
            let stillWatchedElsewhere = layout.visibleSlots.contains { other in
                other != slot && watchedDirectoryBySlot[other] == previous
            }
            if !stillWatchedElsewhere {
                Task { [services] in
                    await services.watcher.stopWatching(directory: previous)
                }
            }
        }
        watchedDirectoryBySlot[slot] = standardized

        watchTasks[slot] = Task { [weak self] in
            guard let self else { return }
            let stream = self.services.watcher.watch(directory: standardized)
            for await event in stream {
                guard !Task.isCancelled else { break }
                self.scheduleDebouncedAutoReload(for: slot, directoryURL: standardized, event: event)
            }
        }
    }

    private func scheduleDebouncedAutoReload(
        for slot: PaneSlot,
        directoryURL: URL,
        event: DirectoryChangeEvent
    ) {
        watchDebounceTasks[slot]?.cancel()
        watchDebounceTasks[slot] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self, !Task.isCancelled else { return }
            guard self.activeTab(for: slot).directoryURL.standardizedFileURL == directoryURL else { return }
            await self.services.gitStatus.invalidate(for: directoryURL)
            for url in event.affectedURLs {
                await self.services.folderSizes.invalidate(at: url)
            }
            self.reloadDirectory(in: slot, preserveSelection: true)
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
        showTransientStatus("Saved workspace “\(trimmed)”")
    }

    public func activateSavedWorkspace(_ workspace: SavedWorkspace) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            layout = workspace.layout
            syncBrowsingEnabled = workspace.syncBrowsingEnabled
            for (slot, savedTabs) in workspace.tabsBySlot where !savedTabs.isEmpty {
                tabsBySlot[slot] = savedTabs
                activeTabIndexBySlot[slot] = 0
            }
            activeSlot = workspace.layout.visibleSlots.contains(workspace.activeSlot)
                ? workspace.activeSlot
                : (workspace.layout.visibleSlots.first ?? .primary)
        }
        for slot in layout.visibleSlots {
            applyStoredColumns(for: activeTab(for: slot).directoryURL, in: slot)
            reloadDirectory(in: slot, preserveSelection: true)
        }
        showTransientStatus("Loaded workspace “\(workspace.name)”")
    }

    public func deleteSavedWorkspace(_ workspace: SavedWorkspace) {
        savedWorkspaces.removeAll { $0.id == workspace.id }
        Self.saveJSON(savedWorkspaces, to: FinderPlusPaths.workspacesFileURL)
    }

    public func pinFavoriteFolder(_ url: URL) {
        let standardized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir),
              isDir.boolValue else { return }

        let allDefaultPaths = Set(SidebarItem.defaultFavorites().compactMap { $0.url?.standardizedFileURL.path })
        let existingCustomPaths = Set(customFavorites.compactMap { $0.url?.standardizedFileURL.path })
        guard !allDefaultPaths.contains(standardized.path),
              !existingCustomPaths.contains(standardized.path) else {
            showTransientStatus("“\(standardized.lastPathComponent)” is already in Favorites")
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
        showTransientStatus("Pinned “\(item.title)” to Favorites")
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
            showTransientStatus("Path does not exist: \(resolved.path)")
        }
    }

    // MARK: - True `Cmd+X` Cut, `Cmd+C` Copy & Bi-Directional `NSPasteboard` Sync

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
        lastWrittenPasteboardChangeCount = pb.changeCount

        recomputeAllVisiblePanes()
        let verb = mode == .cut ? "Cut" : "Copied"
        showTransientStatus("\(verb) \(cleaned.count) item\(cleaned.count == 1 ? "" : "s")")
    }

    public func copySelectedItems() {
        let urls = Array(currentTab.selectedURLs)
        setClipboard(mode: .copy, urls: urls)
    }

    public func cutSelectedItems() {
        let urls = Array(currentTab.selectedURLs)
        setClipboard(mode: .cut, urls: urls)
    }

    public func cancelCut() {
        guard clipboardOperation?.isCut == true else { return }
        clipboardOperation = nil
        recomputeAllVisiblePanes()
        showTransientStatus("Cancelled cut")
    }

    private func activeCutURLSet() -> Set<URL> {
        let pb = NSPasteboard.general
        if lastWrittenPasteboardChangeCount != -1 && pb.changeCount != lastWrittenPasteboardChangeCount {
            // External app wrote to pasteboard after our cut -> clear stale cut dimming
            return []
        }
        return clipboardOperation?.cutURLSet ?? []
    }

    private func resolvePasteboardClipboardOperation(forceMove: Bool) -> ClipboardOperation? {
        let pb = NSPasteboard.general
        let customType = NSPasteboard.PasteboardType(ClipboardOperation.pasteboardTypeName)

        if pb.changeCount == lastWrittenPasteboardChangeCount, let op = clipboardOperation {
            return forceMove ? .cut(op.sourceURLs) : op
        }

        if let data = pb.data(forType: customType),
           let decoded = try? JSONDecoder().decode(ClipboardOperation.self, from: data),
           !decoded.sourceURLs.isEmpty {
            return forceMove ? .cut(decoded.sourceURLs) : decoded
        }

        let externalURLs = (pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL])?.map(\.standardizedFileURL) ?? []

        guard !externalURLs.isEmpty else { return nil }
        return forceMove ? .cut(externalURLs) : .copy(externalURLs)
    }

    public func pasteIntoDirectory(_ destinationDirectory: URL? = nil, forceMove: Bool = false) {
        let targetDir = (destinationDirectory ?? currentDirectoryURL).standardizedFileURL
        guard let op = resolvePasteboardClipboardOperation(forceMove: forceMove) else {
            showTransientStatus("Clipboard has no files to paste")
            return
        }

        resetStickyConflictDecisions()
        let conflictHandler = makeConflictHandler()
        let progressHandler = makeProgressHandler()

        Task { [weak self] in
            guard let self else { return }
            do {
                let results = try await self.services.fileOperations.executePaste(
                    op,
                    into: targetDir,
                    conflictHandler: conflictHandler,
                    progressHandler: progressHandler
                )
                if op.isCut {
                    self.clipboardOperation = nil
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    self.lastWrittenPasteboardChangeCount = pb.changeCount
                }
                self.finishOperationProgress()
                await self.refreshHistoryAndVisiblePanes(selecting: Set(results), inDirectory: targetDir)
                let verb = op.isCut ? "Moved" : "Pasted"
                self.showTransientStatus("\(verb) \(results.count) item\(results.count == 1 ? "" : "s")")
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
        let target = url ?? activeTab(for: targetSlot).focusedURL ?? activeTab(for: targetSlot).selectedURLs.first
        guard let target else { return }
        paneStates[targetSlot]?.inlineRenameTargetURL = target
    }

    public func cancelInlineRename(in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        paneStates[targetSlot]?.inlineRenameTargetURL = nil
    }

    public func commitInlineRename(url: URL, newName: String, in slot: PaneSlot? = nil) {
        let targetSlot = slot ?? activeSlot
        paneStates[targetSlot]?.inlineRenameTargetURL = nil
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != url.lastPathComponent else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let renamedURL = try await self.services.fileOperations.renameItem(at: url, to: trimmed)
                await self.refreshHistoryAndVisiblePanes(
                    selecting: [renamedURL],
                    inDirectory: renamedURL.deletingLastPathComponent()
                )
                self.showTransientStatus("Renamed to “\(trimmed)”")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func handleDrop(urls: [URL], into targetDirectory: URL, copyInsteadOfMove: Bool) {
        let cleaned = urls.map(\.standardizedFileURL).filter {
            $0 != targetDirectory.standardizedFileURL
                && $0.deletingLastPathComponent().standardizedFileURL != targetDirectory.standardizedFileURL
        }
        guard !cleaned.isEmpty else { return }

        resetStickyConflictDecisions()
        let conflictHandler = makeConflictHandler()
        let progressHandler = makeProgressHandler()

        Task { [weak self] in
            guard let self else { return }
            do {
                let results: [URL]
                if copyInsteadOfMove {
                    results = try await self.services.fileOperations.copyItems(
                        from: cleaned,
                        to: targetDirectory,
                        conflictHandler: conflictHandler,
                        progressHandler: progressHandler
                    )
                } else {
                    results = try await self.services.fileOperations.moveItems(
                        from: cleaned,
                        to: targetDirectory,
                        conflictHandler: conflictHandler,
                        progressHandler: progressHandler
                    )
                }
                self.finishOperationProgress()
                await self.refreshHistoryAndVisiblePanes(selecting: Set(results), inDirectory: targetDirectory)
                self.showTransientStatus(
                    "\(copyInsteadOfMove ? "Copied" : "Moved") \(results.count) item\(results.count == 1 ? "" : "s")"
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
            // Instant creation from submenu + immediate inline stem rename!
            createItemNow(
                named: disambiguatedName(base: template.defaultFilename, in: dir),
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
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let createdURL: URL
                if isFolder {
                    createdURL = try await self.services.fileOperations.createFolder(
                        named: trimmed,
                        in: directoryURL
                    )
                } else {
                    let chosen = template ?? NewFileTemplate.builtInTemplates[0]
                    createdURL = try await self.services.fileOperations.createFile(
                        named: trimmed,
                        template: chosen,
                        in: directoryURL
                    )
                }
                await self.refreshHistoryAndVisiblePanes(selecting: [createdURL], inDirectory: directoryURL)
                if beginInlineRename && self.currentDirectoryURL == directoryURL.standardizedFileURL {
                    try? await Task.sleep(for: .milliseconds(30))
                    self.startInlineRename(for: createdURL, in: self.activeSlot)
                }
                self.showTransientStatus("Created “\(createdURL.lastPathComponent)”")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    private func disambiguatedName(base: String, in directory: URL) -> String {
        let fm = FileManager.default
        var candidate = base
        if !fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            return candidate
        }
        let split = FileItem.splitFilename(base)
        var counter = 2
        while counter < 1000 {
            candidate = split.ext.isEmpty
                ? "\(split.stem) \(counter)"
                : "\(split.stem) \(counter).\(split.ext)"
            if !fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
                return candidate
            }
            counter += 1
        }
        return base
    }

    public func duplicateItems(_ urls: [URL]? = nil) {
        let targets = urls ?? Array(currentTab.selectedURLs)
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await self.services.fileOperations.duplicateItems(at: targets)
                await self.refreshHistoryAndVisiblePanes(
                    selecting: Set(created),
                    inDirectory: created.first?.deletingLastPathComponent()
                )
                self.showTransientStatus("Duplicated \(created.count) item\(created.count == 1 ? "" : "s")")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func requestBatchRename(_ items: [FileItem]? = nil) {
        let targets = items ?? selectedItemsInActivePane
        guard !targets.isEmpty else {
            showTransientStatus("Select items to batch rename")
            return
        }
        batchRenameRequest = BatchRenameRequest(items: targets)
    }

    public func moveToTrash(_ urls: [URL]? = nil) {
        let targets = urls ?? Array(currentTab.selectedURLs)
        guard !targets.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let trashed = try await self.services.fileOperations.trashItems(at: targets)
                await self.refreshHistoryAndVisiblePanes(selecting: [], inDirectory: nil, showUndoToast: true)
                self.showTransientStatus("Moved \(trashed.count) item\(trashed.count == 1 ? "" : "s") to Trash")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func requestPermanentDelete(_ urls: [URL]? = nil) {
        let targets = urls ?? Array(currentTab.selectedURLs)
        guard !targets.isEmpty else { return }
        if !settings.confirmPermanentDelete {
            confirmPermanentDelete(targets)
            return
        }
        let itemMap = Dictionary(uniqueKeysWithValues: currentPaneState.displayedItems.map { ($0.url, $0.size) })
        let bytes = targets.reduce(Int64(0)) { $0 + (itemMap[$1] ?? 0) }
        permanentDeleteRequest = PermanentDeleteRequest(urls: targets, totalBytes: bytes)
    }

    public func confirmPermanentDelete(_ urls: [URL]) {
        permanentDeleteRequest = nil
        guard !urls.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.fileOperations.deletePermanently(at: urls)
                await self.refreshHistoryAndVisiblePanes(selecting: [], inDirectory: nil)
                self.showTransientStatus("Permanently deleted \(urls.count) item\(urls.count == 1 ? "" : "s")")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func undoLastOperation() {
        Task { [weak self] in
            guard let self else { return }
            do {
                if let undone = try await self.services.fileOperations.undoLastOperation() {
                    self.undoToastRecord = nil
                    await self.refreshHistoryAndVisiblePanes(
                        selecting: Set(undone.sourceURLs),
                        inDirectory: undone.sourceURLs.first?.deletingLastPathComponent()
                    )
                    self.showTransientStatus("Undid: \(undone.summary)")
                } else {
                    self.showTransientStatus("Nothing to undo")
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
                    count == 0 ? "Zero .DS_Store files found" : "Removed \(count) .DS_Store file\(count == 1 ? "" : "s")"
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
                self.showTransientStatus("Extracted “\(archiveURL.lastPathComponent)”")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func createArchive(from urls: [URL], format: ArchiveFormat, in destinationDirectory: URL? = nil) {
        guard !urls.isEmpty else { return }
        let dir = (destinationDirectory ?? urls[0].deletingLastPathComponent()).standardizedFileURL
        let stem = urls.count == 1
            ? FileItem.splitFilename(urls[0].lastPathComponent).stem
            : "Archive"
        let archiveName = disambiguatedName(base: "\(stem).\(format.fileExtension)", in: dir)
        let destArchiveURL = dir.appendingPathComponent(archiveName)

        Task { [weak self] in
            guard let self else { return }
            do {
                let created = try await self.services.archive.createArchive(
                    from: urls,
                    destinationArchiveURL: destArchiveURL,
                    format: format,
                    stripDSStore: self.settings.stripDSStoreWhenArchiving,
                    progressHandler: nil
                )
                await self.refreshHistoryAndVisiblePanes(selecting: [created], inDirectory: dir)
                self.showTransientStatus("Created archive “\(created.lastPathComponent)”")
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
        let urls = Array(currentTab.selectedURLs)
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
                self.showTransientStatus("Opened in Terminal")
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
                self.showTransientStatus("Opened “\(target.lastPathComponent)” in Editor")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func copyPOSIXPaths(_ urls: [URL]? = nil) {
        let targets: [URL]
        if let urls, !urls.isEmpty {
            targets = urls
        } else if !currentTab.selectedURLs.isEmpty {
            targets = currentPaneState.displayedItems
                .map(\.url)
                .filter { currentTab.selectedURLs.contains($0) }
        } else {
            targets = [currentDirectoryURL]
        }
        let text = targets.map(\.path).joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showTransientStatus(
            targets.count == 1 ? "Copied path: \(targets[0].path)" : "Copied \(targets.count) POSIX paths"
        )
    }

    public func ejectVolume(_ mountPoint: URL) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.services.volumes.ejectVolume(at: mountPoint)
                self.volumes = await self.services.volumes.listVolumes()
                self.showTransientStatus("Ejected “\(mountPoint.lastPathComponent)”")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    // MARK: - Stash Shelf Operations (`Shift+Cmd+S`, `Shift+Cmd+B`)

    public func stageToShelf(_ urls: [URL]? = nil) {
        let targets = urls ?? Array(currentTab.selectedURLs)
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
            self.showTransientStatus("Staged \(targets.count) item\(targets.count == 1 ? "" : "s") on Shelf")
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
        resetStickyConflictDecisions()
        let conflictHandler = makeConflictHandler()
        Task { [weak self] in
            guard let self else { return }
            do {
                let moved = try await self.services.shelf.moveAll(
                    to: dest,
                    using: self.services.fileOperations,
                    conflictHandler: conflictHandler
                )
                self.shelfItems = await self.services.shelf.items()
                await self.refreshHistoryAndVisiblePanes(selecting: Set(moved), inDirectory: dest)
                self.showTransientStatus("Moved \(moved.count) item\(moved.count == 1 ? "" : "s") from Shelf")
            } catch {
                self.showTransientStatus(error.localizedDescription)
            }
        }
    }

    public func copyAllShelfItemsHere() {
        let dest = currentDirectoryURL
        resetStickyConflictDecisions()
        let conflictHandler = makeConflictHandler()
        Task { [weak self] in
            guard let self else { return }
            do {
                let copied = try await self.services.shelf.copyAll(
                    to: dest,
                    using: self.services.fileOperations,
                    conflictHandler: conflictHandler
                )
                await self.refreshHistoryAndVisiblePanes(selecting: Set(copied), inDirectory: dest)
                self.showTransientStatus("Copied \(copied.count) item\(copied.count == 1 ? "" : "s") from Shelf")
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

    public func dismissCommandPalette() {
        searchTask?.cancel()
        isSearching = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isCommandPalettePresented = false
        }
        Task { [services] in
            await services.search.cancelActiveSearches()
        }
    }

    public func triggerLiveSearch() {
        searchTask?.cancel()
        let raw = commandPaletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard commandPaletteTab == .search, !raw.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }

        let root: URL
        let scope: SearchScope
        switch searchScopeSelection {
        case .currentFolder:
            root = currentDirectoryURL
            scope = .currentSubtree
        case .home:
            root = FileManager.default.homeDirectoryForCurrentUser
            scope = .userHome
        case .allVolumes:
            root = URL(fileURLWithPath: "/", isDirectory: true)
            scope = .entireMac
        }

        var parsed = SearchQuery.parseEverythingSyntax(
            raw,
            rootURL: root,
            mode: searchMode,
            scope: scope
        )
        parsed.includeHidden = settings.showHiddenFiles || raw.hasPrefix(".")

        isSearching = true
        searchResults = []

        searchTask = Task { [weak self] in
            guard let self else { return }
            await self.services.search.cancelActiveSearches()
            // Minimal 15ms coalesce so rapid typing doesn't spawn redundant processes
            try? await Task.sleep(for: .milliseconds(15))
            guard !Task.isCancelled else { return }

            do {
                var accumulated: [SearchResult] = []
                for try await batch in self.services.search.search(parsed) {
                    guard !Task.isCancelled else { break }
                    accumulated.append(contentsOf: batch)
                    if accumulated.count > parsed.maxResults {
                        accumulated = Array(accumulated.prefix(parsed.maxResults))
                    }
                    self.searchResults = accumulated
                    if accumulated.count >= parsed.maxResults {
                        break
                    }
                }
                if !Task.isCancelled {
                    self.isSearching = false
                }
            } catch {
                if !Task.isCancelled {
                    self.isSearching = false
                }
            }
        }
    }

    public func executeShortcutAction(_ action: ShortcutActionID) {
        switch action {
        case .openOrEnter:
            openItems(Array(currentTab.selectedURLs))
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

    // MARK: - Merge-First Async Continuation Conflict Resolution

    private func resetStickyConflictDecisions() {
        stickyDirectoryConflictResolution = nil
        stickyFileConflictResolution = nil
    }

    public func makeConflictHandler() -> ConflictHandler {
        return { [weak self] conflict in
            guard let self else {
                return ConflictDecision(resolution: conflict.defaultResolution, applyToAll: false)
            }
            return await self.promptForConflict(conflict)
        }
    }

    public func promptForConflict(_ conflict: FileConflict) async -> ConflictDecision {
        if conflict.isDirectoryConflict, let sticky = stickyDirectoryConflictResolution {
            return ConflictDecision(resolution: sticky, applyToAll: true)
        }
        if !conflict.isDirectoryConflict, let sticky = stickyFileConflictResolution {
            return ConflictDecision(resolution: sticky, applyToAll: true)
        }

        return await withCheckedContinuation { continuation in
            if activeConflict == nil && activeConflictContinuation == nil {
                activeConflict = conflict
                activeConflictContinuation = continuation
            } else {
                queuedConflicts.append((conflict, continuation))
            }
        }
    }

    public func resolveActiveConflict(resolution: ConflictResolution, applyToAll: Bool) {
        guard let conflict = activeConflict,
              let continuation = activeConflictContinuation else { return }

        if applyToAll {
            if conflict.isDirectoryConflict {
                stickyDirectoryConflictResolution = resolution
            } else {
                stickyFileConflictResolution = resolution
            }
        }

        activeConflict = nil
        activeConflictContinuation = nil
        continuation.resume(returning: ConflictDecision(resolution: resolution, applyToAll: applyToAll))

        // Drain or present next queued conflict
        while !queuedConflicts.isEmpty {
            let (nextConflict, nextCont) = queuedConflicts.removeFirst()
            if nextConflict.isDirectoryConflict, let sticky = stickyDirectoryConflictResolution {
                nextCont.resume(returning: ConflictDecision(resolution: sticky, applyToAll: true))
                continue
            }
            if !nextConflict.isDirectoryConflict, let sticky = stickyFileConflictResolution {
                nextCont.resume(returning: ConflictDecision(resolution: sticky, applyToAll: true))
                continue
            }
            activeConflict = nextConflict
            activeConflictContinuation = nextCont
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
                self.showTransientStatus("FinderPlus activated as default macOS file manager")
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
                self.showTransientStatus("Restored Apple Finder as default file manager")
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
                self.showTransientStatus("Installed fp CLI: \(summary)")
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
            if let targetDirStandardized,
               activeTab(for: slot).directoryURL.standardizedFileURL == targetDirStandardized,
               !selectedURLs.isEmpty {
                pendingRevealBySlot[slot] = selectedURLs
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
