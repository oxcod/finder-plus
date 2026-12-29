import Foundation

// MARK: - Clipboard Operation (True Cmd+X Cut & Cmd+C Copy)

public enum ClipboardMode: String, Sendable, Hashable, Codable, CaseIterable {
    case copy
    case cut
}

public struct ClipboardOperation: Sendable, Hashable, Codable, Equatable {
    /// Custom `NSPasteboard.PasteboardType` raw identifier written alongside `public.file-url`.
    public static let pasteboardTypeName = "com.finderplus.clipboard-operation"

    public let mode: ClipboardMode
    public let sourceURLs: [URL]
    public let createdAt: Date

    public init(
        mode: ClipboardMode,
        sourceURLs: [URL],
        createdAt: Date = Date()
    ) {
        self.mode = mode
        self.sourceURLs = sourceURLs.map(\.standardizedFileURL)
        self.createdAt = createdAt
    }

    public static func copy(_ urls: [URL]) -> ClipboardOperation {
        ClipboardOperation(mode: .copy, sourceURLs: urls)
    }

    public static func cut(_ urls: [URL]) -> ClipboardOperation {
        ClipboardOperation(mode: .cut, sourceURLs: urls)
    }

    public var isCut: Bool { mode == .cut }

    public var cutURLSet: Set<URL> {
        mode == .cut ? Set(sourceURLs) : []
    }

    public func isItemCut(_ url: URL) -> Bool {
        guard mode == .cut else { return false }
        return sourceURLs.contains(url.standardizedFileURL)
    }
}

// MARK: - Merge-First Conflict Resolution

public enum ConflictResolution: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    /// Non-destructive recursive directory merge (default when both source and destination are folders).
    case merge
    /// Overwrites destination with source.
    case replace
    /// Preserves existing item and writes source under a disambiguated name (`report (2).pdf`).
    case keepBoth
    /// Leaves destination untouched and skips this item.
    case skip

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .merge: "Merge Folders"
        case .replace: "Replace"
        case .keepBoth: "Keep Both"
        case .skip: "Skip"
        }
    }
}

public struct FileConflict: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public let sourceURL: URL
    public let destinationURL: URL
    public let isDirectoryConflict: Bool
    public let sourceSize: Int64
    public let destinationSize: Int64
    public let sourceModificationDate: Date?
    public let destinationModificationDate: Date?
    public let remainingConflictsCount: Int

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        destinationURL: URL,
        isDirectoryConflict: Bool,
        sourceSize: Int64 = 0,
        destinationSize: Int64 = 0,
        sourceModificationDate: Date? = nil,
        destinationModificationDate: Date? = nil,
        remainingConflictsCount: Int = 0
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.isDirectoryConflict = isDirectoryConflict
        self.sourceSize = sourceSize
        self.destinationSize = destinationSize
        self.sourceModificationDate = sourceModificationDate
        self.destinationModificationDate = destinationModificationDate
        self.remainingConflictsCount = remainingConflictsCount
    }

    public var defaultResolution: ConflictResolution {
        isDirectoryConflict ? .merge : .keepBoth
    }

    public var isSourceNewer: Bool {
        guard let s = sourceModificationDate, let d = destinationModificationDate else { return false }
        return s > d
    }

    public var isSourceLarger: Bool {
        sourceSize > destinationSize
    }
}

public struct ConflictDecision: Sendable, Hashable, Codable {
    public let resolution: ConflictResolution
    public let applyToAll: Bool

    public init(resolution: ConflictResolution, applyToAll: Bool = false) {
        self.resolution = resolution
        self.applyToAll = applyToAll
    }
}

public typealias ConflictHandler = @Sendable (FileConflict) async -> ConflictDecision

// MARK: - File Operations, Progress & Footprints Undo Journal

public enum FileOperationKind: String, Sendable, Hashable, Codable, CaseIterable {
    case copy
    case move
    case cutPaste
    case rename
    case batchRename
    case createFolder
    case createFile
    case duplicate
    case trash
    case permanentDelete
    case createSymlink
    case setTags
    case setPermissions
    case extractArchive
    case createArchive
}

