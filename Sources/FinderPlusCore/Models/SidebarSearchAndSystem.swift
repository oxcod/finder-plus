import Foundation

// MARK: - Sidebar & Mounted Volumes

public enum SidebarSection: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case favorites
    case volumes
    case iCloud
    case tags
    case recent

    public var id: String { rawValue }

    public var headerTitle: String {
        switch self {
        case .favorites: "Favorites"
        case .volumes: "Volumes"
        case .iCloud: "Cloud"
        case .tags: "Tags"
        case .recent: "Recent"
        }
    }
}

public struct SidebarItem: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public var title: String
    public var url: URL?
    public var tagFilter: FinderTag?
    public var section: SidebarSection
    public var sfSymbol: String
    public var subtitle: String?
    public var usageFraction: Double?
    public var isEjectable: Bool
    public var isPinned: Bool

    public init(
        id: String,
        title: String,
        url: URL? = nil,
        tagFilter: FinderTag? = nil,
        section: SidebarSection,
        sfSymbol: String,
        subtitle: String? = nil,
        usageFraction: Double? = nil,
        isEjectable: Bool = false,
        isPinned: Bool = true
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.tagFilter = tagFilter
        self.section = section
        self.sfSymbol = sfSymbol
        self.subtitle = subtitle
        self.usageFraction = usageFraction
        self.isEjectable = isEjectable
        self.isPinned = isPinned
    }

    public static func defaultFavorites(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [SidebarItem] {
        [
            SidebarItem(id: "fav:home", title: "Home", url: home, section: .favorites, sfSymbol: "house"),
            SidebarItem(id: "fav:desktop", title: "Desktop", url: home.appendingPathComponent("Desktop", isDirectory: true), section: .favorites, sfSymbol: "menubar.dock.rectangle"),
            SidebarItem(id: "fav:downloads", title: "Downloads", url: home.appendingPathComponent("Downloads", isDirectory: true), section: .favorites, sfSymbol: "arrow.down.circle"),
            SidebarItem(id: "fav:documents", title: "Documents", url: home.appendingPathComponent("Documents", isDirectory: true), section: .favorites, sfSymbol: "doc.text"),
            SidebarItem(id: "fav:projects", title: "projects", url: home.appendingPathComponent("projects", isDirectory: true), section: .favorites, sfSymbol: "hammer"),
            SidebarItem(id: "fav:applications", title: "Applications", url: URL(fileURLWithPath: "/Applications", isDirectory: true), section: .favorites, sfSymbol: "app.badge")
        ]
    }
}

public struct VolumeInfo: Sendable, Hashable, Codable, Identifiable {
    public var id: URL { mountPoint }
    public let name: String
    public let mountPoint: URL
    public let fileSystemType: String
    public let totalCapacityBytes: Int64
    public let availableCapacityBytes: Int64
    public let isInternal: Bool
    public let isRemovable: Bool
    public let isEjectable: Bool
    public let isNetwork: Bool
    public let isReadOnly: Bool

    public var usedCapacityBytes: Int64 {
        max(0, totalCapacityBytes - availableCapacityBytes)
    }

    public var usageFraction: Double {
        guard totalCapacityBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(usedCapacityBytes) / Double(totalCapacityBytes)))
    }

    public init(
        name: String,
        mountPoint: URL,
        fileSystemType: String = "apfs",
        totalCapacityBytes: Int64,
        availableCapacityBytes: Int64,
        isInternal: Bool = true,
        isRemovable: Bool = false,
        isEjectable: Bool = false,
        isNetwork: Bool = false,
        isReadOnly: Bool = false
    ) {
        self.name = name
        self.mountPoint = mountPoint.standardizedFileURL
        self.fileSystemType = fileSystemType
        self.totalCapacityBytes = totalCapacityBytes
        self.availableCapacityBytes = availableCapacityBytes
        self.isInternal = isInternal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isNetwork = isNetwork
        self.isReadOnly = isReadOnly
    }
}

// MARK: - FSEvents Directory Change Notifications

