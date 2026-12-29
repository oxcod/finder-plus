import Foundation
import AppKit
import SwiftUI

// MARK: - Zero-.DS_Store Application Support Paths

/// FinderPlus NEVER writes `.DS_Store` anywhere on disk.
/// All preferences, directory view states, workspaces, shelf items, and Finder-replacement backups
/// live strictly under `~/Library/Application Support/FinderPlus/`.
public enum FinderPlusPaths {
    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("FinderPlus", isDirectory: true)
    }

    public static var settingsFileURL: URL {
        appSupportDirectory.appendingPathComponent("settings.json")
    }

    public static var directoryViewsFileURL: URL {
        appSupportDirectory.appendingPathComponent("directory-views.json")
    }

    public static var workspacesFileURL: URL {
        appSupportDirectory.appendingPathComponent("workspaces.json")
    }

    public static var shelfFileURL: URL {
        appSupportDirectory.appendingPathComponent("stash-shelf.json")
    }

    public static var operationHistoryFileURL: URL {
        appSupportDirectory.appendingPathComponent("operation-footprints.json")
    }

    public static var systemIntegrationBackupFileURL: URL {
        appSupportDirectory.appendingPathComponent("system-integration-backup.json")
    }

    public static func ensureDirectoryExists() throws {
        try FileManager.default.createDirectory(
            at: appSupportDirectory,
            withIntermediateDirectories: true
        )
    }
}

// MARK: - AppSettings

public enum AppAppearanceMode: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case system
    case dark
    case light

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: "System"
        case .dark: "Dark (Obsidian)"
        case .light: "Light (Studio)"
        }
    }
}

public struct AppSettings: Sendable, Hashable, Codable, Equatable {
    public static let defaultExcludedDirectoryNames: [String] = [
        "node_modules",
        ".git",
        ".cache",
        ".npm",
        ".pnpm-store",
        ".yarn",
        ".bun",
        "__pycache__",
        ".venv",
        "venv",
        ".pytest_cache",
        ".mypy_cache",
        "target",
        ".build",
        ".swiftpm",
        "DerivedData",
        "Pods",
        "dist",
        ".next",
        ".nuxt",
        ".turbo",
        ".parcel-cache",
        ".gradle",
        "CMakeFiles"
    ]

    public var appearanceMode: AppAppearanceMode
    public var rowDensity: RowDensity
    public var defaultViewMode: ViewMode
    public var defaultPaneLayout: PaneLayout

    // Sorting & File Display
    public var showHiddenFiles: Bool
    public var showFileExtensions: Bool
    public var foldersAlwaysOnTop: Bool
    public var naturalNumericSorting: Bool
    public var treatPackagesAsFiles: Bool
    public var showAlternatingRowStripes: Bool

    // Folder Size & Metadata
    public var calculateFolderSizesAutomatically: Bool
    public var showInlineFolderSizeBars: Bool
    public var logarithmicFolderSizeBars: Bool
    public var showGitStatusBadges: Bool
    public var showInspectorSidebar: Bool
    public var showNavigationSidebar: Bool
    public var showStashShelf: Bool

    // Behavior & Safety
    public var singleClickToOpen: Bool
    public var confirmPermanentDelete: Bool
    public var defaultFolderConflictResolution: ConflictResolution
    public var stripDSStoreWhenArchiving: Bool
    public var restoreTabsOnLaunch: Bool
    public var defaultStartDirectoryPath: String

    // Preferred External Tools (auto-populated from KnownExternalAppCatalog on first launch)
    public var preferredTerminalAppID: String
    public var preferredEditorAppID: String

    // System Integration
    public var enableMenuBarHelper: Bool
    public var enableGlobalSummonHotkey: Bool
    public var allowQuittingAppleFinder: Bool
    public var hideAppleFinderDesktopIcons: Bool

    // Localization & Excluded Scan Directories
    public var language: AppLanguage
    public var excludedDirectoryNames: [String]
    public var excludeDirectoriesInSearch: Bool
    public var excludeDirectoriesInFolderSizes: Bool