public struct FileOperationProgress: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public let kind: FileOperationKind
    public let completedFiles: Int
    public let totalFiles: Int
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let currentItemURL: URL?
    public let bytesPerSecond: Double?

    public init(
        id: UUID = UUID(),
        kind: FileOperationKind,
        completedFiles: Int,
        totalFiles: Int,
        completedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        currentItemURL: URL? = nil,
        bytesPerSecond: Double? = nil
    ) {
        self.id = id
        self.kind = kind
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.currentItemURL = currentItemURL
        self.bytesPerSecond = bytesPerSecond
    }

    public var fractionCompleted: Double {
        if totalBytes > 0 {
            return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
        }
        guard totalFiles > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(completedFiles) / Double(totalFiles)))
    }
}

public struct TrashRecord: Sendable, Hashable, Codable {
    public let originalURL: URL
    public let trashedURL: URL
    public let trashedAt: Date

    public init(originalURL: URL, trashedURL: URL, trashedAt: Date = Date()) {
        self.originalURL = originalURL
        self.trashedURL = trashedURL
        self.trashedAt = trashedAt
    }
}

/// Bloom-style "Footprints" audit & undo record powering `Cmd+Z` and `Cmd+Y` Operation History.
public struct OperationRecord: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public let kind: FileOperationKind
    public let summary: String
    public let sourceURLs: [URL]
    public let resultURLs: [URL]
    public let trashRecords: [TrashRecord]
    /// Original URL -> destination URL mapping used to reverse renames/moves cleanly.
    public let urlPairs: [URL: URL]
    public let timestamp: Date
    public let isUndoable: Bool
    public var wasUndone: Bool

    public init(
        id: UUID = UUID(),
        kind: FileOperationKind,
        summary: String,
        sourceURLs: [URL] = [],
        resultURLs: [URL] = [],
        trashRecords: [TrashRecord] = [],
        urlPairs: [URL: URL] = [:],
        timestamp: Date = Date(),
        isUndoable: Bool = true,
        wasUndone: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.sourceURLs = sourceURLs
        self.resultURLs = resultURLs
        self.trashRecords = trashRecords
        self.urlPairs = urlPairs
        self.timestamp = timestamp
        self.isUndoable = isUndoable
        self.wasUndone = wasUndone
    }
}

// MARK: - New File Templates (`Option+Cmd+N` & Right-Click `New File`)

public struct NewFileTemplate: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let displayName: String
    public let defaultStem: String
    public let fileExtension: String
    public let sfSymbol: String
    public let initialContents: String
    public let makeExecutable: Bool

    public var defaultFilename: String {
        fileExtension.isEmpty ? defaultStem : "\(defaultStem).\(fileExtension)"
    }

    public init(
        id: String,
        displayName: String,
        defaultStem: String = "Untitled",
        fileExtension: String,
        sfSymbol: String = "doc.badge.plus",
        initialContents: String = "",
        makeExecutable: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.defaultStem = defaultStem
        self.fileExtension = fileExtension
        self.sfSymbol = sfSymbol
        self.initialContents = initialContents
        self.makeExecutable = makeExecutable
    }

    public static let builtInTemplates: [NewFileTemplate] = [
        NewFileTemplate(id: "txt", displayName: "Plain Text (.txt)", defaultStem: "Untitled", fileExtension: "txt", sfSymbol: "doc.plaintext"),
        NewFileTemplate(id: "md", displayName: "Markdown (.md)", defaultStem: "Notes", fileExtension: "md", sfSymbol: "doc.richtext", initialContents: "# Notes\n\n"),
        NewFileTemplate(id: "swift", displayName: "Swift File (.swift)", defaultStem: "File", fileExtension: "swift", sfSymbol: "swift", initialContents: "import Foundation\n\n"),
        NewFileTemplate(id: "json", displayName: "JSON (.json)", defaultStem: "data", fileExtension: "json", sfSymbol: "curlybraces", initialContents: "{\n  \n}\n"),
        NewFileTemplate(id: "yaml", displayName: "YAML (.yaml)", defaultStem: "config", fileExtension: "yaml", sfSymbol: "list.bullet.indent", initialContents: "# Configuration\n"),
        NewFileTemplate(id: "py", displayName: "Python Script (.py)", defaultStem: "script", fileExtension: "py", sfSymbol: "chevron.left.forwardslash.chevron.right", initialContents: "#!/usr/bin/env python3\n\n\ndef main() -> None:\n    pass\n\n\nif __name__ == \"__main__\":\n    main()\n"),
        NewFileTemplate(id: "sh", displayName: "Shell Script (.sh, +x)", defaultStem: "script", fileExtension: "sh", sfSymbol: "terminal", initialContents: "#!/usr/bin/env zsh\nset -euo pipefail\n\n", makeExecutable: true),
        NewFileTemplate(id: "ts", displayName: "TypeScript (.ts)", defaultStem: "index", fileExtension: "ts", sfSymbol: "doc.text"),
        NewFileTemplate(id: "rs", displayName: "Rust Source (.rs)", defaultStem: "main", fileExtension: "rs", sfSymbol: "gearshape.2", initialContents: "fn main() {\n    println!(\"Hello, world!\");\n}\n"),
        NewFileTemplate(id: "html", displayName: "HTML5 (.html)", defaultStem: "index", fileExtension: "html", sfSymbol: "globe", initialContents: "<!doctype html>\n<html lang=\"en\">\n<head>\n  <meta charset=\"utf-8\">\n  <title>Document</title>\n</head>\n<body>\n</body>\n</html>\n"),
        NewFileTemplate(id: "empty", displayName: "Empty File (No Extension)", defaultStem: "Untitled", fileExtension: "", sfSymbol: "doc")
    ]
}