public struct DirectoryChangeFlags: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let created                  = DirectoryChangeFlags(rawValue: 1 << 0)
    public static let modified                 = DirectoryChangeFlags(rawValue: 1 << 1)
    public static let removed                  = DirectoryChangeFlags(rawValue: 1 << 2)
    public static let renamed                  = DirectoryChangeFlags(rawValue: 1 << 3)
    public static let attributesChanged        = DirectoryChangeFlags(rawValue: 1 << 4)
    public static let rootChanged              = DirectoryChangeFlags(rawValue: 1 << 5)
    public static let mustRescanSubdirectories = DirectoryChangeFlags(rawValue: 1 << 6)
}

public struct DirectoryChangeEvent: Sendable, Hashable, Codable {
    public let watchedDirectoryURL: URL
    public let affectedURLs: [URL]
    public let flags: DirectoryChangeFlags
    public let timestamp: Date

    public init(
        watchedDirectoryURL: URL,
        affectedURLs: [URL],
        flags: DirectoryChangeFlags,
        timestamp: Date = Date()
    ) {
        self.watchedDirectoryURL = watchedDirectoryURL
        self.affectedURLs = affectedURLs
        self.flags = flags
        self.timestamp = timestamp
    }
}

// MARK: - Everything-Grade Search Query & Results

public enum SearchMode: String, Sendable, Hashable, Codable, CaseIterable {
    /// Instant Voidtools Everything-grade direct filename/path search (`getattrlistbulk` / `fd`).
    case filename
    /// Ripgrep (`rg`) / streaming full-text content search.
    case content
    /// Spotlight (`mdfind`) metadata search fallback.
    case spotlight
}

public enum SearchScope: Sendable, Hashable, Codable {
    case currentDirectoryOnly
    case currentSubtree
    case userHome
    case entireMac
    case customRoots([URL])
}

public struct SearchQuery: Sendable, Hashable, Codable {
    public var text: String
    public var mode: SearchMode
    public var scope: SearchScope
    public var rootURL: URL
    public var includeHidden: Bool
    public var caseSensitive: Bool
    public var useRegex: Bool
    public var extensions: [String]
    public var minSizeBytes: Int64?
    public var maxSizeBytes: Int64?
    public var modifiedAfter: Date?
    public var modifiedBefore: Date?
    public var tagFilter: FinderTag?
    public var maxResults: Int
    public var excludedDirectoryNames: Set<String>

    public init(
        text: String,
        mode: SearchMode = .filename,
        scope: SearchScope = .currentSubtree,
        rootURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        includeHidden: Bool = true,
        caseSensitive: Bool = false,
        useRegex: Bool = false,
        extensions: [String] = [],
        minSizeBytes: Int64? = nil,
        maxSizeBytes: Int64? = nil,
        modifiedAfter: Date? = nil,
        modifiedBefore: Date? = nil,
        tagFilter: FinderTag? = nil,
        maxResults: Int = 2_000,
        excludedDirectoryNames: Set<String> = Set(AppSettings.defaultExcludedDirectoryNames)
    ) {
        self.text = text
        self.mode = mode
        self.scope = scope
        self.rootURL = rootURL
        self.includeHidden = includeHidden
        self.caseSensitive = caseSensitive
        self.useRegex = useRegex
        self.extensions = extensions
        self.minSizeBytes = minSizeBytes
        self.maxSizeBytes = maxSizeBytes
        self.modifiedAfter = modifiedAfter
        self.modifiedBefore = modifiedBefore
        self.tagFilter = tagFilter
        self.maxResults = maxResults
        self.excludedDirectoryNames = excludedDirectoryNames
    }

