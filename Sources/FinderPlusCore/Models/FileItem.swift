import Foundation
import UniformTypeIdentifiers

// MARK: - Cut State

/// Visual & clipboard state for non-destructive `Cmd+X` file cut.
/// Cut items remain untouched on disk and render at `ThemeTokens.cutPendingAlpha` (`0.45`) until `Cmd+V`.
public enum CutState: String, Sendable, Hashable, Codable, CaseIterable {
    case normal
    case cutPending

    public var isCutPending: Bool { self == .cutPending }
}

// MARK: - Finder Tags

/// Native macOS Finder label color indices (0...7) stored in `com.apple.metadata:_kMDItemUserTags`.
public enum FinderTagColor: Int, Sendable, Hashable, Codable, CaseIterable {
    case none = 0
    case gray = 1
    case green = 2
    case purple = 3
    case blue = 4
    case yellow = 5
    case red = 6
    case orange = 7

    public var displayName: String {
        switch self {
        case .none: "None"
        case .gray: "Gray"
        case .green: "Green"
        case .purple: "Purple"
        case .blue: "Blue"
        case .yellow: "Yellow"
        case .red: "Red"
        case .orange: "Orange"
        }
    }

    public var dotHex: UInt32 {
        switch self {
        case .none: 0x8A909E
        case .gray: 0x8E8E93
        case .green: 0x32D74B
        case .purple: 0xBF5AF2
        case .blue: 0x0A84FF
        case .yellow: 0xFFD60A
        case .red: 0xFF453A
        case .orange: 0xFF9F0A
        }
    }

    public static func fromTagLabel(_ raw: String) -> (name: String, color: FinderTagColor) {
        let parts = raw.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let tagName = String(parts.first ?? Substring(raw))
        if parts.count == 2, let idx = Int(parts[1]), let parsed = FinderTagColor(rawValue: idx) {
            return (tagName, parsed)
        }
        switch tagName.lowercased() {
        case "red", "红色": return (tagName, .red)
        case "orange", "橙色": return (tagName, .orange)
        case "yellow", "黄色": return (tagName, .yellow)
        case "green", "绿色": return (tagName, .green)
        case "blue", "蓝色": return (tagName, .blue)
        case "purple", "紫色": return (tagName, .purple)
        case "gray", "grey", "灰色": return (tagName, .gray)
        default: return (tagName, .none)
        }
    }
}

public struct FinderTag: Sendable, Hashable, Codable, Identifiable {
    public var id: String { "\(name):\(color.rawValue)" }
    public let name: String
    public let color: FinderTagColor

    public init(name: String, color: FinderTagColor = .none) {
        self.name = name
        self.color = color
    }

    /// Raw string serialized into `NSURLTagNamesKey` / `_kMDItemUserTags`.
    public var xattrRepresentation: String {
        color == .none ? name : "\(name)\n\(color.rawValue)"
    }
}

// MARK: - Git Status

public enum GitFileStatus: String, Sendable, Hashable, Codable, CaseIterable, Comparable {
    case conflicted
    case modified
    case staged
    case added
    case renamed
    case deleted
    case untracked
    case ignored
    case unmodified

    public var badgeSymbol: String? {
        switch self {
        case .conflicted: "!"
        case .modified: "M"
        case .staged: "S"
        case .added: "A"
        case .renamed: "R"
        case .deleted: "D"
        case .untracked: "U"
        case .ignored, .unmodified: nil
        }
    }

    public var sortRank: Int {
        switch self {
        case .conflicted: 0
        case .modified: 1
        case .staged: 2
        case .added: 3
        case .renamed: 4
        case .deleted: 5
        case .untracked: 6
        case .unmodified: 7
        case .ignored: 8
        }
    }

    public static func < (lhs: GitFileStatus, rhs: GitFileStatus) -> Bool {
        lhs.sortRank < rhs.sortRank
    }
}

