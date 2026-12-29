import Foundation
import CoreGraphics

// MARK: - Multi-Pane Layout & Slots

public enum PaneLayout: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    /// 1 full-window browser pane (`Ctrl+Cmd+1`)
    case single
    /// 2 side-by-side panes: Left | Right (`Ctrl+Cmd+2`)
    case dualHorizontal
    /// 2 stacked panes: Top / Bottom (`Ctrl+Cmd+3`)
    case dualVertical
    /// 4 panes in a 2×2 grid (`Ctrl+Cmd+4`)
    case quad

    public var id: String { rawValue }

    public var paneCount: Int {
        switch self {
        case .single: 1
        case .dualHorizontal, .dualVertical: 2
        case .quad: 4
        }
    }

    public var visibleSlots: [PaneSlot] {
        Array(PaneSlot.allCases.prefix(paneCount))
    }

    public var displayName: String {
        switch self {
        case .single: "Single Pane"
        case .dualHorizontal: "Dual Horizontal (Left | Right)"
        case .dualVertical: "Dual Vertical (Top / Bottom)"
        case .quad: "Quad Grid (2×2)"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .single: "rectangle"
        case .dualHorizontal: "rectangle.split.2x1"
        case .dualVertical: "rectangle.split.1x2"
        case .quad: "rectangle.split.2x2"
        }
    }

    public var shortcutIndex: Int {
        switch self {
        case .single: 1
        case .dualHorizontal: 2
        case .dualVertical: 3
        case .quad: 4
        }
    }
}

public enum PaneSlot: Int, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case primary = 0
    case secondary = 1
    case tertiary = 2
    case quaternary = 3

    public var id: Int { rawValue }

    public var displayTitle: String {
        "Pane \(rawValue + 1)"
    }
}

// MARK: - View Mode & 120Hz Row Density

public enum ViewMode: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case details
    case grid
    case columns

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .details: "Details"
        case .grid: "Grid"
        case .columns: "Columns"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .details: "list.bullet"
        case .grid: "square.grid.2x2"
        case .columns: "rectangle.split.3x1"
        }
    }

    public var shortcutDigit: Int {
        switch self {
        case .details: 1
        case .grid: 2
        case .columns: 3
        }
    }
}

/// 120Hz table row density metrics from `docs/RESEARCH.md` Section 5.2.
public enum RowDensity: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case compact
    case comfortable
    case relaxed

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: "Compact (24pt)"
        case .comfortable: "Comfortable (28pt)"
        case .relaxed: "Relaxed (34pt)"
        }
    }

    public var rowHeight: CGFloat {
        switch self {
        case .compact: 24.0
        case .comfortable: 28.0
        case .relaxed: 34.0
        }
    }

    public var iconSize: CGFloat {
        switch self {
        case .compact: 16.0
        case .comfortable: 18.0
        case .relaxed: 22.0
        }
    }

    public var primaryFontSize: CGFloat {
        switch self {
        case .compact: 12.5
        case .comfortable: 13.0
        case .relaxed: 13.5
        }
    }

    public var metadataFontSize: CGFloat {
        switch self {
        case .compact: 11.5
        case .comfortable, .relaxed: 12.0
        }
    }

    public var horizontalCellGap: CGFloat {
        switch self {
        case .compact: 8.0
        case .comfortable: 10.0
        case .relaxed: 12.0
        }
    }
}

// MARK: - Resizable Details Columns & Zero-.DS_Store View Persistence

public enum DetailColumnID: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case name
    case size
    case dateModified
    case dateCreated
    case kind
    case permissions
    case gitStatus
    case tags

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .name: "Name"
        case .size: "Size"
        case .dateModified: "Modified"
        case .dateCreated: "Created"
        case .kind: "Kind"
        case .permissions: "Permissions"
        case .gitStatus: "Git"
        case .tags: "Tags"
        }
    }

    public var sortField: SortField? {
        switch self {
        case .name: .name
        case .size: .size
        case .dateModified: .dateModified
        case .dateCreated: .dateCreated
        case .kind: .kind
        case .permissions: nil
        case .gitStatus: .gitStatus
        case .tags: .tags
        }
    }
}