    /// Parses Voidtools Everything query tokens (`ext:swift,md`, `size:>10mb`, `dm:today`, `/regex/`) into a structured `SearchQuery`.
    public static func parseEverythingSyntax(
        _ rawInput: String,
        rootURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        mode: SearchMode = .filename,
        scope: SearchScope = .currentSubtree,
        excludedDirectoryNames: Set<String> = Set(AppSettings.defaultExcludedDirectoryNames)
    ) -> SearchQuery {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 && trimmed.hasPrefix("/") && trimmed.hasSuffix("/") {
            let pattern = String(trimmed.dropFirst().dropLast())
            return SearchQuery(
                text: pattern,
                mode: mode,
                scope: scope,
                rootURL: rootURL,
                useRegex: true,
                excludedDirectoryNames: excludedDirectoryNames
            )
        }

        var query = SearchQuery(
            text: "",
            mode: mode,
            scope: scope,
            rootURL: rootURL,
            excludedDirectoryNames: excludedDirectoryNames
        )
        var textParts: [String] = []
        let now = Date()

        for token in trimmed.split(whereSeparator: \.isWhitespace) {
            let part = String(token)
            let lower = part.lowercased()
            if lower.hasPrefix("ext:") {
                let rawExts = part.dropFirst(4)
                let parsed = rawExts.split(whereSeparator: { $0 == "," || $0 == ";" }).map {
                    $0.hasPrefix(".") ? String($0.dropFirst()).lowercased() : $0.lowercased()
                }.filter { !$0.isEmpty }
                query.extensions.append(contentsOf: parsed)
            } else if lower.hasPrefix("size:") {
                let spec = String(lower.dropFirst(5))
                if spec.hasPrefix(">="), let b = parseByteLiteral(String(spec.dropFirst(2))) {
                    query.minSizeBytes = b
                } else if spec.hasPrefix(">"), let b = parseByteLiteral(String(spec.dropFirst(1))) {
                    let (nextMin, overflow) = b.addingReportingOverflow(1)
                    if !overflow {
                        query.minSizeBytes = nextMin
                    }
                } else if spec.hasPrefix("<="), let b = parseByteLiteral(String(spec.dropFirst(2))) {
                    query.maxSizeBytes = b
                } else if spec.hasPrefix("<"), let b = parseByteLiteral(String(spec.dropFirst(1))) {
                    let (prevMax, overflow) = b.subtractingReportingOverflow(1)
                    if !overflow && prevMax >= 0 {
                        query.maxSizeBytes = prevMax
                    }
                }
            } else if lower == "dm:today" {
                query.modifiedAfter = Calendar.current.startOfDay(for: now)
            } else if lower == "dm:week" || lower == "dm:7d" {
                query.modifiedAfter = now.addingTimeInterval(-7 * 86_400)
            } else {
                textParts.append(part)
            }
        }
        query.text = textParts.joined(separator: " ")
        return query
    }

    static func parseByteLiteral(_ spec: String) -> Int64? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), !trimmed.hasPrefix("+") else {
            return nil
        }

        let multipliers: [(suffix: String, intMult: Int64, doubleMult: Double)] = [
            ("tb", 1_000_000_000_000, 1_000_000_000_000),
            ("gb", 1_000_000_000, 1_000_000_000),
            ("mb", 1_000_000, 1_000_000),
            ("kb", 1_000, 1_000),
            ("b", 1, 1)
        ]

        for (suffix, intMult, doubleMult) in multipliers where trimmed.hasSuffix(suffix) {
            let numStr = String(trimmed.dropLast(suffix.count))
            guard !numStr.isEmpty, !numStr.hasPrefix("-"), !numStr.hasPrefix("+") else {
                return nil
            }
            if let exactInt = Int64(numStr) {
                guard exactInt >= 0 else { return nil }
                let (product, overflow) = exactInt.multipliedReportingOverflow(by: intMult)
                return overflow ? nil : product
            }
            guard let value = Double(numStr), value.isFinite, value >= 0 else {
                return nil
            }
            let scaled = value * doubleMult
            guard scaled.isFinite, scaled >= 0 else {
                return nil
            }
            return Int64(exactly: scaled.rounded(.towardZero))
        }

        guard let rawBytes = Int64(trimmed), rawBytes >= 0 else {
            return nil
        }
        return rawBytes
    }
}

public struct SearchResult: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let item: FileItem
    public let matchedLineNumber: Int?
    public let matchedLinePreview: String?
    public let score: Double

    public init(
        id: String? = nil,
        item: FileItem,
        matchedLineNumber: Int? = nil,
        matchedLinePreview: String? = nil,
        score: Double = 1.0
    ) {
        self.id = id ?? "\(item.url.standardizedFileURL.path):\(matchedLineNumber ?? 0)"
        self.item = item
        self.matchedLineNumber = matchedLineNumber
        self.matchedLinePreview = matchedLinePreview
        self.score = score
    }
}

