import Foundation

// MARK: - Folder Size Info & State

public struct FolderSizeInfo: Sendable, Hashable, Codable {
    public let logicalBytes: Int64
    public let allocatedBytes: Int64
    public let fileCount: Int
    public let directoryCount: Int
    public let calculatedAt: Date
    public let isSkipped: Bool
    public let isPartial: Bool
    public let skippedSubdirectoryCount: Int

    public init(
        logicalBytes: Int64,
        allocatedBytes: Int64? = nil,
        fileCount: Int = 0,
        directoryCount: Int = 0,
        calculatedAt: Date = Date(),
        isSkipped: Bool = false,
        isPartial: Bool = false,
        skippedSubdirectoryCount: Int = 0
    ) {
        self.logicalBytes = logicalBytes
        self.allocatedBytes = allocatedBytes ?? logicalBytes
        self.fileCount = fileCount
        self.directoryCount = directoryCount
        self.calculatedAt = calculatedAt
        self.isSkipped = isSkipped
        let sanitizedSkipped = max(0, skippedSubdirectoryCount)
        self.skippedSubdirectoryCount = sanitizedSkipped
        self.isPartial = isPartial || sanitizedSkipped > 0
    }

    private enum CodingKeys: String, CodingKey {
        case logicalBytes
        case allocatedBytes
        case fileCount
        case directoryCount
        case calculatedAt
        case isSkipped
        case isPartial
        case skippedSubdirectoryCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let logical = try container.decode(Int64.self, forKey: .logicalBytes)
        self.logicalBytes = logical
        self.allocatedBytes = try container.decodeIfPresent(Int64.self, forKey: .allocatedBytes) ?? logical
        self.fileCount = try container.decodeIfPresent(Int.self, forKey: .fileCount) ?? 0
        self.directoryCount = try container.decodeIfPresent(Int.self, forKey: .directoryCount) ?? 0
        self.calculatedAt = try container.decodeIfPresent(Date.self, forKey: .calculatedAt) ?? Date()
        self.isSkipped = try container.decodeIfPresent(Bool.self, forKey: .isSkipped) ?? false
        let decodedSkipped = max(0, try container.decodeIfPresent(Int.self, forKey: .skippedSubdirectoryCount) ?? 0)
        let decodedPartial = try container.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false
        self.skippedSubdirectoryCount = decodedSkipped
        self.isPartial = decodedPartial || decodedSkipped > 0
    }
}

/// Async recursive folder sizing state driving inline proportional visual bars in Details view.
public enum FolderSizeState: Sendable, Hashable, Codable {
    case uncalculated
    case calculating(partialBytes: Int64, fileCount: Int)
    case ready(
        logicalBytes: Int64,
        allocatedBytes: Int64,
        fileCount: Int,
        directoryCount: Int,
        proportionOfMaxSibling: Double
    )
    case failed(String)

    public static var unknown: FolderSizeState { .uncalculated }

    public static func ready(from info: FolderSizeInfo, maxSiblingBytes: Int64 = 0) -> FolderSizeState {
        if info.isSkipped {
            return .uncalculated
        }
        let prop = Self.computeProportion(bytes: info.logicalBytes, maxBytes: maxSiblingBytes)
        return .ready(
            logicalBytes: info.logicalBytes,
            allocatedBytes: info.allocatedBytes,
            fileCount: info.fileCount,
            directoryCount: info.directoryCount,
            proportionOfMaxSibling: prop
        )
    }

    public var logicalBytes: Int64? {
        switch self {
        case .ready(let logical, _, _, _, _): logical
        case .calculating(let partial, _): partial
        case .uncalculated, .failed: nil
        }
    }

    public var allocatedBytes: Int64? {
        switch self {
        case .ready(_, let allocated, _, _, _): allocated
        default: nil
        }
    }