public struct GitRepositoryStatus: Sendable, Hashable, Codable {
    public let rootURL: URL
    public let branchName: String
    public let aheadCount: Int
    public let behindCount: Int
    public let modifiedCount: Int
    public let stagedCount: Int
    public let untrackedCount: Int
    public let conflictedCount: Int
    public let fileStatuses: [URL: GitFileStatus]

    public var isDirty: Bool {
        modifiedCount > 0 || stagedCount > 0 || untrackedCount > 0 || conflictedCount > 0
    }

    public init(
        rootURL: URL,
        branchName: String,
        aheadCount: Int = 0,
        behindCount: Int = 0,
        modifiedCount: Int = 0,
        stagedCount: Int = 0,
        untrackedCount: Int = 0,
        conflictedCount: Int = 0,
        fileStatuses: [URL: GitFileStatus] = [:]
    ) {
        self.rootURL = rootURL
        self.branchName = branchName
        self.aheadCount = aheadCount
        self.behindCount = behindCount
        self.modifiedCount = modifiedCount
        self.stagedCount = stagedCount
        self.untrackedCount = untrackedCount
        self.conflictedCount = conflictedCount
        self.fileStatuses = fileStatuses
    }
}

// MARK: - POSIX Permissions

public struct FilePermissions: Sendable, Hashable, Codable {
    public let posixMode: UInt16
    public let ownerID: UInt32
    public let groupID: UInt32
    public let isReadable: Bool
    public let isWritable: Bool
    public let isExecutable: Bool

    public init(
        posixMode: UInt16 = 0o644,
        ownerID: UInt32 = 0,
        groupID: UInt32 = 0,
        isReadable: Bool = true,
        isWritable: Bool = true,
        isExecutable: Bool = false
    ) {
        self.posixMode = posixMode & 0o7777
        self.ownerID = ownerID
        self.groupID = groupID
        self.isReadable = isReadable
        self.isWritable = isWritable
        self.isExecutable = isExecutable
    }

    public static let defaultFile = FilePermissions(posixMode: 0o644, isReadable: true, isWritable: true, isExecutable: false)
    public static let defaultDirectory = FilePermissions(posixMode: 0o755, isReadable: true, isWritable: true, isExecutable: true)

    public var octalString: String {
        String(posixMode & 0o777, radix: 8)
    }

    public func symbolicString(isDirectory: Bool = false, isSymlink: Bool = false) -> String {
        let prefix: Character = isSymlink ? "l" : (isDirectory ? "d" : "-")
        let m = posixMode
        let chars: [Character] = [
            prefix,
            (m & 0o400) != 0 ? "r" : "-",
            (m & 0o200) != 0 ? "w" : "-",
            (m & 0o100) != 0 ? "x" : "-",
            (m & 0o040) != 0 ? "r" : "-",
            (m & 0o020) != 0 ? "w" : "-",
            (m & 0o010) != 0 ? "x" : "-",
            (m & 0o004) != 0 ? "r" : "-",
            (m & 0o002) != 0 ? "w" : "-",
            (m & 0o001) != 0 ? "x" : "-"
        ]
        return String(chars)
    }
}

// MARK: - Lightweight Sendable Icon Descriptor (No NSImage inside FileItem!)

public struct FileIconDescriptor: Sendable, Hashable, Codable {
    public let contentTypeIdentifier: String
    public let fileExtension: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isSymlink: Bool
    public let isAlias: Bool
    /// Set only when custom bundle icon lookup is needed (e.g. `.app` bundles).
    public let customBundleURL: URL?

    public init(
        contentTypeIdentifier: String,
        fileExtension: String,
        isDirectory: Bool,
        isPackage: Bool = false,
        isSymlink: Bool = false,
        isAlias: Bool = false,
        customBundleURL: URL? = nil
    ) {
        self.contentTypeIdentifier = contentTypeIdentifier
        self.fileExtension = fileExtension
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.isSymlink = isSymlink
        self.isAlias = isAlias
        self.customBundleURL = customBundleURL
    }