// MARK: - Detected External Apps & Verified Local Host Catalog

public enum ExternalAppCategory: String, Sendable, Hashable, Codable, CaseIterable {
    case terminal
    case editor
    case ide
    case archiver
    case media
    case cliTool
}

public struct DetectedExternalApp: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let name: String
    public let bundleIdentifier: String?
    public let appBundleURL: URL?
    public let cliExecutableURL: URL?
    public let category: ExternalAppCategory
    /// Template tokens supported: `{path}`, `{line}`
    public let openDirectoryArguments: [String]
    public let openFileArguments: [String]
    public let priorityRank: Int

    public init(
        id: String,
        name: String,
        bundleIdentifier: String? = nil,
        appBundleURL: URL? = nil,
        cliExecutableURL: URL? = nil,
        category: ExternalAppCategory,
        openDirectoryArguments: [String] = ["{path}"],
        openFileArguments: [String] = ["{path}"],
        priorityRank: Int = 100
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.appBundleURL = appBundleURL
        self.cliExecutableURL = cliExecutableURL
        self.category = category
        self.openDirectoryArguments = openDirectoryArguments
        self.openFileArguments = openFileArguments
        self.priorityRank = priorityRank
    }
}

/// Authoritative catalog of terminals, editors, IDEs, archivers, and fast search binaries
/// verified on this Apple M2 Max host (plus common macOS apps for dynamic discovery).
public enum KnownExternalAppCatalog {
    public struct CandidateSpec: Sendable {
        public let id: String
        public let name: String
        public let bundleIdentifier: String?
        public let candidateBundlePaths: [String]
        public let candidateCLIPaths: [String]
        public let category: ExternalAppCategory
        public let openDirectoryArguments: [String]
        public let openFileArguments: [String]
        public let priorityRank: Int
    }