// MARK: - Checksums

public enum ChecksumAlgorithm: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case sha256 = "SHA-256"
    case sha512 = "SHA-512"
    case sha1 = "SHA-1"
    case md5 = "MD5"
    case crc32 = "CRC32"

    public var id: String { rawValue }
}

public struct ChecksumResult: Sendable, Hashable, Codable {
    public let url: URL
    public let algorithm: ChecksumAlgorithm
    public let hexDigest: String
    public let byteCount: Int64
    public let durationMilliseconds: Double

    public init(
        url: URL,
        algorithm: ChecksumAlgorithm,
        hexDigest: String,
        byteCount: Int64,
        durationMilliseconds: Double = 0
    ) {
        self.url = url
        self.algorithm = algorithm
        self.hexDigest = hexDigest
        self.byteCount = byteCount
        self.durationMilliseconds = durationMilliseconds
    }
}

// MARK: - Batch Rename Rules & Live-Diff Preview

public enum RenameTargetScope: String, Sendable, Hashable, Codable, CaseIterable {
    case stemOnly
    case fullName
    case extensionOnly
}

public enum CaseTransform: String, Sendable, Hashable, Codable, CaseIterable {
    case lowercase
    case uppercase
    case titleCase
    case snakeCase
    case kebabCase
}

public enum SequencePosition: String, Sendable, Hashable, Codable, CaseIterable {
    case prefix
    case suffix
    case replaceStem
}

public enum DateStampSource: String, Sendable, Hashable, Codable, CaseIterable {
    case modificationDate
    case creationDate
    case currentDate
}

public enum BatchRenameRule: Sendable, Hashable, Codable {
    case findReplace(
        find: String,
        replace: String,
        useRegex: Bool = false,
        caseInsensitive: Bool = false,
        scope: RenameTargetScope = .stemOnly
    )
    case addAffix(
        prefix: String = "",
        suffix: String = "",
        scope: RenameTargetScope = .stemOnly
    )
    case changeCase(
        CaseTransform,
        scope: RenameTargetScope = .stemOnly
    )
    case sequenceNumber(
        start: Int = 1,
        step: Int = 1,
        paddingDigits: Int = 2,
        separator: String = "_",
        position: SequencePosition = .suffix
    )
    case dateStamp(
        format: String = "yyyy-MM-dd",
        source: DateStampSource = .modificationDate,
        separator: String = "_",
        asPrefix: Bool = true
    )
    case replaceExtension(newExtension: String)
    case trimCharacters(count: Int, fromEnd: Bool = false, scope: RenameTargetScope = .stemOnly)
}