    public init(
        appearanceMode: AppAppearanceMode = .dark,
        rowDensity: RowDensity = .compact,
        defaultViewMode: ViewMode = .details,
        defaultPaneLayout: PaneLayout = .single,
        showHiddenFiles: Bool = false,
        showFileExtensions: Bool = true,
        foldersAlwaysOnTop: Bool = true,
        naturalNumericSorting: Bool = true,
        treatPackagesAsFiles: Bool = true,
        showAlternatingRowStripes: Bool = false,
        calculateFolderSizesAutomatically: Bool = true,
        showInlineFolderSizeBars: Bool = true,
        logarithmicFolderSizeBars: falseLiteralOrBool = false,
        showGitStatusBadges: Bool = true,
        showInspectorSidebar: Bool = false,
        showNavigationSidebar: Bool = true,
        showStashShelf: Bool = false,
        singleClickToOpen: Bool = false,
        confirmPermanentDelete: Bool = true,
        defaultFolderConflictResolution: ConflictResolution = .merge,
        stripDSStoreWhenArchiving: Bool = true,
        restoreTabsOnLaunch: Bool = true,
        defaultStartDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        preferredTerminalAppID: String = "com.mitchellh.ghostty",
        preferredEditorAppID: String = "com.google.antigravity",
        enableMenuBarHelper: Bool = true,
        enableGlobalSummonHotkey: Bool = true,
        allowQuittingAppleFinder: Bool = false,
        hideAppleFinderDesktopIcons: Bool = false,
        language: AppLanguage = .chineseSimplified,
        excludedDirectoryNames: [String] = AppSettings.defaultExcludedDirectoryNames,
        excludeDirectoriesInSearch: Bool = true,
        excludeDirectoriesInFolderSizes: Bool = true
    ) {
        self.appearanceMode = appearanceMode
        self.rowDensity = rowDensity
        self.defaultViewMode = defaultViewMode
        self.defaultPaneLayout = defaultPaneLayout
        self.showHiddenFiles = showHiddenFiles
        self.showFileExtensions = showFileExtensions
        self.foldersAlwaysOnTop = foldersAlwaysOnTop
        self.naturalNumericSorting = naturalNumericSorting
        self.treatPackagesAsFiles = treatPackagesAsFiles
        self.showAlternatingRowStripes = showAlternatingRowStripes
        self.calculateFolderSizesAutomatically = calculateFolderSizesAutomatically
        self.showInlineFolderSizeBars = showInlineFolderSizeBars
        self.logarithmicFolderSizeBars = logarithmicFolderSizeBars
        self.showGitStatusBadges = showGitStatusBadges
        self.showInspectorSidebar = showInspectorSidebar
        self.showNavigationSidebar = showNavigationSidebar
        self.showStashShelf = showStashShelf
        self.singleClickToOpen = singleClickToOpen
        self.confirmPermanentDelete = confirmPermanentDelete
        self.defaultFolderConflictResolution = defaultFolderConflictResolution
        self.stripDSStoreWhenArchiving = stripDSStoreWhenArchiving
        self.restoreTabsOnLaunch = restoreTabsOnLaunch
        self.defaultStartDirectoryPath = defaultStartDirectoryPath
        self.preferredTerminalAppID = preferredTerminalAppID
        self.preferredEditorAppID = preferredEditorAppID
        self.enableMenuBarHelper = enableMenuBarHelper
        self.enableGlobalSummonHotkey = enableGlobalSummonHotkey
        self.allowQuittingAppleFinder = allowQuittingAppleFinder
        self.hideAppleFinderDesktopIcons = hideAppleFinderDesktopIcons
        self.language = language
        self.excludedDirectoryNames = excludedDirectoryNames
        self.excludeDirectoriesInSearch = excludeDirectoriesInSearch
        self.excludeDirectoriesInFolderSizes = excludeDirectoriesInFolderSizes
    }

    public typealias falseLiteralOrBool = Bool
    public static let `default` = AppSettings()

    /// Trimmed, non-empty directory names configured for exclusion.
    /// Centralized directory-name normalization & exact case-sensitive exclusion matching shared
    /// across `HybridSearchEngine` (`fd`, `rg`, `Spotlight`, native BFS), `DarwinFolderSizeService`,
    /// and all Browser UI `已跳过 / Skipped` badges.
    public static func normalizeExcludedDirectorySet<S: Sequence>(_ names: S) -> Set<String> where S.Element == String {
        var result = Set<String>()
        for raw in names {
            let trimmed = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "." && trimmed != ".." {
                result.insert(trimmed)
            }
        }
        return result
    }

    @inline(__always)
    public static func isExcludedDirectoryName(_ name: String, in normalizedSet: Set<String>) -> Bool {
        !normalizedSet.isEmpty && normalizedSet.contains(name)
    }

    public var normalizedExcludedDirectorySet: Set<String> {
        Self.normalizeExcludedDirectorySet(excludedDirectoryNames)
    }

    /// Active search directory exclusion set respecting `excludeDirectoriesInSearch`.
    public var effectiveSearchExcludedDirectories: Set<String> {
        excludeDirectoriesInSearch ? normalizedExcludedDirectorySet : []
    }

    /// Active folder-size directory exclusion set respecting `excludeDirectoriesInFolderSizes`.
    public var effectiveFolderSizeExcludedDirectories: Set<String> {
        excludeDirectoriesInFolderSizes ? normalizedExcludedDirectorySet : []
    }

    private enum CodingKeys: String, CodingKey {
        case appearanceMode
        case rowDensity
        case defaultViewMode
        case defaultPaneLayout
        case showHiddenFiles
        case showFileExtensions
        case foldersAlwaysOnTop
        case naturalNumericSorting
        case treatPackagesAsFiles
        case showAlternatingRowStripes
        case calculateFolderSizesAutomatically
        case showInlineFolderSizeBars
        case logarithmicFolderSizeBars
        case showGitStatusBadges
        case showInspectorSidebar
        case showNavigationSidebar
        case showStashShelf
        case singleClickToOpen
        case confirmPermanentDelete
        case defaultFolderConflictResolution
        case stripDSStoreWhenArchiving
        case restoreTabsOnLaunch
        case defaultStartDirectoryPath
        case preferredTerminalAppID
        case preferredEditorAppID
        case enableMenuBarHelper
        case enableGlobalSummonHotkey
        case allowQuittingAppleFinder
        case hideAppleFinderDesktopIcons
        case language
        case excludedDirectoryNames
        case excludeDirectoriesInSearch
        case excludeDirectoriesInFolderSizes
    }