    public static let candidates: [CandidateSpec] = [
        // Terminals (Ghostty, Kaku & Apple Terminal verified installed on host!)
        CandidateSpec(
            id: "com.mitchellh.ghostty",
            name: "Ghostty",
            bundleIdentifier: "com.mitchellh.ghostty",
            candidateBundlePaths: ["/Applications/Ghostty.app", "~/Applications/Ghostty.app"],
            candidateCLIPaths: ["/opt/homebrew/bin/ghostty", "/Applications/Ghostty.app/Contents/MacOS/ghostty"],
            category: .terminal,
            openDirectoryArguments: ["--working-directory={path}"],
            openFileArguments: ["-e", "{path}"],
            priorityRank: 1
        ),
        CandidateSpec(
            id: "fun.tw93.kaku",
            name: "Kaku",
            bundleIdentifier: "fun.tw93.kaku",
            candidateBundlePaths: ["/Applications/Kaku.app", "~/Applications/Kaku.app"],
            candidateCLIPaths: ["/Applications/Kaku.app/Contents/MacOS/kaku"],
            category: .terminal,
            openDirectoryArguments: ["start", "--cwd", "{path}"],
            openFileArguments: ["start", "{path}"],
            priorityRank: 2
        ),
        CandidateSpec(
            id: "com.googlecode.iterm2",
            name: "iTerm",
            bundleIdentifier: "com.googlecode.iterm2",
            candidateBundlePaths: ["/Applications/iTerm.app", "~/Applications/iTerm.app"],
            candidateCLIPaths: [],
            category: .terminal,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 3
        ),
        CandidateSpec(
            id: "dev.warp.Warp-Stable",
            name: "Warp",
            bundleIdentifier: "dev.warp.Warp-Stable",
            candidateBundlePaths: ["/Applications/Warp.app", "~/Applications/Warp.app"],
            candidateCLIPaths: [],
            category: .terminal,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 4
        ),
        CandidateSpec(
            id: "com.apple.Terminal",
            name: "Terminal",
            bundleIdentifier: "com.apple.Terminal",
            candidateBundlePaths: ["/System/Applications/Utilities/Terminal.app"],
            candidateCLIPaths: [],
            category: .terminal,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 10
        ),

        // Code Editors & AI IDEs (Antigravity, Zed, VS Code, Trae, Kiro, OpenCode verified on host!)
        CandidateSpec(
            id: "com.google.antigravity",
            name: "Antigravity",
            bundleIdentifier: "com.google.antigravity",
            candidateBundlePaths: ["/Applications/Antigravity.app", "~/Applications/Antigravity.app"],
            candidateCLIPaths: ["~/.local/bin/agy"],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 1
        ),
        CandidateSpec(
            id: "dev.zed.Zed",
            name: "Zed",
            bundleIdentifier: "dev.zed.Zed",
            candidateBundlePaths: ["/Applications/Zed.app", "~/Applications/Zed.app"],
            candidateCLIPaths: ["/Applications/Zed.app/Contents/MacOS/cli", "/opt/homebrew/bin/zed", "/usr/local/bin/zed"],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}:{line}"],
            priorityRank: 2
        ),
        CandidateSpec(
            id: "com.microsoft.VSCode",
            name: "Visual Studio Code",
            bundleIdentifier: "com.microsoft.VSCode",
            candidateBundlePaths: ["/Applications/Visual Studio Code.app", "~/Applications/Visual Studio Code.app"],
            candidateCLIPaths: [
                "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
                "/opt/homebrew/bin/code",
                "/usr/local/bin/code"
            ],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["--goto", "{path}:{line}"],
            priorityRank: 3
        ),
        CandidateSpec(
            id: "com.trae.app",
            name: "Trae",
            bundleIdentifier: "com.trae.app",
            candidateBundlePaths: ["/Applications/Trae.app", "~/Applications/Trae.app"],
            candidateCLIPaths: ["/Applications/Trae.app/Contents/Resources/app/bin/trae"],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["--goto", "{path}:{line}"],
            priorityRank: 4
        ),
        CandidateSpec(
            id: "dev.kiro.desktop",
            name: "Kiro",
            bundleIdentifier: "dev.kiro.desktop",
            candidateBundlePaths: ["/Applications/Kiro.app", "~/Applications/Kiro.app"],
            candidateCLIPaths: [],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 5
        ),
        CandidateSpec(
            id: "ai.opencode.desktop",
            name: "OpenCode",
            bundleIdentifier: "ai.opencode.desktop",
            candidateBundlePaths: ["/Applications/OpenCode.app", "~/Applications/OpenCode.app"],
            candidateCLIPaths: [],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 6
        ),
        CandidateSpec(
            id: "com.todesktop.230313mzl4w4u92",
            name: "Cursor",
            bundleIdentifier: "com.todesktop.230313mzl4w4u92",
            candidateBundlePaths: ["/Applications/Cursor.app", "~/Applications/Cursor.app"],
            candidateCLIPaths: ["/opt/homebrew/bin/cursor", "/usr/local/bin/cursor"],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["--goto", "{path}:{line}"],
            priorityRank: 7
        ),
        CandidateSpec(
            id: "com.jetbrains.air",
            name: "JetBrains Air",
            bundleIdentifier: "com.jetbrains.air",
            candidateBundlePaths: ["~/Applications/Air.app", "/Applications/Air.app"],
            candidateCLIPaths: [],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 8
        ),
        CandidateSpec(
            id: "abnerworks.Typora",
            name: "Typora",
            bundleIdentifier: "abnerworks.Typora",
            candidateBundlePaths: ["/Applications/Typora.app", "~/Applications/Typora.app"],
            candidateCLIPaths: [],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 9
        ),
        CandidateSpec(
            id: "com.tw93.miaoyan",
            name: "MiaoYan",
            bundleIdentifier: "com.tw93.miaoyan",
            candidateBundlePaths: ["/Applications/MiaoYan.app", "~/Applications/MiaoYan.app"],
            candidateCLIPaths: [],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 10
        ),
        CandidateSpec(
            id: "cli.neovim",
            name: "Neovim",
            bundleIdentifier: nil,
            candidateBundlePaths: [],
            candidateCLIPaths: ["/opt/homebrew/bin/nvim", "/usr/local/bin/nvim"],
            category: .editor,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["+{line}", "{path}"],
            priorityRank: 11
        ),