    /// Fast cache key for shared generic UTType/folder icons across 100k+ items.
    public var genericCacheKey: String {
        if let customBundleURL {
            return "bundle:\(customBundleURL.path)"
        }
        return "\(isDirectory ? "D" : "F"):\(isPackage ? "P" : "-"):\(isSymlink ? "L" : "-"):\(contentTypeIdentifier):\(fileExtension)"
    }
}

// MARK: - Smart F2 Rename Stem Cycle (`stem -> baseStem -> fullName -> extensionOnly`)

public enum RenameSelectionStage: Int, Sendable, Hashable, Codable, CaseIterable {
    case primaryStem = 0
    case baseStem = 1
    case fullName = 2
    case extensionOnly = 3
}

// MARK: - FileItem

/// Immutable-friendly, zero-NSImage `Sendable` value model populated directly from `getattrlistbulk`.
public struct FileItem: Identifiable, Sendable, Hashable, Codable {
    public var id: URL { url }

    public let url: URL
    public let name: String
    /// Filename without its final extension (`"archive.tar"` for `"archive.tar.gz"`, `".gitignore"` for `".gitignore"`).
    public let stem: String
    /// Base stem before compound extensions (`"archive"` for `"archive.tar.gz"`).
    public let baseStem: String
    /// Final extension without leading dot (`"gz"` for `"archive.tar.gz"`, `""` for folders or `".gitignore"`).
    public let ext: String

    /// Effective logical display size (for files: `logicalSize`; for folders: updated when recursive size completes).
    public var size: Int64
    public let logicalSize: Int64
    public let allocatedSize: Int64

    public let modificationDate: Date
    public var modDate: Date { modificationDate }
    public let creationDate: Date

    public let isDirectory: Bool
    public let isPackage: Bool
    public let isSymlink: Bool
    public let isAlias: Bool
    public let isHidden: Bool

    public let permissions: FilePermissions
    public var posixPermissions: UInt16 { permissions.posixMode }

    public var finderTags: [FinderTag]
    public var gitStatus: GitFileStatus
    public let contentTypeIdentifier: String
    public let iconDescriptor: FileIconDescriptor
    public var cutState: CutState

    public let inode: UInt64
    /// Optional immediate directory entry count from `ATTR_DIR_ENTRYCOUNT` (`0` extra syscalls in `getattrlistbulk`).
    public let childCount: Int?

    public init(
        url: URL,
        name: String? = nil,
        stem: String? = nil,
        baseStem: String? = nil,
        ext: String? = nil,
        size: Int64? = nil,
        logicalSize: Int64 = 0,
        allocatedSize: Int64? = nil,
        modificationDate: Date = .distantPast,
        creationDate: Date? = nil,
        isDirectory: Bool = false,
        isPackage: Bool = false,
        isSymlink: Bool = false,
        isAlias: Bool = false,
        isHidden: Bool? = nil,
        permissions: FilePermissions? = nil,
        finderTags: [FinderTag] = [],
        gitStatus: GitFileStatus = .unmodified,
        contentTypeIdentifier: String? = nil,
        cutState: CutState = .normal,
        inode: UInt64 = 0,
        childCount: Int? = nil
    ) {
        let resolvedName = name ?? url.lastPathComponent
        let split = Self.splitFilename(resolvedName, isDirectory: isDirectory, isPackage: isPackage)
        let resolvedStem = stem ?? split.stem
        let resolvedBaseStem = baseStem ?? split.baseStem
        let resolvedExt = ext ?? split.ext
        let resolvedCTI = contentTypeIdentifier ?? Self.inferContentTypeIdentifier(
            ext: resolvedExt,
            isDirectory: isDirectory,
            isPackage: isPackage,
            isSymlink: isSymlink
        )

        self.url = url
        self.name = resolvedName
        self.stem = resolvedStem
        self.baseStem = resolvedBaseStem
        self.ext = resolvedExt
        self.logicalSize = logicalSize
        self.allocatedSize = allocatedSize ?? logicalSize
        self.size = size ?? logicalSize
        self.modificationDate = modificationDate
        self.creationDate = creationDate ?? modificationDate
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.isSymlink = isSymlink
        self.isAlias = isAlias
        self.isHidden = isHidden ?? resolvedName.hasPrefix(".")
        self.permissions = permissions ?? (isDirectory ? .defaultDirectory : .defaultFile)
        self.finderTags = finderTags
        self.gitStatus = gitStatus
        self.contentTypeIdentifier = resolvedCTI
        self.iconDescriptor = FileIconDescriptor(
            contentTypeIdentifier: resolvedCTI,
            fileExtension: resolvedExt.lowercased(),
            isDirectory: isDirectory,
            isPackage: isPackage,
            isSymlink: isSymlink,
            isAlias: isAlias,
            customBundleURL: isPackage ? url : nil
        )
        self.cutState = cutState
        self.inode = inode
        self.childCount = childCount
    }