public struct DetailColumnConfig: Sendable, Hashable, Codable, Identifiable {
    public var id: DetailColumnID
    public var width: CGFloat
    public var minWidth: CGFloat
    public var maxWidth: CGFloat
    public var isVisible: Bool

    public init(
        id: DetailColumnID,
        width: CGFloat,
        minWidth: CGFloat = 60,
        maxWidth: CGFloat = 1200,
        isVisible: Bool = true
    ) {
        self.id = id
        self.width = width
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.isVisible = isVisible
    }

    public static let defaultColumns: [DetailColumnConfig] = [
        DetailColumnConfig(id: .name, width: 340, minWidth: 160, maxWidth: 2000, isVisible: true),
        DetailColumnConfig(id: .size, width: 112, minWidth: 80, maxWidth: 220, isVisible: true),
        DetailColumnConfig(id: .dateModified, width: 146, minWidth: 110, maxWidth: 260, isVisible: true),
        DetailColumnConfig(id: .kind, width: 120, minWidth: 80, maxWidth: 260, isVisible: true),
        DetailColumnConfig(id: .gitStatus, width: 54, minWidth: 44, maxWidth: 90, isVisible: true),
        DetailColumnConfig(id: .permissions, width: 96, minWidth: 84, maxWidth: 140, isVisible: false),
        DetailColumnConfig(id: .dateCreated, width: 146, minWidth: 110, maxWidth: 260, isVisible: false),
        DetailColumnConfig(id: .tags, width: 110, minWidth: 70, maxWidth: 240, isVisible: false)
    ]
}

/// Stored inside `~/Library/Application Support/FinderPlus/directory-views.json` (NEVER `.DS_Store`).
public struct DirectoryViewSettings: Sendable, Hashable, Codable {
    public var viewMode: ViewMode
    public var sortDescriptor: SortDescriptor
    public var columns: [DetailColumnConfig]
    public var gridIconSize: CGFloat

    public init(
        viewMode: ViewMode = .details,
        sortDescriptor: SortDescriptor = .default,
        columns: [DetailColumnConfig] = DetailColumnConfig.defaultColumns,
        gridIconSize: CGFloat = 72.0
    ) {
        self.viewMode = viewMode
        self.sortDescriptor = sortDescriptor
        self.columns = columns
        self.gridIconSize = gridIconSize
    }
}

// MARK: - Breadcrumbs & Dual-Mode Address Bar Utilities

public struct BreadcrumbSegment: Sendable, Hashable, Codable, Identifiable {
    public var id: URL { url }
    public let title: String
    public let url: URL
    public let isHomeRoot: Bool
    public let isVolumeRoot: Bool
    public let sfSymbol: String?

    public init(
        title: String,
        url: URL,
        isHomeRoot: Bool = false,
        isVolumeRoot: Bool = false,
        sfSymbol: String? = nil
    ) {
        self.title = title
        self.url = url
        self.isHomeRoot = isHomeRoot
        self.isVolumeRoot = isVolumeRoot
        self.sfSymbol = sfSymbol
    }
}