    public var isCalculating: Bool {
        if case .calculating = self { return true }
        return false
    }

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public func withMaxSibling(_ maxSiblingBytes: Int64, logarithmic: Bool = false) -> FolderSizeState {
        guard case .ready(let logical, let allocated, let files, let dirs, _) = self else {
            return self
        }
        return .ready(
            logicalBytes: logical,
            allocatedBytes: allocated,
            fileCount: files,
            directoryCount: dirs,
            proportionOfMaxSibling: Self.computeProportion(
                bytes: logical,
                maxBytes: maxSiblingBytes,
                logarithmic: logarithmic
            )
        )
    }

    public static func computeProportion(
        bytes: Int64,
        maxBytes: Int64,
        logarithmic: Bool = false
    ) -> Double {
        guard bytes > 0, maxBytes > 0 else { return 0.0 }
        if bytes >= maxBytes { return 1.0 }
        if logarithmic {
            let num = log10(Double(max(1, bytes)))
            let den = log10(Double(max(10, maxBytes)))
            return min(1.0, max(0.0, num / den))
        }
        return min(1.0, max(0.0, Double(bytes) / Double(maxBytes)))
    }
}

// MARK: - Lock-Free 120Hz Tabular Byte Formatting

public enum ByteSizeFormatter {
    /// Zero-allocation-overhead lock-free decimal byte formatter suitable for 120Hz `NSTableView` cells.
    public static func format(_ bytes: Int64) -> String {
        if bytes < 0 { return "—" }
        if bytes == 0 { return "0 B" }
        if bytes < 1_000 {
            return "\(bytes) B"
        }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(bytes) / 1_000.0
        var unitIndex = 0
        while value >= 1_000.0 && unitIndex < units.count - 1 {
            value /= 1_000.0
            unitIndex += 1
        }
        if value >= 100.0 {
            return String(format: "%.0f %@", value, units[unitIndex])
        } else {
            return String(format: "%.1f %@", value, units[unitIndex])
        }
    }
}

// MARK: - Fast UTF-8 Natural Numeric Comparator