public struct BatchRenamePreviewItem: Sendable, Hashable, Codable, Identifiable {
    public var id: URL { sourceURL }
    public let sourceURL: URL
    public let originalName: String
    public let proposedName: String
    public let proposedURL: URL
    public let hasConflict: Bool
    public let validationError: String?

    public var isChanged: Bool { originalName != proposedName }
    public var canApply: Bool { isChanged && !hasConflict && validationError == nil }

    public init(
        sourceURL: URL,
        originalName: String,
        proposedName: String,
        proposedURL: URL,
        hasConflict: Bool = false,
        validationError: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.originalName = originalName
        self.proposedName = proposedName
        self.proposedURL = proposedURL
        self.hasConflict = hasConflict
        self.validationError = validationError
    }
}

public enum BatchRenameEvaluator {
    /// Deterministic pure evaluator for live-diff previews and unit tests.
    public static func evaluate(items: [FileItem], rules: [BatchRenameRule]) -> [BatchRenamePreviewItem] {
        var proposedNames: [String] = []
        proposedNames.reserveCapacity(items.count)

        let now = Date()
        for (index, item) in items.enumerated() {
            var currentName = item.name
            for rule in rules {
                currentName = applyRule(
                    rule,
                    to: currentName,
                    item: item,
                    index: index,
                    now: now
                )
            }
            proposedNames.append(currentName)
        }

        // Detect batch-internal duplicate collisions (case-insensitive on APFS default).
        var counts: [String: Int] = [:]
        for name in proposedNames {
            counts[name.lowercased(), default: 0] += 1
        }

        return zip(items, proposedNames).map { item, newName in
            let parent = item.url.deletingLastPathComponent()
            let proposedURL = parent.appendingPathComponent(newName, isDirectory: item.isDirectory)
            let validationError = validateFilename(newName)
            let duplicateInBatch = (counts[newName.lowercased()] ?? 0) > 1
            return BatchRenamePreviewItem(
                sourceURL: item.url,
                originalName: item.name,
                proposedName: newName,
                proposedURL: proposedURL,
                hasConflict: duplicateInBatch,
                validationError: validationError
            )
        }
    }

    public static func validateFilename(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Filename cannot be empty" }
        if trimmed == "." || trimmed == ".." { return "Reserved POSIX directory entry" }
        if name.contains("/") || name.contains("\0") { return "Filename cannot contain '/' or NUL" }
        return nil
    }