public enum PathUtilities {
    /// Builds clickable breadcrumb segments for a directory URL, collapsing `/Users/<me>` into `~` or Home icon when under Home.
    public static func breadcrumbs(
        for url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        collapseHomePrefix: Bool = true
    ) -> [BreadcrumbSegment] {
        let standardized = url.standardizedFileURL
        let homePath = homeDirectory.standardizedFileURL.path
        let targetPath = standardized.path

        if collapseHomePrefix && (targetPath == homePath || targetPath.hasPrefix(homePath + "/")) {
            var result: [BreadcrumbSegment] = [
                BreadcrumbSegment(
                    title: homeDirectory.lastPathComponent,
                    url: homeDirectory.standardizedFileURL,
                    isHomeRoot: true,
                    sfSymbol: "house.fill"
                )
            ]
            let suffix = targetPath.dropFirst(homePath.count)
            var running = homeDirectory.standardizedFileURL
            for comp in suffix.split(separator: "/") {
                let part = String(comp)
                running = running.appendingPathComponent(part, isDirectory: true)
                result.append(BreadcrumbSegment(title: part, url: running))
            }
            return result
        }

        // Handle `/Volumes/<Name>/...` or root `/`
        let components = standardized.pathComponents
        if components.isEmpty || components == ["/"] {
            return [
                BreadcrumbSegment(
                    title: Host.current().localizedName ?? "Macintosh HD",
                    url: URL(fileURLWithPath: "/", isDirectory: true),
                    isVolumeRoot: true,
                    sfSymbol: "internaldrive.fill"
                )
            ]
        }

        var result: [BreadcrumbSegment] = []
        var running = URL(fileURLWithPath: "/", isDirectory: true)
        if components.count >= 3 && components[0] == "/" && components[1] == "Volumes" {
            let volName = components[2]
            running = URL(fileURLWithPath: "/Volumes/\(volName)", isDirectory: true)
            result.append(BreadcrumbSegment(
                title: volName,
                url: running,
                isVolumeRoot: true,
                sfSymbol: "externaldrive.fill"
            ))
            for comp in components.dropFirst(3) where comp != "/" {
                running = running.appendingPathComponent(comp, isDirectory: true)
                result.append(BreadcrumbSegment(title: comp, url: running))
            }
            return result
        }

        result.append(BreadcrumbSegment(
            title: "/",
            url: running,
            isVolumeRoot: true,
            sfSymbol: "internaldrive.fill"
        ))
        for comp in components where comp != "/" {
            running = running.appendingPathComponent(comp, isDirectory: true)
            result.append(BreadcrumbSegment(title: comp, url: running))
        }
        return result
    }

    /// Parses & expands raw address bar input (`~`, `$ENV`, `${ENV}`, `file://`, Windows `\` slashes, surrounding quotes, relative paths).
    public static func resolveAddressInput(
        _ rawInput: String,
        relativeTo currentDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        var text = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Strip matching surrounding quotes (`"/path/to/dir"` or `'/path/to/dir'`).
        if (text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("'") && text.hasSuffix("'")) {
            if text.count >= 2 {
                text = String(text.dropFirst().dropLast())
            }
        }

        if text.hasPrefix("file://"), let fileURL = URL(string: text), fileURL.isFileURL {
            return fileURL.standardizedFileURL
        }

        // Normalize pasted Windows-style backslashes when there are no shell-escaped spaces.
        if text.contains("\\") && !text.contains("\\ ") {
            text = text.replacingOccurrences(of: "\\", with: "/")
        } else if text.contains("\\ ") {
            text = text.replacingOccurrences(of: "\\ ", with: " ")
        }

        // Expand `$VAR` and `${VAR}`.
        text = expandEnvironmentVariables(in: text, environment: environment)

        // Expand `~` or `~/...`
        let homePath = homeDirectory.standardizedFileURL.path
        if text == "~" {
            text = homePath
        } else if text.hasPrefix("~/") {
            text = homePath + String(text.dropFirst(1))
        }

        if text.hasPrefix("/") {
            return URL(fileURLWithPath: text).standardizedFileURL
        }
        return URL(fileURLWithPath: text, relativeTo: currentDirectory).standardizedFileURL
    }

    private static func expandEnvironmentVariables(
        in input: String,
        environment: [String: String]
    ) -> String {
        guard input.contains("$") else { return input }
        var output = ""
        var index = input.startIndex
        while index < input.endIndex {
            let ch = input[index]
            if ch == "$" {
                let next = input.index(after: index)
                if next < input.endIndex && input[next] == "{" {
                    let varStart = input.index(after: next)
                    if let closeBrace = input[varStart...].firstIndex(of: "}") {
                        let key = String(input[varStart..<closeBrace])
                        if let val = environment[key] {
                            output.append(val)
                        }
                        index = input.index(after: closeBrace)
                        continue
                    }
                } else if next < input.endIndex {
                    var end = next
                    while end < input.endIndex && (input[end].isLetter || input[end].isNumber || input[end] == "_") {
                        end = input.index(after: end)
                    }
                    if end > next {
                        let key = String(input[next..<end])
                        if let val = environment[key] {
                            output.append(val)
                        }
                        index = end
                        continue
                    }
                }
            }
            output.append(ch)
            index = input.index(after: index)
        }
        return output
    }
}