public enum NaturalStringComparator {
    /// High-throughput natural numeric string comparator (`file2.txt` < `file10.txt`).
    /// Uses a zero-allocation UTF-8 register fast path for ASCII strings and falls back to
    /// `localizedStandardCompare` only when non-ASCII bytes (e.g. CJK/accents) are encountered.
    public static func compare(
        _ lhs: String,
        _ rhs: String,
        caseSensitive: Bool = false
    ) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }

        let result: ComparisonResult? = lhs.utf8.withContiguousStorageIfAvailable { aBuf in
            rhs.utf8.withContiguousStorageIfAvailable { bBuf in
                compareASCIIBuffers(aBuf, bBuf, caseSensitive: caseSensitive)
            } ?? nil
        } ?? nil

        if let result {
            return result
        }
        if caseSensitive {
            return lhs.compare(rhs, options: [.numeric])
        }
        return lhs.localizedStandardCompare(rhs)
    }

    @inline(__always)
    private static func compareASCIIBuffers(
        _ a: UnsafeBufferPointer<UInt8>,
        _ b: UnsafeBufferPointer<UInt8>,
        caseSensitive: Bool
    ) -> ComparisonResult? {
        let aCount = a.count
        let bCount = b.count
        var i = 0
        var j = 0
        var tieBreakerCaseDiff: ComparisonResult = .orderedSame

        while i < aCount && j < bCount {
            let ca = a[i]
            let cb = b[j]
            // Fallback to Foundation ICU comparator on any non-ASCII UTF-8 sequence.
            if ca >= 0x80 || cb >= 0x80 {
                return nil
            }

            let aIsDigit = ca >= 0x30 && ca <= 0x39
            let bIsDigit = cb >= 0x30 && cb <= 0x39

            if aIsDigit && bIsDigit {
                // Skip leading zeros while remembering run length for tie-breaking (e.g. "01" vs "1").
                let aStart = i
                while i < aCount && a[i] == 0x30 { i += 1 }
                let aSigStart = i
                while i < aCount && a[i] >= 0x30 && a[i] <= 0x39 {
                    if a[i] >= 0x80 { return nil }
                    i += 1
                }

                let bStart = j
                while j < bCount && b[j] == 0x30 { j += 1 }
                let bSigStart = j
                while j < bCount && b[j] >= 0x30 && b[j] <= 0x39 {
                    if b[j] >= 0x80 { return nil }
                    j += 1
                }

                let aSigLen = i - aSigStart
                let bSigLen = j - bSigStart
                if aSigLen != bSigLen {
                    return aSigLen < bSigLen ? .orderedAscending : .orderedDescending
                }
                for k in 0..<aSigLen {
                    let da = a[aSigStart + k]
                    let db = b[bSigStart + k]
                    if da != db {
                        return da < db ? .orderedAscending : .orderedDescending
                    }
                }
                let aTotalLen = i - aStart
                let bTotalLen = j - bStart
                if aTotalLen != bTotalLen && tieBreakerCaseDiff == .orderedSame {
                    // Fewer leading zeros sorts after or before consistently ("01" < "1" in Finder).
                    tieBreakerCaseDiff = aTotalLen > bTotalLen ? .orderedAscending : .orderedDescending
                }
                continue
            }

            if caseSensitive {
                if ca != cb {
                    return ca < cb ? .orderedAscending : .orderedDescending
                }
            } else {
                let la = (ca >= 0x41 && ca <= 0x5A) ? (ca + 32) : ca
                let lb = (cb >= 0x41 && cb <= 0x5A) ? (cb + 32) : cb
                if la != lb {
                    return la < lb ? .orderedAscending : .orderedDescending
                }
                if ca != cb && tieBreakerCaseDiff == .orderedSame {
                    tieBreakerCaseDiff = ca < cb ? .orderedAscending : .orderedDescending
                }
            }

            i += 1
            j += 1
        }

        if i < aCount {
            for k in i..<aCount where a[k] >= 0x80 { return nil }
            return .orderedDescending
        }
        if j < bCount {
            for k in j..<bCount where b[k] >= 0x80 { return nil }
            return .orderedAscending
        }
        return tieBreakerCaseDiff
    }
}

// MARK: - SortField & SortDescriptor

public enum SortField: String, Sendable, Hashable, Codable, CaseIterable {
    case name
    case size
    case dateModified
    case dateCreated
    case kind
    case `extension`
    case tags
    case gitStatus

    public var displayTitle: String {
        switch self {
        case .name: "Name"
        case .size: "Size"
        case .dateModified: "Date Modified"
        case .dateCreated: "Date Created"
        case .kind: "Kind"
        case .extension: "Extension"
        case .tags: "Tags"
        case .gitStatus: "Git"
        }
    }
}

/// Primary directory sorting descriptor.
/// When `foldersFirst` is `true` (default), directories stay pinned above files in BOTH ascending and descending modes.
public struct SortDescriptor: Sendable, Hashable, Codable {
    public var field: SortField
    public var ascending: Bool
    public var foldersFirst: Bool
    public var naturalNumeric: Bool
    public var caseSensitive: Bool
    public var treatPackagesAsFiles: Bool

    public init(
        field: SortField = .name,
        ascending: Bool = true,
        foldersFirst: Bool = true,
        naturalNumeric: Bool = true,
        caseSensitive: Bool = false,
        treatPackagesAsFiles: Bool = true
    ) {
        self.field = field
        self.ascending = ascending
        self.foldersFirst = foldersFirst
        self.naturalNumeric = naturalNumeric
        self.caseSensitive = caseSensitive
        self.treatPackagesAsFiles = treatPackagesAsFiles
    }

    public static let `default` = SortDescriptor(
        field: .name,
        ascending: true,
        foldersFirst: true,
        naturalNumeric: true
    )

    public func toggled(for clickedField: SortField) -> SortDescriptor {
        var copy = self
        if copy.field == clickedField {
            copy.ascending.toggle()
        } else {
            copy.field = clickedField
            copy.ascending = (clickedField == .name || clickedField == .kind || clickedField == .extension)
        }
        return copy
    }