    private static func applyRule(
        _ rule: BatchRenameRule,
        to currentName: String,
        item: FileItem,
        index: Int,
        now: Date
    ) -> String {
        let split = FileItem.splitFilename(currentName, isDirectory: item.isDirectory, isPackage: item.isPackage)
        var stem = split.stem
        var ext = split.ext

        func reassemble(_ s: String, _ e: String) -> String {
            e.isEmpty ? s : "\(s).\(e)"
        }

        switch rule {
        case .findReplace(let find, let replace, let useRegex, let caseInsensitive, let scope):
            guard !find.isEmpty else { return currentName }
            var options: String.CompareOptions = []
            if useRegex { options.insert(.regularExpression) }
            if caseInsensitive { options.insert(.caseInsensitive) }
            switch scope {
            case .stemOnly:
                stem = stem.replacingOccurrences(of: find, with: replace, options: options)
                return reassemble(stem, ext)
            case .extensionOnly:
                ext = ext.replacingOccurrences(of: find, with: replace, options: options)
                return reassemble(stem, ext)
            case .fullName:
                return currentName.replacingOccurrences(of: find, with: replace, options: options)
            }

        case .addAffix(let prefix, let suffix, let scope):
            switch scope {
            case .stemOnly:
                return reassemble("\(prefix)\(stem)\(suffix)", ext)
            case .extensionOnly:
                return reassemble(stem, "\(prefix)\(ext)\(suffix)")
            case .fullName:
                return "\(prefix)\(currentName)\(suffix)"
            }

        case .changeCase(let transform, let scope):
            func convert(_ text: String) -> String {
                switch transform {
                case .lowercase: return text.lowercased()
                case .uppercase: return text.uppercased()
                case .titleCase: return text.capitalized
                case .snakeCase:
                    return text
                        .replacingOccurrences(of: "-", with: "_")
                        .replacingOccurrences(of: " ", with: "_")
                        .lowercased()
                case .kebabCase:
                    return text
                        .replacingOccurrences(of: "_", with: "-")
                        .replacingOccurrences(of: " ", with: "-")
                        .lowercased()
                }
            }
            switch scope {
            case .stemOnly: return reassemble(convert(stem), ext)
            case .extensionOnly: return reassemble(stem, convert(ext))
            case .fullName: return convert(currentName)
            }

        case .sequenceNumber(let start, let step, let paddingDigits, let separator, let position):
            let value = start + (index * step)
            let formatted = String(format: "%0*d", max(1, paddingDigits), value)
            switch position {
            case .prefix:
                return reassemble("\(formatted)\(separator)\(stem)", ext)
            case .suffix:
                return reassemble("\(stem)\(separator)\(formatted)", ext)
            case .replaceStem:
                return reassemble(formatted, ext)
            }

        case .dateStamp(let format, let source, let separator, let asPrefix):
            let date: Date = switch source {
            case .modificationDate: item.modificationDate
            case .creationDate: item.creationDate
            case .currentDate: now
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            let stamp = formatter.string(from: date)
            let newStem = asPrefix ? "\(stamp)\(separator)\(stem)" : "\(stem)\(separator)\(stamp)"
            return reassemble(newStem, ext)

        case .replaceExtension(let newExtension):
            let cleaned = newExtension.hasPrefix(".") ? String(newExtension.dropFirst()) : newExtension
            return reassemble(stem, cleaned)

        case .trimCharacters(let count, let fromEnd, let scope):
            guard count > 0 else { return currentName }
            func trim(_ s: String) -> String {
                guard s.count > count else { return s }
                return fromEnd ? String(s.dropLast(count)) : String(s.dropFirst(count))
            }
            switch scope {
            case .stemOnly: return reassemble(trim(stem), ext)
            case .extensionOnly: return reassemble(stem, trim(ext))
            case .fullName: return trim(currentName)
            }
        }
    }
}

// MARK: - Archives

public enum ArchiveFormat: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case zip
    case tarGz = "tar.gz"
    case tarXz = "tar.xz"
    case tarZst = "tar.zst"
    case sevenZip = "7z"

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .zip: "ZIP Archive (.zip)"
        case .tarGz: "Gzipped Tarball (.tar.gz)"
        case .tarXz: "XZ Tarball (.tar.xz)"
        case .tarZst: "Zstandard Tarball (.tar.zst)"
        case .sevenZip: "7-Zip Archive (.7z)"
        }
    }

    public static let readableExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "zst", "7z", "rar", "jar", "war", "ipa"
    ]
}

public struct ArchiveEntry: Sendable, Hashable, Codable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let uncompressedSize: Int64
    public let compressedSize: Int64?
    public let modificationDate: Date?
    public let isDirectory: Bool

    public init(
        path: String,
        name: String? = nil,
        uncompressedSize: Int64 = 0,
        compressedSize: Int64? = nil,
        modificationDate: Date? = nil,
        isDirectory: Bool = false
    ) {
        self.path = path
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        self.name = name ?? (trimmed as NSString).lastPathComponent
        self.uncompressedSize = uncompressedSize
        self.compressedSize = compressedSize
        self.modificationDate = modificationDate
        self.isDirectory = isDirectory
    }
}

// MARK: - Stash Shelf (Drop Stack / Portal)

public struct ShelfItem: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let logicalSize: Int64
    public let addedAt: Date
    public var isPinned: Bool

    public init(
        id: UUID = UUID(),
        url: URL,
        name: String? = nil,
        isDirectory: Bool = false,
        logicalSize: Int64 = 0,
        addedAt: Date = Date(),
        isPinned: Bool = false
    ) {
        self.id = id
        self.url = url.standardizedFileURL
        self.name = name ?? url.lastPathComponent
        self.isDirectory = isDirectory
        self.logicalSize = logicalSize
        self.addedAt = addedAt
        self.isPinned = isPinned
    }
}