        // JetBrains & Apple IDEs (verified in ~/Applications!)
        CandidateSpec(
            id: "com.jetbrains.intellij",
            name: "IntelliJ IDEA",
            bundleIdentifier: "com.jetbrains.intellij",
            candidateBundlePaths: ["~/Applications/IntelliJ IDEA.app", "/Applications/IntelliJ IDEA.app"],
            candidateCLIPaths: [],
            category: .ide,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 12
        ),
        CandidateSpec(
            id: "com.jetbrains.WebStorm",
            name: "WebStorm",
            bundleIdentifier: "com.jetbrains.WebStorm",
            candidateBundlePaths: ["~/Applications/WebStorm.app", "/Applications/WebStorm.app"],
            candidateCLIPaths: [],
            category: .ide,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 13
        ),
        CandidateSpec(
            id: "com.jetbrains.CLion",
            name: "CLion",
            bundleIdentifier: "com.jetbrains.CLion",
            candidateBundlePaths: ["~/Applications/CLion.app", "/Applications/CLion.app"],
            candidateCLIPaths: [],
            category: .ide,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 14
        ),
        CandidateSpec(
            id: "com.jetbrains.datagrip",
            name: "DataGrip",
            bundleIdentifier: "com.jetbrains.datagrip",
            candidateBundlePaths: ["~/Applications/DataGrip.app", "/Applications/DataGrip.app"],
            candidateCLIPaths: [],
            category: .ide,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 15
        ),
        CandidateSpec(
            id: "com.google.android.studio",
            name: "Android Studio",
            bundleIdentifier: "com.google.android.studio",
            candidateBundlePaths: ["~/Applications/Android Studio.app", "/Applications/Android Studio.app"],
            candidateCLIPaths: [],
            category: .ide,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 16
        ),
        CandidateSpec(
            id: "com.apple.dt.Xcode",
            name: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            candidateBundlePaths: ["/Applications/Xcode.app"],
            candidateCLIPaths: ["/usr/bin/xed"],
            category: .ide,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["--line", "{line}", "{path}"],
            priorityRank: 17
        ),

        // Archiver & Media & Fast CLI Helpers (verified on host!)
        CandidateSpec(
            id: "com.aone.keka",
            name: "Keka",
            bundleIdentifier: "com.aone.keka",
            candidateBundlePaths: ["/Applications/Keka.app", "~/Applications/Keka.app"],
            candidateCLIPaths: [
                "/Applications/Keka.app/Contents/MacOS/keka7zz",
                "/Applications/Keka.app/Contents/MacOS/kekaunar",
                "/Applications/Keka.app/Contents/MacOS/Keka"
            ],
            category: .archiver,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 1
        ),
        CandidateSpec(
            id: "com.colliderli.iina",
            name: "IINA",
            bundleIdentifier: "com.colliderli.iina",
            candidateBundlePaths: ["/Applications/IINA.app", "~/Applications/IINA.app"],
            candidateCLIPaths: [],
            category: .media,
            openDirectoryArguments: ["{path}"],
            openFileArguments: ["{path}"],
            priorityRank: 1
        ),
        CandidateSpec(
            id: "cli.fd",
            name: "fd",
            bundleIdentifier: nil,
            candidateBundlePaths: [],
            candidateCLIPaths: ["/opt/homebrew/bin/fd", "/usr/local/bin/fd"],
            category: .cliTool,
            openDirectoryArguments: [],
            openFileArguments: [],
            priorityRank: 1
        ),
        CandidateSpec(
            id: "cli.rg",
            name: "ripgrep (rg)",
            bundleIdentifier: nil,
            candidateBundlePaths: [],
            candidateCLIPaths: ["/opt/homebrew/bin/rg", "/usr/local/bin/rg"],
            category: .cliTool,
            openDirectoryArguments: [],
            openFileArguments: [],
            priorityRank: 2
        )
    ]

    /// Probes disk synchronously (<0.5ms for ~25 stat calls) and returns every installed app/tool on this host.
    public static func probeCurrentHost(fileManager: FileManager = .default) -> [DetectedExternalApp] {
        let home = fileManager.homeDirectoryForCurrentUser.path
        func expand(_ p: String) -> String {
            p.hasPrefix("~/") ? home + String(p.dropFirst(1)) : p
        }

        var results: [DetectedExternalApp] = []
        for spec in candidates {
            let bundleURL = spec.candidateBundlePaths
                .map(expand)
                .first(where: { fileManager.fileExists(atPath: $0) })
                .map { URL(fileURLWithPath: $0, isDirectory: true) }

            let cliURL = spec.candidateCLIPaths
                .map(expand)
                .first(where: { fileManager.isExecutableFile(atPath: $0) })
                .map { URL(fileURLWithPath: $0) }

            guard bundleURL != nil || cliURL != nil else { continue }
            results.append(DetectedExternalApp(
                id: spec.id,
                name: spec.name,
                bundleIdentifier: spec.bundleIdentifier,
                appBundleURL: bundleURL,
                cliExecutableURL: cliURL,
                category: spec.category,
                openDirectoryArguments: spec.openDirectoryArguments,
                openFileArguments: spec.openFileArguments,
                priorityRank: spec.priorityRank
            ))
        }
        return results.sorted { $0.priorityRank < $1.priorityRank }
    }
}