    /// Resilient decoder using `decodeIfPresent` for every field so earlier `settings.json` files
    /// upgrade seamlessly without losing user preferences.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = AppSettings()

        self.appearanceMode = try container.decodeIfPresent(AppAppearanceMode.self, forKey: .appearanceMode) ?? fallback.appearanceMode
        self.rowDensity = try container.decodeIfPresent(RowDensity.self, forKey: .rowDensity) ?? fallback.rowDensity
        self.defaultViewMode = try container.decodeIfPresent(ViewMode.self, forKey: .defaultViewMode) ?? fallback.defaultViewMode
        self.defaultPaneLayout = try container.decodeIfPresent(PaneLayout.self, forKey: .defaultPaneLayout) ?? fallback.defaultPaneLayout
        self.showHiddenFiles = try container.decodeIfPresent(Bool.self, forKey: .showHiddenFiles) ?? fallback.showHiddenFiles
        self.showFileExtensions = try container.decodeIfPresent(Bool.self, forKey: .showFileExtensions) ?? fallback.showFileExtensions
        self.foldersAlwaysOnTop = try container.decodeIfPresent(Bool.self, forKey: .foldersAlwaysOnTop) ?? fallback.foldersAlwaysOnTop
        self.naturalNumericSorting = try container.decodeIfPresent(Bool.self, forKey: .naturalNumericSorting) ?? fallback.naturalNumericSorting
        self.treatPackagesAsFiles = try container.decodeIfPresent(Bool.self, forKey: .treatPackagesAsFiles) ?? fallback.treatPackagesAsFiles
        self.showAlternatingRowStripes = try container.decodeIfPresent(Bool.self, forKey: .showAlternatingRowStripes) ?? fallback.showAlternatingRowStripes
        self.calculateFolderSizesAutomatically = try container.decodeIfPresent(Bool.self, forKey: .calculateFolderSizesAutomatically) ?? fallback.calculateFolderSizesAutomatically
        self.showInlineFolderSizeBars = try container.decodeIfPresent(Bool.self, forKey: .showInlineFolderSizeBars) ?? fallback.showInlineFolderSizeBars
        self.logarithmicFolderSizeBars = try container.decodeIfPresent(Bool.self, forKey: .logarithmicFolderSizeBars) ?? fallback.logarithmicFolderSizeBars
        self.showGitStatusBadges = try container.decodeIfPresent(Bool.self, forKey: .showGitStatusBadges) ?? fallback.showGitStatusBadges
        self.showInspectorSidebar = try container.decodeIfPresent(Bool.self, forKey: .showInspectorSidebar) ?? fallback.showInspectorSidebar
        self.showNavigationSidebar = try container.decodeIfPresent(Bool.self, forKey: .showNavigationSidebar) ?? fallback.showNavigationSidebar
        self.showStashShelf = try container.decodeIfPresent(Bool.self, forKey: .showStashShelf) ?? fallback.showStashShelf
        self.singleClickToOpen = try container.decodeIfPresent(Bool.self, forKey: .singleClickToOpen) ?? fallback.singleClickToOpen
        self.confirmPermanentDelete = try container.decodeIfPresent(Bool.self, forKey: .confirmPermanentDelete) ?? fallback.confirmPermanentDelete
        self.defaultFolderConflictResolution = try container.decodeIfPresent(ConflictResolution.self, forKey: .defaultFolderConflictResolution) ?? fallback.defaultFolderConflictResolution
        self.stripDSStoreWhenArchiving = try container.decodeIfPresent(Bool.self, forKey: .stripDSStoreWhenArchiving) ?? fallback.stripDSStoreWhenArchiving
        self.restoreTabsOnLaunch = try container.decodeIfPresent(Bool.self, forKey: .restoreTabsOnLaunch) ?? fallback.restoreTabsOnLaunch
        self.defaultStartDirectoryPath = try container.decodeIfPresent(String.self, forKey: .defaultStartDirectoryPath) ?? fallback.defaultStartDirectoryPath
        self.preferredTerminalAppID = try container.decodeIfPresent(String.self, forKey: .preferredTerminalAppID) ?? fallback.preferredTerminalAppID
        self.preferredEditorAppID = try container.decodeIfPresent(String.self, forKey: .preferredEditorAppID) ?? fallback.preferredEditorAppID
        self.enableMenuBarHelper = try container.decodeIfPresent(Bool.self, forKey: .enableMenuBarHelper) ?? fallback.enableMenuBarHelper
        self.enableGlobalSummonHotkey = try container.decodeIfPresent(Bool.self, forKey: .enableGlobalSummonHotkey) ?? fallback.enableGlobalSummonHotkey
        self.allowQuittingAppleFinder = try container.decodeIfPresent(Bool.self, forKey: .allowQuittingAppleFinder) ?? fallback.allowQuittingAppleFinder
        self.hideAppleFinderDesktopIcons = try container.decodeIfPresent(Bool.self, forKey: .hideAppleFinderDesktopIcons) ?? fallback.hideAppleFinderDesktopIcons
        self.language = try container.decodeIfPresent(AppLanguage.self, forKey: .language) ?? fallback.language
        self.excludedDirectoryNames = try container.decodeIfPresent([String].self, forKey: .excludedDirectoryNames) ?? fallback.excludedDirectoryNames
        self.excludeDirectoriesInSearch = try container.decodeIfPresent(Bool.self, forKey: .excludeDirectoriesInSearch) ?? fallback.excludeDirectoriesInSearch
        self.excludeDirectoriesInFolderSizes = try container.decodeIfPresent(Bool.self, forKey: .excludeDirectoriesInFolderSizes) ?? fallback.excludeDirectoriesInFolderSizes
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(appearanceMode, forKey: .appearanceMode)
        try container.encode(rowDensity, forKey: .rowDensity)
        try container.encode(defaultViewMode, forKey: .defaultViewMode)
        try container.encode(defaultPaneLayout, forKey: .defaultPaneLayout)
        try container.encode(showHiddenFiles, forKey: .showHiddenFiles)
        try container.encode(showFileExtensions, forKey: .showFileExtensions)
        try container.encode(foldersAlwaysOnTop, forKey: .foldersAlwaysOnTop)
        try container.encode(naturalNumericSorting, forKey: .naturalNumericSorting)
        try container.encode(treatPackagesAsFiles, forKey: .treatPackagesAsFiles)
        try container.encode(showAlternatingRowStripes, forKey: .showAlternatingRowStripes)
        try container.encode(calculateFolderSizesAutomatically, forKey: .calculateFolderSizesAutomatically)
        try container.encode(showInlineFolderSizeBars, forKey: .showInlineFolderSizeBars)
        try container.encode(logarithmicFolderSizeBars, forKey: .logarithmicFolderSizeBars)
        try container.encode(showGitStatusBadges, forKey: .showGitStatusBadges)
        try container.encode(showInspectorSidebar, forKey: .showInspectorSidebar)
        try container.encode(showNavigationSidebar, forKey: .showNavigationSidebar)
        try container.encode(showStashShelf, forKey: .showStashShelf)
        try container.encode(singleClickToOpen, forKey: .singleClickToOpen)
        try container.encode(confirmPermanentDelete, forKey: .confirmPermanentDelete)
        try container.encode(defaultFolderConflictResolution, forKey: .defaultFolderConflictResolution)
        try container.encode(stripDSStoreWhenArchiving, forKey: .stripDSStoreWhenArchiving)
        try container.encode(restoreTabsOnLaunch, forKey: .restoreTabsOnLaunch)
        try container.encode(defaultStartDirectoryPath, forKey: .defaultStartDirectoryPath)
        try container.encode(preferredTerminalAppID, forKey: .preferredTerminalAppID)
        try container.encode(preferredEditorAppID, forKey: .preferredEditorAppID)
        try container.encode(enableMenuBarHelper, forKey: .enableMenuBarHelper)
        try container.encode(enableGlobalSummonHotkey, forKey: .enableGlobalSummonHotkey)
        try container.encode(allowQuittingAppleFinder, forKey: .allowQuittingAppleFinder)
        try container.encode(hideAppleFinderDesktopIcons, forKey: .hideAppleFinderDesktopIcons)
        try container.encode(language, forKey: .language)
        try container.encode(excludedDirectoryNames, forKey: .excludedDirectoryNames)
        try container.encode(excludeDirectoriesInSearch, forKey: .excludeDirectoriesInSearch)
        try container.encode(excludeDirectoriesInFolderSizes, forKey: .excludeDirectoriesInFolderSizes)
    }
}