    /// True for navigable folders (excludes `.app` / `.bundle` packages when `treatPackagesAsFiles` is true).
    public func isFolderForSorting(treatPackagesAsFiles: Bool = true) -> Bool {
        if !isDirectory { return false }
        if treatPackagesAsFiles && isPackage { return false }
        return true
    }

    public var contentType: UTType {
        UTType(contentTypeIdentifier)
            ?? (isDirectory ? (isPackage ? .package : .folder) : (UTType(filenameExtension: ext) ?? .data))
    }

    public var kindDescription: String {
        if isPackage { return "Application / Package" }
        if isDirectory { return "Folder" }
        if isSymlink { return "Alias / Symlink" }
        if ext.isEmpty { return "Document" }
        return "\(ext.uppercased()) File"
    }

    public var isCutPending: Bool {
        cutState == .cutPending
    }

    // MARK: - Filename Stem Splitting & F2 Selection Cycle

    public static func splitFilename(
        _ filename: String,
        isDirectory: Bool = false,
        isPackage: Bool = false
    ) -> (stem: String, baseStem: String, ext: String) {
        if isDirectory && !isPackage {
            return (filename, filename, "")
        }
        guard let lastDot = filename.lastIndex(of: "."),
              lastDot != filename.startIndex else {
            return (filename, filename, "")
        }
        let primaryStem = String(filename[..<lastDot])
        let ext = String(filename[filename.index(after: lastDot)...])
        if ext.isEmpty {
            return (filename, filename, "")
        }

        // Check multi-part archive/compound extensions such as `.tar.gz`, `.d.ts`, `.test.swift`.
        if let firstDot = primaryStem.firstIndex(of: "."),
           firstDot != primaryStem.startIndex {
            let base = String(primaryStem[..<firstDot])
            return (primaryStem, base, ext)
        }
        return (primaryStem, primaryStem, ext)
    }

    /// Computes the UTF-16 `NSRange` to select in an inline `NSTextField`/`NSTextView` during `F2` rename,
    /// along with the next stage when `F2` is pressed repeatedly (`Directory Opus 13` smart cycle).
    public static func renameSelection(
        for currentName: String,
        isDirectory: Bool = false,
        isPackage: Bool = false,
        stage: RenameSelectionStage = .primaryStem
    ) -> (range: NSRange, resolvedStage: RenameSelectionStage, nextStage: RenameSelectionStage) {
        let nsName = currentName as NSString
        let fullRange = NSRange(location: 0, length: nsName.length)
        let split = splitFilename(currentName, isDirectory: isDirectory, isPackage: isPackage)

        if split.ext.isEmpty {
            return (fullRange, .fullName, .fullName)
        }

        let primaryRange = NSRange(location: 0, length: (split.stem as NSString).length)
        let baseRange = NSRange(location: 0, length: (split.baseStem as NSString).length)
        let extStart = (split.stem as NSString).length + 1
        let extRange = NSRange(location: extStart, length: max(0, nsName.length - extStart))
        let hasDistinctBase = split.baseStem != split.stem

        switch stage {
        case .primaryStem:
            return (primaryRange, .primaryStem, hasDistinctBase ? .baseStem : .fullName)
        case .baseStem:
            if hasDistinctBase {
                return (baseRange, .baseStem, .fullName)
            }
            return (fullRange, .fullName, .extensionOnly)
        case .fullName:
            return (fullRange, .fullName, .extensionOnly)
        case .extensionOnly:
            return (extRange, .extensionOnly, .primaryStem)
        }
    }