// MARK: - Pane Tab & Saved Workspace State

public struct PaneTabModel: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public var directoryURL: URL
    public var customTitle: String?
    public var isPinned: Bool
    public var backHistory: [URL]
    public var forwardHistory: [URL]
    /// Auto-selected & scrolled-to child folder when ascending via `Backspace` / `Cmd+Up`.
    public var lastExitedChildURL: URL?
    public var viewMode: ViewMode
    public var sortDescriptor: SortDescriptor
    public var inlineFilterText: String
    public var selectedURLs: Set<URL>
    public var focusedURL: URL?

    public var displayTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        let name = directoryURL.lastPathComponent
        return (name.isEmpty || name == "/") ? (Host.current().localizedName ?? "Macintosh HD") : name
    }

    public init(
        id: UUID = UUID(),
        directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        customTitle: String? = nil,
        isPinned: Bool = false,
        backHistory: [URL] = [],
        forwardHistory: [URL] = [],
        lastExitedChildURL: URL? = nil,
        viewMode: ViewMode = .details,
        sortDescriptor: SortDescriptor = .default,
        inlineFilterText: String = "",
        selectedURLs: Set<URL> = [],
        focusedURL: URL? = nil
    ) {
        self.id = id
        self.directoryURL = directoryURL.standardizedFileURL
        self.customTitle = customTitle
        self.isPinned = isPinned
        self.backHistory = backHistory
        self.forwardHistory = forwardHistory
        self.lastExitedChildURL = lastExitedChildURL
        self.viewMode = viewMode
        self.sortDescriptor = sortDescriptor
        self.inlineFilterText = inlineFilterText
        self.selectedURLs = selectedURLs
        self.focusedURL = focusedURL
    }

    public mutating func navigate(to destination: URL) {
        let target = destination.standardizedFileURL
        guard target != directoryURL else { return }
        // If ascending directly to immediate parent, record exited child so parent view selects it!
        if directoryURL.deletingLastPathComponent().standardizedFileURL == target {
            lastExitedChildURL = directoryURL
        } else {
            lastExitedChildURL = nil
        }
        backHistory.append(directoryURL)
        forwardHistory.removeAll()
        directoryURL = target
        inlineFilterText = ""
        selectedURLs = lastExitedChildURL.map { [$0] } ?? []
        focusedURL = lastExitedChildURL
    }

    public mutating func goBack() -> Bool {
        guard let previous = backHistory.popLast() else { return false }
        forwardHistory.append(directoryURL)
        directoryURL = previous
        inlineFilterText = ""
        selectedURLs = []
        focusedURL = nil
        return true
    }

    public mutating func goForward() -> Bool {
        guard let next = forwardHistory.popLast() else { return false }
        backHistory.append(directoryURL)
        directoryURL = next
        inlineFilterText = ""
        selectedURLs = []
        focusedURL = nil
        return true
    }
}

public struct SavedWorkspace: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public var name: String
    public var layout: PaneLayout
    public var activeSlot: PaneSlot
    public var tabsBySlot: [PaneSlot: [PaneTabModel]]
    public var syncBrowsingEnabled: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        layout: PaneLayout = .dualHorizontal,
        activeSlot: PaneSlot = .primary,
        tabsBySlot: [PaneSlot: [PaneTabModel]] = [:],
        syncBrowsingEnabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.layout = layout
        self.activeSlot = activeSlot
        self.tabsBySlot = tabsBySlot
        self.syncBrowsingEnabled = syncBrowsingEnabled
    }
}