// MARK: - Sendable RGBA Color & ThemeTokens (`docs/RESEARCH.md` Section 5)

public struct RGBAColor: Sendable, Hashable, Codable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init(rgb255 r: Int, _ g: Int, _ b: Int, alpha: Double = 1.0) {
        self.red = Double(r) / 255.0
        self.green = Double(g) / 255.0
        self.blue = Double(b) / 255.0
        self.alpha = alpha
    }

    public init(hex: UInt32, alpha: Double = 1.0) {
        self.red = Double((hex >> 16) & 0xFF) / 255.0
        self.green = Double((hex >> 8) & 0xFF) / 255.0
        self.blue = Double(hex & 0xFF) / 255.0
        self.alpha = alpha
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

public struct ThemePalette: Sendable, Hashable, Codable, Equatable {
    public let isDark: Bool

    // Surfaces
    public let surfaceWindowBg: RGBAColor
    public let surfacePaneActive: RGBAColor
    public let surfacePaneInactive: RGBAColor
    public let surfaceElevated: RGBAColor
    public let surfaceSidebarFallback: RGBAColor
    public let surfaceRowAlternate: RGBAColor
    public let surfaceRowHover: RGBAColor

    // Selection
    public let selectionActivePaneBg: RGBAColor
    public let selectionInactivePaneBg: RGBAColor

    // Typography
    public let textPrimary: RGBAColor
    public let textSecondary: RGBAColor
    public let textTertiary: RGBAColor
    public let textDisabled: RGBAColor

    // Borders & Pane Focus Ring
    public let borderSubtle: RGBAColor
    public let borderStrong: RGBAColor
    public let borderPaneFocus: RGBAColor

    // Accents & Semantic Status
    public let accentPrimary: RGBAColor
    public let fillFolderSizeBar: RGBAColor
    public let cutPendingAlpha: Double
    public let statusGitModified: RGBAColor
    public let statusGitAdded: RGBAColor
    public let statusDestructive: RGBAColor
}

public enum ThemeTokens {
    // Spatial Layout Metrics (`4pt` micro / `8pt` structural grid)
    public static let unifiedToolbarHeight: CGFloat = 38.0
    public static let paneHeaderBarHeight: CGFloat = 28.0
    public static let stashShelfBarHeight: CGFloat = 36.0
    public static let statusBarHeight: CGFloat = 24.0
    public static let defaultSidebarWidth: CGFloat = 200.0
    public static let minSidebarWidth: CGFloat = 160.0
    public static let maxSidebarWidth: CGFloat = 280.0
    public static let defaultInspectorWidth: CGFloat = 260.0
    public static let minInspectorWidth: CGFloat = 220.0
    public static let maxInspectorWidth: CGFloat = 380.0
    public static let activePaneFocusRingWidth: CGFloat = 1.0
    public static let folderSizeBarCornerRadius: CGFloat = 3.0

    // Performance & Memory Budgets
    public static let thumbnailCacheMaxBytes: Int = 16 * 1024 * 1024 // Strict 16 MB LRU cap (<40MB total idle RAM)
    public static let cutPendingAlpha: Double = 0.45

    // Motion Laws (`0ms` on high-frequency keyboard actions)
    public static let keyboardNavigationAnimationDuration: TimeInterval = 0.0
    public static let popoverEnterDuration: TimeInterval = 0.15
    public static let popoverExitDuration: TimeInterval = 0.10
    public static let directManipulationSpringDuration: TimeInterval = 0.22

    /// Dark Mode — Obsidian Blue-Cool (`docs/RESEARCH.md` Section 5.4)
    public static let dark = ThemePalette(
        isDark: true,
        surfaceWindowBg: RGBAColor(hex: 0x0B0C0E),
        surfacePaneActive: RGBAColor(hex: 0x111317),
        surfacePaneInactive: RGBAColor(hex: 0x0D0F12),
        surfaceElevated: RGBAColor(hex: 0x181B20),
        surfaceSidebarFallback: RGBAColor(hex: 0x0E1014),
        surfaceRowAlternate: RGBAColor(rgb255: 255, 255, 255, alpha: 0.018),
        surfaceRowHover: RGBAColor(rgb255: 255, 255, 255, alpha: 0.045),
        selectionActivePaneBg: RGBAColor(rgb255: 94, 106, 210, alpha: 0.28),
        selectionInactivePaneBg: RGBAColor(rgb255: 255, 255, 255, alpha: 0.07),
        textPrimary: RGBAColor(hex: 0xE4E6EB),
        textSecondary: RGBAColor(hex: 0x9CA3AF),
        textTertiary: RGBAColor(hex: 0x636A75),
        textDisabled: RGBAColor(rgb255: 255, 255, 255, alpha: 0.25),
        borderSubtle: RGBAColor(rgb255: 255, 255, 255, alpha: 0.065),
        borderStrong: RGBAColor(rgb255: 255, 255, 255, alpha: 0.12),
        borderPaneFocus: RGBAColor(rgb255: 113, 112, 255, alpha: 0.50),
        accentPrimary: RGBAColor(hex: 0x6E78FF),
        fillFolderSizeBar: RGBAColor(rgb255: 110, 120, 255, alpha: 0.14),
        cutPendingAlpha: 0.45,
        statusGitModified: RGBAColor(hex: 0xF5B041),
        statusGitAdded: RGBAColor(hex: 0x34D399),
        statusDestructive: RGBAColor(hex: 0xFF6363)
    )

    /// Light Mode — Crisp Studio Neutral (`docs/RESEARCH.md` Section 5.4)
    public static let light = ThemePalette(
        isDark: false,
        surfaceWindowBg: RGBAColor(hex: 0xF4F5F8),
        surfacePaneActive: RGBAColor(hex: 0xFFFFFF),
        surfacePaneInactive: RGBAColor(hex: 0xF8F9FB),
        surfaceElevated: RGBAColor(hex: 0xFFFFFF),
        surfaceSidebarFallback: RGBAColor(hex: 0xEFF1F5),
        surfaceRowAlternate: RGBAColor(rgb255: 0, 0, 0, alpha: 0.018),
        surfaceRowHover: RGBAColor(rgb255: 0, 0, 0, alpha: 0.035),
        selectionActivePaneBg: RGBAColor(rgb255: 79, 90, 210, alpha: 0.14),
        selectionInactivePaneBg: RGBAColor(rgb255: 0, 0, 0, alpha: 0.06),
        textPrimary: RGBAColor(hex: 0x181A1F),
        textSecondary: RGBAColor(hex: 0x525866),
        textTertiary: RGBAColor(hex: 0x8A909E),
        textDisabled: RGBAColor(rgb255: 0, 0, 0, alpha: 0.26),
        borderSubtle: RGBAColor(rgb255: 0, 0, 0, alpha: 0.075),
        borderStrong: RGBAColor(rgb255: 0, 0, 0, alpha: 0.14),
        borderPaneFocus: RGBAColor(rgb255: 79, 90, 210, alpha: 0.48),
        accentPrimary: RGBAColor(hex: 0x4F5AD2),
        fillFolderSizeBar: RGBAColor(rgb255: 79, 90, 210, alpha: 0.12),
        cutPendingAlpha: 0.45,
        statusGitModified: RGBAColor(hex: 0xC87D0A),
        statusGitAdded: RGBAColor(hex: 0x0F8A5F),
        statusDestructive: RGBAColor(hex: 0xD9383A)
    )

    public static func palette(for mode: AppAppearanceMode, systemIsDark: Bool = true) -> ThemePalette {
        switch mode {
        case .dark: dark
        case .light: light
        case .system: systemIsDark ? dark : light
        }
    }

    // Strict Typography Helpers (`0` tracking, weights `400/500/600` only, NO italics, `tabular-nums` for numbers)
    public static func primaryFont(density: RowDensity, medium: Bool = false) -> NSFont {
        NSFont.systemFont(ofSize: density.primaryFontSize, weight: medium ? .medium : .regular)
    }

    public static func tabularMetadataFont(density: RowDensity, medium: Bool = false) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: density.metadataFontSize, weight: medium ? .medium : .regular)
    }

    public static func monoCodeFont(size: CGFloat = 11.5) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