    public static func inferContentTypeIdentifier(
        ext: String,
        isDirectory: Bool,
        isPackage: Bool,
        isSymlink: Bool
    ) -> String {
        if isPackage {
            if ext.caseInsensitiveCompare("app") == .orderedSame {
                return UTType.applicationBundle.identifier
            }
            return UTType.package.identifier
        }
        if isDirectory {
            return UTType.folder.identifier
        }
        if isSymlink {
            return UTType.symbolicLink.identifier
        }
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
            return ut.identifier
        }
        return UTType.data.identifier
    }
}

// MARK: - Directory Snapshot

public struct DirectorySnapshot: Sendable, Hashable, Codable {
    public let directoryURL: URL
    public let items: [FileItem]
    public let scanDurationMicroseconds: UInt64
    public let totalLogicalBytes: Int64
    public let maxSiblingLogicalBytes: Int64
    public let scannedAt: Date

    public init(
        directoryURL: URL,
        items: [FileItem],
        scanDurationMicroseconds: UInt64 = 0,
        scannedAt: Date = Date()
    ) {
        self.directoryURL = directoryURL
        self.items = items
        self.scanDurationMicroseconds = scanDurationMicroseconds
        var sum: Int64 = 0
        var maxBytes: Int64 = 0
        for item in items {
            sum += item.logicalSize
            if item.logicalSize > maxBytes {
                maxBytes = item.logicalSize
            }
        }
        self.totalLogicalBytes = sum
        self.maxSiblingLogicalBytes = maxBytes
        self.scannedAt = scannedAt
    }
}

// MARK: - Preview Samples

extension FileItem {
    public static let previewSamples: [FileItem] = {
        let now = Date()
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("projects/finder-plus", isDirectory: true)
        return [
            FileItem(
                url: base.appendingPathComponent("Sources", isDirectory: true),
                logicalSize: 0,
                modificationDate: now,
                isDirectory: true,
                gitStatus: .modified,
                childCount: 6
            ),
            FileItem(
                url: base.appendingPathComponent("docs", isDirectory: true),
                logicalSize: 0,
                modificationDate: now.addingTimeInterval(-120),
                isDirectory: true,
                finderTags: [FinderTag(name: "Architecture", color: .blue)],
                childCount: 2
            ),
            FileItem(
                url: base.appendingPathComponent("Package.swift"),
                logicalSize: 3_480,
                allocatedSize: 4_096,
                modificationDate: now.addingTimeInterval(-30),
                gitStatus: .added
            ),
            FileItem(
                url: base.appendingPathComponent("release-v1.0.tar.gz"),
                logicalSize: 18_450_944,
                allocatedSize: 18_452_480,
                modificationDate: now.addingTimeInterval(-3_600)
            ),
            FileItem(
                url: base.appendingPathComponent(".gitignore"),
                logicalSize: 104,
                allocatedSize: 4_096,
                modificationDate: now.addingTimeInterval(-600),
                isHidden: true
            ),
            FileItem(
                url: base.appendingPathComponent("old-draft.md"),
                logicalSize: 4_120,
                allocatedSize: 8_192,
                modificationDate: now.addingTimeInterval(-7_200),
                cutState: .cutPending
            )
        ]
    }()
}