    public func compare(
        _ lhs: FileItem,
        _ rhs: FileItem,
        folderSizes: [URL: FolderSizeState] = [:]
    ) -> ComparisonResult {
        if foldersFirst {
            let lhsIsFolder = lhs.isFolderForSorting(treatPackagesAsFiles: treatPackagesAsFiles)
            let rhsIsFolder = rhs.isFolderForSorting(treatPackagesAsFiles: treatPackagesAsFiles)
            if lhsIsFolder != rhsIsFolder {
                // Folders ALWAYS pin above files regardless of ascending vs descending!
                return lhsIsFolder ? .orderedAscending : .orderedDescending
            }
        }

        let rawOrder = comparePrimaryField(lhs, rhs, folderSizes: folderSizes)
        if rawOrder != .orderedSame {
            return ascending ? rawOrder : (rawOrder == .orderedAscending ? .orderedDescending : .orderedAscending)
        }

        // Deterministic tie-breaker: natural name ascending, then full path.
        let nameTie = compareNames(lhs.name, rhs.name)
        if nameTie != .orderedSame {
            return nameTie
        }
        return lhs.url.path.compare(rhs.url.path)
    }

    public func areInIncreasingOrder(
        _ lhs: FileItem,
        _ rhs: FileItem,
        folderSizes: [URL: FolderSizeState] = [:]
    ) -> Bool {
        compare(lhs, rhs, folderSizes: folderSizes) == .orderedAscending
    }

    public func sorted(
        _ items: [FileItem],
        folderSizes: [URL: FolderSizeState] = [:]
    ) -> [FileItem] {
        guard items.count > 1 else { return items }
        return items.sorted { areInIncreasingOrder($0, $1, folderSizes: folderSizes) }
    }

    private func comparePrimaryField(
        _ lhs: FileItem,
        _ rhs: FileItem,
        folderSizes: [URL: FolderSizeState]
    ) -> ComparisonResult {
        switch field {
        case .name:
            return compareNames(lhs.name, rhs.name)
        case .size:
            let lBytes = effectiveSize(for: lhs, folderSizes: folderSizes)
            let rBytes = effectiveSize(for: rhs, folderSizes: folderSizes)
            if lBytes == rBytes { return .orderedSame }
            return lBytes < rBytes ? .orderedAscending : .orderedDescending
        case .dateModified:
            if lhs.modificationDate == rhs.modificationDate { return .orderedSame }
            return lhs.modificationDate < rhs.modificationDate ? .orderedAscending : .orderedDescending
        case .dateCreated:
            if lhs.creationDate == rhs.creationDate { return .orderedSame }
            return lhs.creationDate < rhs.creationDate ? .orderedAscending : .orderedDescending
        case .kind:
            return compareNames(lhs.kindDescription, rhs.kindDescription)
        case .extension:
            return compareNames(lhs.ext, rhs.ext)
        case .tags:
            let lTag = lhs.finderTags.first?.name ?? "~"
            let rTag = rhs.finderTags.first?.name ?? "~"
            return compareNames(lTag, rTag)
        case .gitStatus:
            if lhs.gitStatus.sortRank == rhs.gitStatus.sortRank { return .orderedSame }
            return lhs.gitStatus.sortRank < rhs.gitStatus.sortRank ? .orderedAscending : .orderedDescending
        }
    }

    private func effectiveSize(for item: FileItem, folderSizes: [URL: FolderSizeState]) -> Int64 {
        if item.isDirectory, let known = folderSizes[item.url]?.logicalBytes {
            return known
        }
        return item.size
    }

    private func compareNames(_ a: String, _ b: String) -> ComparisonResult {
        if naturalNumeric {
            return NaturalStringComparator.compare(a, b, caseSensitive: caseSensitive)
        }
        return caseSensitive ? a.compare(b) : a.caseInsensitiveCompare(b)
    }
}

public typealias FileSortDescriptor = SortDescriptor