// MARK: - Complete Keyboard Shortcut Registry (`docs/RESEARCH.md` Section 4)

public enum ShortcutActionID: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    // Navigation & Address Bar
    case openOrEnter
    case goToParentDirectory
    case navigateBack
    case navigateForward
    case editAddressBar
    case jumpHome
    case jumpDesktop
    case jumpDownloads
    case jumpApplications
    case jumpRootVolumes
    case focusInlineFilter
    case fullSearch

    // File Operations & Clipboard
    case inlineRename
    case batchRename
    case copyItems
    case cutItems
    case pasteItems
    case moveCopiedItemsHere
    case duplicateItems
    case newFolder
    case newFileFromTemplate
    case moveToTrash
    case permanentDelete
    case undoOperation
    case toggleOperationHistory

    // Preview, Panes, Tabs & Developer Superpowers
    case quickLookPreview
    case showFileInfo
    case toggleInspectorPane
    case switchActivePane
    case layoutSingle
    case layoutDualHorizontal
    case layoutDualVertical
    case layoutQuad
    case newTab
    case closeTab
    case nextTab
    case toggleStashShelf
    case stageSelectionToShelf
    case openInTerminal
    case openInEditor
    case copyFullPOSIXPath
    case viewModeDetails
    case viewModeGrid
    case viewModeColumns
    case toggleHiddenFiles
    case calculateAllFolderSizes
    case openCommandPalette
    case globalSummon

    public var id: String { rawValue }
}