// MARK: - macOS Finder Replacement & Atomic Rollback Models

public struct SystemIntegrationBackup: Sendable, Hashable, Codable {
    public let capturedAt: Date
    public let previousNSFileViewer: String?
    public let previousFolderHandlerBundleID: String?
    public let previousFinderCreateDesktop: Bool?
    public let previousFinderQuitMenuItem: Bool?

    public init(
        capturedAt: Date = Date(),
        previousNSFileViewer: String? = nil,
        previousFolderHandlerBundleID: String? = nil,
        previousFinderCreateDesktop: Bool? = nil,
        previousFinderQuitMenuItem: Bool? = nil
    ) {
        self.capturedAt = capturedAt
        self.previousNSFileViewer = previousNSFileViewer
        self.previousFolderHandlerBundleID = previousFolderHandlerBundleID
        self.previousFinderCreateDesktop = previousFinderCreateDesktop
        self.previousFinderQuitMenuItem = previousFinderQuitMenuItem
    }
}

public struct FinderReplacementStatus: Sendable, Hashable, Codable {
    public static let finderPlusBundleIdentifier = "com.finderplus.app"
    public static let appleFinderBundleIdentifier = "com.apple.finder"

    public let isNSFileViewerActive: Bool
    public let isDefaultFolderHandler: Bool
    public let currentNSFileViewer: String?
    public let currentFolderHandlerBundleID: String?
    public let isFinderQuitMenuEnabled: Bool
    public let isFinderDesktopHidden: Bool
    public let installedCLIPaths: [URL]
    public let hasBackupSnapshot: Bool

    public var isFullyActive: Bool {
        isNSFileViewerActive && isDefaultFolderHandler
    }

    public init(
        isNSFileViewerActive: Bool = false,
        isDefaultFolderHandler: Bool = false,
        currentNSFileViewer: String? = nil,
        currentFolderHandlerBundleID: String? = Self.appleFinderBundleIdentifier,
        isFinderQuitMenuEnabled: Bool = false,
        isFinderDesktopHidden: Bool = false,
        installedCLIPaths: [URL] = [],
        hasBackupSnapshot: Bool = false
    ) {
        self.isNSFileViewerActive = isNSFileViewerActive
        self.isDefaultFolderHandler = isDefaultFolderHandler
        self.currentNSFileViewer = currentNSFileViewer
        self.currentFolderHandlerBundleID = currentFolderHandlerBundleID
        self.isFinderQuitMenuEnabled = isFinderQuitMenuEnabled
        self.isFinderDesktopHidden = isFinderDesktopHidden
        self.installedCLIPaths = installedCLIPaths
        self.hasBackupSnapshot = hasBackupSnapshot
    }
}