public struct ShortcutModifiers: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let command = ShortcutModifiers(rawValue: 1 << 0)
    public static let shift   = ShortcutModifiers(rawValue: 1 << 1)
    public static let option  = ShortcutModifiers(rawValue: 1 << 2)
    public static let control = ShortcutModifiers(rawValue: 1 << 3)
}

public struct KeyChord: Sendable, Hashable, Codable {
    public let key: String
    public let modifiers: ShortcutModifiers
    public let displayLabel: String

    public init(key: String, modifiers: ShortcutModifiers = [], displayLabel: String) {
        self.key = key
        self.modifiers = modifiers
        self.displayLabel = displayLabel
    }
}

public struct KeyboardShortcutSpec: Sendable, Hashable, Codable, Identifiable {
    public var id: ShortcutActionID { action }
    public let action: ShortcutActionID
    public let title: String
    public let category: String
    public let primary: KeyChord
    public let secondary: KeyChord?

    public init(
        action: ShortcutActionID,
        title: String,
        category: String,
        primary: KeyChord,
        secondary: KeyChord? = nil
    ) {
        self.action = action
        self.title = title
        self.category = category
        self.primary = primary
        self.secondary = secondary
    }
}

public enum KeyboardShortcuts {
    public static let defaults: [KeyboardShortcutSpec] = [
        // 4.1 Navigation & Address Bar
        KeyboardShortcutSpec(action: .openOrEnter, title: "Open File / Enter Folder", category: "Navigation", primary: KeyChord(key: "Return", displayLabel: "↩"), secondary: KeyChord(key: "Down", modifiers: [.command], displayLabel: "⌘↓")),
        KeyboardShortcutSpec(action: .goToParentDirectory, title: "Go to Parent Directory", category: "Navigation", primary: KeyChord(key: "Backspace", displayLabel: "⌫"), secondary: KeyChord(key: "Up", modifiers: [.command], displayLabel: "⌘↑")),
        KeyboardShortcutSpec(action: .navigateBack, title: "Back", category: "Navigation", primary: KeyChord(key: "[", modifiers: [.command], displayLabel: "⌘[")),
        KeyboardShortcutSpec(action: .navigateForward, title: "Forward", category: "Navigation", primary: KeyChord(key: "]", modifiers: [.command], displayLabel: "⌘]")),
        KeyboardShortcutSpec(action: .editAddressBar, title: "Edit Address Bar (Raw Path)", category: "Navigation", primary: KeyChord(key: "l", modifiers: [.command], displayLabel: "⌘L"), secondary: KeyChord(key: "g", modifiers: [.command, .shift], displayLabel: "⇧⌘G")),
        KeyboardShortcutSpec(action: .jumpHome, title: "Go to Home (~)", category: "Navigation", primary: KeyChord(key: "h", modifiers: [.command, .shift], displayLabel: "⇧⌘H")),
        KeyboardShortcutSpec(action: .jumpDesktop, title: "Go to Desktop", category: "Navigation", primary: KeyChord(key: "d", modifiers: [.command, .shift], displayLabel: "⇧⌘D")),
        KeyboardShortcutSpec(action: .jumpDownloads, title: "Go to Downloads", category: "Navigation", primary: KeyChord(key: "l", modifiers: [.command, .shift], displayLabel: "⇧⌘L")),
        KeyboardShortcutSpec(action: .jumpApplications, title: "Go to Applications", category: "Navigation", primary: KeyChord(key: "a", modifiers: [.command, .shift], displayLabel: "⇧⌘A")),
        KeyboardShortcutSpec(action: .jumpRootVolumes, title: "Go to Computer / Volumes", category: "Navigation", primary: KeyChord(key: "c", modifiers: [.command, .shift], displayLabel: "⇧⌘C")),
        KeyboardShortcutSpec(action: .focusInlineFilter, title: "Instant Inline Filter", category: "Navigation", primary: KeyChord(key: "/", displayLabel: "/")),
        KeyboardShortcutSpec(action: .fullSearch, title: "Direct-Disk Search", category: "Navigation", primary: KeyChord(key: "f", modifiers: [.command], displayLabel: "⌘F")),

        // 4.2 File Operations & Clipboard
        KeyboardShortcutSpec(action: .inlineRename, title: "Rename (Smart Stem Cycle)", category: "File Operations", primary: KeyChord(key: "F2", displayLabel: "F2"), secondary: KeyChord(key: "Return", modifiers: [.command], displayLabel: "⌘↩")),
        KeyboardShortcutSpec(action: .batchRename, title: "Batch Rename…", category: "File Operations", primary: KeyChord(key: "r", modifiers: [.command, .shift], displayLabel: "⇧⌘R")),
        KeyboardShortcutSpec(action: .copyItems, title: "Copy", category: "Clipboard", primary: KeyChord(key: "c", modifiers: [.command], displayLabel: "⌘C")),
        KeyboardShortcutSpec(action: .cutItems, title: "Cut (Non-Destructive)", category: "Clipboard", primary: KeyChord(key: "x", modifiers: [.command], displayLabel: "⌘X")),
        KeyboardShortcutSpec(action: .pasteItems, title: "Paste", category: "Clipboard", primary: KeyChord(key: "v", modifiers: [.command], displayLabel: "⌘V")),
        KeyboardShortcutSpec(action: .moveCopiedItemsHere, title: "Move Copied Items Here", category: "Clipboard", primary: KeyChord(key: "v", modifiers: [.command, .option], displayLabel: "⌥⌘V")),
        KeyboardShortcutSpec(action: .duplicateItems, title: "Duplicate", category: "File Operations", primary: KeyChord(key: "d", modifiers: [.command], displayLabel: "⌘D")),
        KeyboardShortcutSpec(action: .newFolder, title: "New Folder", category: "File Operations", primary: KeyChord(key: "n", modifiers: [.command, .shift], displayLabel: "⇧⌘N")),
        KeyboardShortcutSpec(action: .newFileFromTemplate, title: "New File from Template…", category: "File Operations", primary: KeyChord(key: "n", modifiers: [.command, .option], displayLabel: "⌥⌘N")),
        KeyboardShortcutSpec(action: .moveToTrash, title: "Move to Trash", category: "File Operations", primary: KeyChord(key: "Backspace", modifiers: [.command], displayLabel: "⌘⌫"), secondary: KeyChord(key: "ForwardDelete", displayLabel: "⌦")),
        KeyboardShortcutSpec(action: .permanentDelete, title: "Delete Permanently…", category: "File Operations", primary: KeyChord(key: "Backspace", modifiers: [.command, .option], displayLabel: "⌥⌘⌫"), secondary: KeyChord(key: "ForwardDelete", modifiers: [.shift], displayLabel: "⇧⌦")),
        KeyboardShortcutSpec(action: .undoOperation, title: "Undo Last File Operation", category: "File Operations", primary: KeyChord(key: "z", modifiers: [.command], displayLabel: "⌘Z")),
        KeyboardShortcutSpec(action: .toggleOperationHistory, title: "Footprints Operation History", category: "File Operations", primary: KeyChord(key: "y", modifiers: [.command], displayLabel: "⌘Y")),

        // 4.3 Preview, Multi-Pane & Developer Superpowers
        KeyboardShortcutSpec(action: .quickLookPreview, title: "Quick Look Preview", category: "View & Preview", primary: KeyChord(key: "Space", displayLabel: "Space")),
        KeyboardShortcutSpec(action: .showFileInfo, title: "Get Info & Checksums", category: "View & Preview", primary: KeyChord(key: "i", modifiers: [.command], displayLabel: "⌘I")),
        KeyboardShortcutSpec(action: .toggleInspectorPane, title: "Toggle Right Inspector Pane", category: "View & Preview", primary: KeyChord(key: "i", modifiers: [.command, .option], displayLabel: "⌥⌘I")),
        KeyboardShortcutSpec(action: .switchActivePane, title: "Focus Next Pane", category: "Workspace", primary: KeyChord(key: "Tab", displayLabel: "⇥")),
        KeyboardShortcutSpec(action: .layoutSingle, title: "Single Pane Layout", category: "Workspace", primary: KeyChord(key: "1", modifiers: [.control, .command], displayLabel: "⌃⌘1")),
        KeyboardShortcutSpec(action: .layoutDualHorizontal, title: "Dual Horizontal Layout (Left | Right)", category: "Workspace", primary: KeyChord(key: "2", modifiers: [.control, .command], displayLabel: "⌃⌘2")),
        KeyboardShortcutSpec(action: .layoutDualVertical, title: "Dual Vertical Layout (Top / Bottom)", category: "Workspace", primary: KeyChord(key: "3", modifiers: [.control, .command], displayLabel: "⌃⌘3")),
        KeyboardShortcutSpec(action: .layoutQuad, title: "Quad Grid Layout (2×2)", category: "Workspace", primary: KeyChord(key: "4", modifiers: [.control, .command], displayLabel: "⌃⌘4")),
        KeyboardShortcutSpec(action: .newTab, title: "New Tab", category: "Tabs", primary: KeyChord(key: "t", modifiers: [.command], displayLabel: "⌘T")),
        KeyboardShortcutSpec(action: .closeTab, title: "Close Tab", category: "Tabs", primary: KeyChord(key: "w", modifiers: [.command], displayLabel: "⌘W")),
        KeyboardShortcutSpec(action: .nextTab, title: "Next Tab", category: "Tabs", primary: KeyChord(key: "Tab", modifiers: [.control], displayLabel: "⌃⇥")),
        KeyboardShortcutSpec(action: .toggleStashShelf, title: "Toggle Stash Shelf", category: "Workspace", primary: KeyChord(key: "s", modifiers: [.command, .shift], displayLabel: "⇧⌘S")),
        KeyboardShortcutSpec(action: .stageSelectionToShelf, title: "Add Selected Items to Stash Shelf", category: "Workspace", primary: KeyChord(key: "b", modifiers: [.command, .shift], displayLabel: "⇧⌘B")),
        KeyboardShortcutSpec(action: .openInTerminal, title: "Open Current Folder in Terminal", category: "Developer", primary: KeyChord(key: "m", modifiers: [.command, .shift], displayLabel: "⇧⌘M"), secondary: KeyChord(key: "`", modifiers: [.control], displayLabel: "⌃`")),
        KeyboardShortcutSpec(action: .openInEditor, title: "Open in Code Editor", category: "Developer", primary: KeyChord(key: "e", modifiers: [.command, .shift], displayLabel: "⇧⌘E")),
        KeyboardShortcutSpec(action: .copyFullPOSIXPath, title: "Copy Full POSIX Path", category: "Developer", primary: KeyChord(key: "c", modifiers: [.command, .option], displayLabel: "⌥⌘C")),
        KeyboardShortcutSpec(action: .viewModeDetails, title: "Details View", category: "View & Preview", primary: KeyChord(key: "1", modifiers: [.command], displayLabel: "⌘1")),
        KeyboardShortcutSpec(action: .viewModeGrid, title: "Grid View", category: "View & Preview", primary: KeyChord(key: "2", modifiers: [.command], displayLabel: "⌘2")),
        KeyboardShortcutSpec(action: .viewModeColumns, title: "Columns View", category: "View & Preview", primary: KeyChord(key: "3", modifiers: [.command], displayLabel: "⌘3")),
        KeyboardShortcutSpec(action: .toggleHiddenFiles, title: "Toggle Hidden Dotfiles", category: "View & Preview", primary: KeyChord(key: ".", modifiers: [.command, .shift], displayLabel: "⇧⌘.")),
        KeyboardShortcutSpec(action: .calculateAllFolderSizes, title: "Calculate All Visible Folder Sizes", category: "View & Preview", primary: KeyChord(key: "j", modifiers: [.command, .shift], displayLabel: "⇧⌘J")),
        KeyboardShortcutSpec(action: .openCommandPalette, title: "Command Palette & Global Search", category: "Workspace", primary: KeyChord(key: "k", modifiers: [.command], displayLabel: "⌘K")),
        KeyboardShortcutSpec(action: .globalSummon, title: "Summon FinderPlus Globally", category: "System", primary: KeyChord(key: "Space", modifiers: [.command, .option], displayLabel: "⌥⌘Space"))
    ]

    public static let byAction: [ShortcutActionID: KeyboardShortcutSpec] = {
        Dictionary(uniqueKeysWithValues: defaults.map { ($0.action, $0) })
    }()

    public static func spec(for action: ShortcutActionID) -> KeyboardShortcutSpec? {
        byAction[action]
    }
}
