import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers
import FinderPlusCore

// MARK: - Reusable Aligned 128 KB Buffer Pool

/// Thread-safe pool of pre-faulted 16-byte-aligned 128 KB raw buffers for `getattrlistbulk`.
final class AlignedBufferPool: Sendable {
    private struct BufferSlot: @unchecked Sendable {
        let ptr: UnsafeMutableRawPointer
    }

    static let defaultBufferSize = 128 * 1024
    private static let alignment = 16
    private static let maxPooledBuffers = 8

    static let shared = AlignedBufferPool(bufferSize: defaultBufferSize, prewarmCount: 2)

    let bufferSize: Int
    private let mutex: Mutex<[BufferSlot]>

    init(bufferSize: Int = defaultBufferSize, prewarmCount: Int = 1) {
        self.bufferSize = bufferSize
        var initial: [BufferSlot] = []
        initial.reserveCapacity(max(prewarmCount, Self.maxPooledBuffers))
        for _ in 0..<prewarmCount {
            let ptr = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: Self.alignment)
            memset(ptr, 0, bufferSize)
            initial.append(BufferSlot(ptr: ptr))
        }
        self.mutex = Mutex(initial)
    }

    deinit {
        let remaining = mutex.withLock { pool -> [BufferSlot] in
            let copy = pool
            pool.removeAll()
            return copy
        }
        for slot in remaining {
            slot.ptr.deallocate()
        }
    }

    func borrow() -> UnsafeMutableRawPointer {
        if let existing = mutex.withLock({ $0.popLast() }) {
            return existing.ptr
        }
        let fresh = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: Self.alignment)
        memset(fresh, 0, bufferSize)
        return fresh
    }

    func recycle(_ buffer: UnsafeMutableRawPointer) {
        let slot = BufferSlot(ptr: buffer)
        let shouldDeallocate = mutex.withLock { pool -> Bool in
            if pool.count < Self.maxPooledBuffers {
                pool.append(slot)
                return false
            }
            return true
        }
        if shouldDeallocate {
            slot.ptr.deallocate()
        }
    }
}

// MARK: - Thread-Safe UTType Extension Cache

/// Fast concurrent cache mapping lowercase filename extensions to UTType identifiers
/// so scanning 10,000+ files never hammers LaunchServices repeatedly.
final class ContentTypeCache: Sendable {
    static let shared = ContentTypeCache()

    private let cache = Mutex<[String: String]>([
        "swift": UTType.swiftSource.identifier,
        "md": "net.daringfireball.markdown",
        "txt": UTType.plainText.identifier,
        "json": UTType.json.identifier,
        "yaml": UTType.yaml.identifier,
        "yml": UTType.yaml.identifier,
        "plist": UTType.propertyList.identifier,
        "png": UTType.png.identifier,
        "jpg": UTType.jpeg.identifier,
        "jpeg": UTType.jpeg.identifier,
        "gif": UTType.gif.identifier,
        "pdf": UTType.pdf.identifier,
        "zip": UTType.zip.identifier,
        "gz": UTType.gzip.identifier,
        "sh": UTType.shellScript.identifier,
        "py": UTType.pythonScript.identifier,
        "html": UTType.html.identifier
    ])

    func resolve(
        lowercaseExtension ext: String,
        isDirectory: Bool,
        isPackage: Bool,
        isSymlink: Bool
    ) -> String {
        if isPackage {
            return ext == "app" ? UTType.applicationBundle.identifier : UTType.package.identifier
        }
        if isDirectory {
            return UTType.folder.identifier
        }
        if isSymlink {
            return UTType.symbolicLink.identifier
        }
        if ext.isEmpty {
            return UTType.data.identifier
        }
        if let hit = cache.withLock({ $0[ext] }) {
            return hit
        }
        let inferred = UTType(filenameExtension: ext)?.identifier ?? UTType.data.identifier
        cache.withLock { $0[ext] = inferred }
        return inferred
    }
}

// MARK: - DarwinDirectoryScanner

/// High-throughput Darwin `getattrlistbulk` directory scanner (<2ms for 10,000+ items on Apple Silicon).
public struct DarwinDirectoryScanner: DirectoryScannerProtocol, Sendable {
    public static let finderTagsXattrName = "com.apple.metadata:_kMDItemUserTags"

    public static let packageExtensions: Set<String> = [
        "app",
        "bundle",
        "framework",
        "plugin",
        "xcodeproj",
        "xcworkspace",
        "playground",
        "rtfd",
        "pages",
        "key",
        "numbers"
    ]

    /// Maximum entry count in a single directory for eager `getxattr` tag probing.
    /// Above this limit, bulk scans avoid 10,000+ per-file `getxattr` syscalls on untagged directories.
    public let eagerTagLookupLimit: Int

    private let currentUID: uid_t
    private let currentGID: gid_t

    public init(eagerTagLookupLimit: Int = 512) {
        self.eagerTagLookupLimit = eagerTagLookupLimit
        self.currentUID = Darwin.getuid()
        self.currentGID = Darwin.getgid()
    }

    public func scanDirectory(at url: URL, includeHidden: Bool) async throws -> DirectorySnapshot {
        try Self.scanDirectorySync(
            at: url,
            includeHidden: includeHidden,
            eagerTagLookupLimit: eagerTagLookupLimit,
            currentUID: currentUID,
            currentGID: currentGID
        )
    }

    public func statItem(at url: URL) async throws -> FileItem {
        try Self.statItemSync(
            at: url,
            currentUID: currentUID,
            currentGID: currentGID
        )
    }

    // MARK: - Synchronous Core (`getattrlistbulk`)

    static func scanDirectorySync(
        at url: URL,
        includeHidden: Bool,
        eagerTagLookupLimit: Int = 512,
        currentUID: uid_t = Darwin.getuid(),
        currentGID: gid_t = Darwin.getgid()
    ) throws -> DirectorySnapshot {
        let startNanos = DispatchTime.now().uptimeNanoseconds
        let standardizedDir = url.standardizedFileURL
        let dirPath = standardizedDir.path

        let fd = dirPath.withCString { cPath in
            Darwin.open(cPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        if fd < 0 {
            throw mapErrno(Darwin.errno, for: url)
        }
        defer {
            _ = Darwin.close(fd)
        }

        var cmn: attrgroup_t = ATTR_CMN_RETURNED_ATTRS
        cmn |= attrgroup_t(ATTR_CMN_NAME)
        cmn |= attrgroup_t(ATTR_CMN_ERROR)
        cmn |= attrgroup_t(ATTR_CMN_OBJTYPE)
        cmn |= attrgroup_t(ATTR_CMN_CRTIME)
        cmn |= attrgroup_t(ATTR_CMN_MODTIME)
        cmn |= attrgroup_t(ATTR_CMN_OWNERID)
        cmn |= attrgroup_t(ATTR_CMN_GRPID)
        cmn |= attrgroup_t(ATTR_CMN_ACCESSMASK)
        cmn |= attrgroup_t(ATTR_CMN_FLAGS)
        cmn |= attrgroup_t(ATTR_CMN_FILEID)

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = cmn
        attrList.dirattr = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
        attrList.fileattr = attrgroup_t(ATTR_FILE_TOTALSIZE) | attrgroup_t(ATTR_FILE_ALLOCSIZE)

        let pool = AlignedBufferPool.shared
        let buffer = pool.borrow()
        let bufferSize = pool.bufferSize
        defer {
            pool.recycle(buffer)
        }

        let prefixString = dirPath.hasSuffix("/") ? dirPath : (dirPath + "/")
        let prefixUTF8 = Array(prefixString.utf8CString.dropLast())
        let prefixLen = prefixUTF8.count
        let scratchCapacity = max(Int(PATH_MAX) + 4, prefixLen + 1028)
        let scratchBase = UnsafeMutablePointer<CChar>.allocate(capacity: scratchCapacity)
        defer {
            scratchBase.deallocate()
        }
        _ = prefixUTF8.withUnsafeBufferPointer { src in
            memcpy(scratchBase, src.baseAddress!, prefixLen)
        }

        var items: [FileItem] = []
        items.reserveCapacity(128)

        let ctiCache = ContentTypeCache.shared
        var localCTI: [String: String] = [:]
        let options = UInt64(FSOPT_PACK_INVAL_ATTRS)

        let returnedErrorBit = attrgroup_t(ATTR_CMN_ERROR)
        let returnedCrTimeBit = attrgroup_t(ATTR_CMN_CRTIME)
        let returnedModTimeBit = attrgroup_t(ATTR_CMN_MODTIME)
        let returnedOwnerBit = attrgroup_t(ATTR_CMN_OWNERID)
        let returnedGroupBit = attrgroup_t(ATTR_CMN_GRPID)
        let returnedAccessBit = attrgroup_t(ATTR_CMN_ACCESSMASK)
        let returnedFlagsBit = attrgroup_t(ATTR_CMN_FLAGS)
        let returnedFileIDBit = attrgroup_t(ATTR_CMN_FILEID)
        let returnedDirCountBit = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
        let returnedTotalSizeBit = attrgroup_t(ATTR_FILE_TOTALSIZE)
        let returnedAllocSizeBit = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        let ufHiddenMask = UInt32(UF_HIDDEN)

        while true {
            let entryCount = Darwin.getattrlistbulk(fd, &attrList, buffer, bufferSize, options)
            if entryCount < 0 {
                let err = Darwin.errno
                if err == EINTR { continue }
                throw mapErrno(err, for: url)
            }
            if entryCount == 0 {
                break
            }

            if items.capacity < items.count + Int(entryCount) {
                items.reserveCapacity(max(items.capacity * 2, items.count + Int(entryCount)))
            }

            var recordOffset = 0
            for _ in 0..<Int(entryCount) {
                let recordLength = Int(buffer.loadUnaligned(fromByteOffset: recordOffset, as: UInt32.self))
                guard recordLength >= 36, recordOffset + recordLength <= bufferSize else {
                    break
                }
                let recordEnd = recordOffset + recordLength
                defer { recordOffset = recordEnd }

                // Strict Darwin `attribute_set_t` field order:
                // 1. uint32_t length (4B)
                // 2. attribute_set_t returned (20B)
                // 3. uint32_t error (4B)
                // 4. attrreference_t name (8B)
                // 5. fsobj_type_t objtype (4B)
                // 6. timespec crtime (16B)
                // 7. timespec modtime (16B)
                // 8. uid_t ownerid (4B)
                // 9. gid_t grpid (4B)
                // 10. uint32_t accessmask (4B)
                // 11. uint32_t flags (4B)
                // 12. uint64_t fileid (8B)
                // Total fixed common header = 96 bytes
                var cursor = recordOffset + 4
                let returned = buffer.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
                cursor += MemoryLayout<attribute_set_t>.size

                let entryError = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                cursor += 4

                let nameRefOffset = cursor
                let nameRef = buffer.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
                cursor += MemoryLayout<attrreference_t>.size

                if (returned.commonattr & returnedErrorBit) != 0 && entryError != 0 {
                    continue
                }

                let nameStartOffset = nameRefOffset + Int(nameRef.attr_dataoffset)
                guard nameStartOffset >= cursor, nameStartOffset < recordEnd else {
                    continue
                }

                let namePtr = buffer.advanced(by: nameStartOffset).assumingMemoryBound(to: CChar.self)
                let firstChar = UInt8(bitPattern: namePtr[0])
                if firstChar == 0 {
                    continue
                }
                // Skip "." and ".." defensively
                if firstChar == 0x2E {
                    let secondChar = UInt8(bitPattern: namePtr[1])
                    if secondChar == 0 || (secondChar == 0x2E && namePtr[2] == 0) {
                        continue
                    }
                }

                guard cursor + 60 <= nameStartOffset else {
                    continue
                }

                let objType = buffer.loadUnaligned(fromByteOffset: cursor, as: fsobj_type_t.self)
                cursor += 4

                let rawCrTime = buffer.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
                cursor += MemoryLayout<timespec>.size

                let rawModTime = buffer.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
                cursor += MemoryLayout<timespec>.size

                let rawOwnerID = buffer.loadUnaligned(fromByteOffset: cursor, as: uid_t.self)
                cursor += 4

                let rawGroupID = buffer.loadUnaligned(fromByteOffset: cursor, as: gid_t.self)
                cursor += 4

                let rawAccessMask = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                cursor += 4

                let rawFlags = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                cursor += 4

                let rawFileID = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                cursor += 8

                let flags = (returned.commonattr & returnedFlagsBit) != 0 ? rawFlags : 0
                let isHidden = (firstChar == 0x2E) || ((flags & ufHiddenMask) != 0)
                if !includeHidden && isHidden {
                    continue
                }

                var isDirectory = (objType == VDIR.rawValue)
                let isSymlink = (objType == VLNK.rawValue)
                var childCount: Int?
                var logicalSize: Int64 = 0
                var allocatedSize: Int64 = 0

                if objType == VDIR.rawValue {
                    if cursor + 4 <= nameStartOffset,
                       (returned.dirattr & returnedDirCountBit) != 0 {
                        childCount = Int(buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
                    }
                } else {
                    if cursor + 16 <= nameStartOffset {
                        if (returned.fileattr & returnedTotalSizeBit) != 0 {
                            logicalSize = buffer.loadUnaligned(fromByteOffset: cursor, as: Int64.self)
                        }
                        if (returned.fileattr & returnedAllocSizeBit) != 0 {
                            allocatedSize = buffer.loadUnaligned(fromByteOffset: cursor + 8, as: Int64.self)
                        } else {
                            allocatedSize = logicalSize
                        }
                    }
                }

                let name = String(cString: namePtr)
                let lowerExt = extractLowercaseExtensionCString(namePtr)

                // Build null-terminated C path in pre-allocated scratch buffer without closure or heap overhead
                let rawAttrLen = Int(nameRef.attr_length)
                let copyCount = min(
                    rawAttrLen > 0 ? rawAttrLen : (name.utf8.count + 1),
                    scratchCapacity - prefixLen - 1
                )
                _ = memcpy(scratchBase + prefixLen, namePtr, copyCount)
                scratchBase[prefixLen + copyCount] = 0

                // Resolve symlink target directory check using `fstatat` only when `objType == VLNK`
                if isSymlink {
                    var targetSt = Darwin.stat()
                    if fstatat(AT_FDCWD, scratchBase, &targetSt, 0) == 0 {
                        if (targetSt.st_mode & S_IFMT) == S_IFDIR {
                            isDirectory = true
                        }
                    }
                }
                let itemURL = URL(
                    fileURLWithFileSystemRepresentation: scratchBase,
                    isDirectory: isDirectory,
                    relativeTo: nil
                )

                let isPackage = isDirectory && !lowerExt.isEmpty && packageExtensions.contains(lowerExt)

                let cti: String
                if isPackage {
                    cti = lowerExt == "app" ? UTType.applicationBundle.identifier : UTType.package.identifier
                } else if isDirectory {
                    cti = isSymlink ? UTType.folder.identifier : UTType.folder.identifier
                } else if isSymlink {
                    cti = UTType.symbolicLink.identifier
                } else if lowerExt.isEmpty {
                    cti = UTType.data.identifier
                } else if let cached = localCTI[lowerExt] {
                    cti = cached
                } else {
                    let resolved = ctiCache.resolve(
                        lowercaseExtension: lowerExt,
                        isDirectory: false,
                        isPackage: false,
                        isSymlink: false
                    )
                    localCTI[lowerExt] = resolved
                    cti = resolved
                }

                let modDate: Date
                if (returned.commonattr & returnedModTimeBit) != 0 {
                    modDate = dateFromTimespec(rawModTime)
                } else {
                    modDate = .distantPast
                }

                let crDate: Date
                if (returned.commonattr & returnedCrTimeBit) != 0 {
                    crDate = dateFromTimespec(rawCrTime)
                } else {
                    crDate = modDate
                }

                let ownerID = (returned.commonattr & returnedOwnerBit) != 0 ? rawOwnerID : 0
                let groupID = (returned.commonattr & returnedGroupBit) != 0 ? rawGroupID : 0
                let posixMode: UInt16
                if (returned.commonattr & returnedAccessBit) != 0 {
                    posixMode = UInt16(rawAccessMask & 0o7777)
                } else {
                    posixMode = isDirectory ? 0o755 : 0o644
                }

                let permissions = makePermissions(
                    posixMode: posixMode,
                    ownerID: ownerID,
                    groupID: groupID,
                    currentUID: currentUID,
                    currentGID: currentGID
                )

                let inode = (returned.commonattr & returnedFileIDBit) != 0 ? rawFileID : 0

                items.append(FileItem(
                    url: itemURL,
                    name: name,
                    size: logicalSize,
                    logicalSize: logicalSize,
                    allocatedSize: allocatedSize,
                    modificationDate: modDate,
                    creationDate: crDate,
                    isDirectory: isDirectory,
                    isPackage: isPackage,
                    isSymlink: isSymlink,
                    isAlias: false,
                    isHidden: isHidden,
                    permissions: permissions,
                    finderTags: [],
                    gitStatus: .unmodified,
                    contentTypeIdentifier: cti,
                    cutState: .normal,
                    inode: inode,
                    childCount: childCount
                ))
            }
        }

        // Enrich Finder tags via stack-allocated `getxattr` when directory item count is within fast threshold.
        if !items.isEmpty && items.count <= eagerTagLookupLimit {
            for idx in items.indices {
                let tags = readFinderTags(atPath: items[idx].url.path)
                if !tags.isEmpty {
                    items[idx].finderTags = tags
                }
            }
        }

        let elapsedMicros = (DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000
        return DirectorySnapshot(
            directoryURL: standardizedDir,
            items: items,
            scanDurationMicroseconds: elapsedMicros
        )
    }

    // MARK: - Single-Item `lstat` / `stat`

    static func statItemSync(
        at url: URL,
        currentUID: uid_t = Darwin.getuid(),
        currentGID: gid_t = Darwin.getgid()
    ) throws -> FileItem {
        let standardized = url.standardizedFileURL
        let path = standardized.path

        var lst = Darwin.stat()
        let lstatRes = path.withCString { cPath in
            Darwin.lstat(cPath, &lst)
        }
        if lstatRes != 0 {
            throw mapErrno(Darwin.errno, for: url)
        }

        let fileType = lst.st_mode & S_IFMT
        let isSymlink = (fileType == S_IFLNK)
        var isDirectory = (fileType == S_IFDIR)

        if isSymlink {
            var targetSt = Darwin.stat()
            let statRes = path.withCString { cPath in
                fstatat(AT_FDCWD, cPath, &targetSt, 0)
            }
            if statRes == 0 && (targetSt.st_mode & S_IFMT) == S_IFDIR {
                isDirectory = true
            }
        }

        let name = standardized.lastPathComponent
        let lowerExt = extractLowercaseExtension(from: name)
        let isPackage = isDirectory && !lowerExt.isEmpty && packageExtensions.contains(lowerExt)
        let isHidden = name.hasPrefix(".") || ((lst.st_flags & UInt32(UF_HIDDEN)) != 0)

        let logicalSize: Int64 = (fileType == S_IFDIR) ? 0 : Int64(lst.st_size)
        let allocatedSize: Int64 = (fileType == S_IFDIR) ? 0 : Int64(lst.st_blocks) * 512

        let modDate = dateFromTimespec(lst.st_mtimespec)
        let crDate = dateFromTimespec(lst.st_birthtimespec)
        let posixMode = UInt16(lst.st_mode & 0o7777)
        let permissions = makePermissions(
            posixMode: posixMode,
            ownerID: lst.st_uid,
            groupID: lst.st_gid,
            currentUID: currentUID,
            currentGID: currentGID
        )

        var childCount: Int?
        if fileType == S_IFDIR {
            childCount = queryDirectoryEntryCount(atPath: path)
        }

        let tags = readFinderTags(atPath: path)
        let cti = ContentTypeCache.shared.resolve(
            lowercaseExtension: lowerExt,
            isDirectory: isDirectory,
            isPackage: isPackage,
            isSymlink: isSymlink
        )

        let resolvedURL = URL(fileURLWithPath: path, isDirectory: isDirectory)
        return FileItem(
            url: resolvedURL,
            name: name,
            size: logicalSize,
            logicalSize: logicalSize,
            allocatedSize: allocatedSize,
            modificationDate: modDate,
            creationDate: crDate,
            isDirectory: isDirectory,
            isPackage: isPackage,
            isSymlink: isSymlink,
            isAlias: false,
            isHidden: isHidden,
            permissions: permissions,
            finderTags: tags,
            gitStatus: .unmodified,
            contentTypeIdentifier: cti,
            cutState: .normal,
            inode: lst.st_ino,
            childCount: childCount
        )
    }

    // MARK: - Finder Tags (`com.apple.metadata:_kMDItemUserTags`)

    public static func readFinderTags(atPath path: String) -> [FinderTag] {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 1_024) { stackBuf in
            guard let base = stackBuf.baseAddress else { return [] }
            let size = path.withCString { cPath in
                Darwin.getxattr(
                    cPath,
                    finderTagsXattrName,
                    base,
                    stackBuf.count,
                    0,
                    XATTR_NOFOLLOW
                )
            }
            if size > 0 {
                return decodeFinderTagsPlist(Data(bytes: base, count: size))
            }
            if size < 0 && Darwin.errno == ERANGE {
                let exactLen = path.withCString { cPath in
                    Darwin.getxattr(cPath, finderTagsXattrName, nil, 0, 0, XATTR_NOFOLLOW)
                }
                guard exactLen > 0, exactLen <= 64 * 1024 else { return [] }
                var heapBuf = [UInt8](repeating: 0, count: exactLen)
                let retrySize = path.withCString { cPath in
                    Darwin.getxattr(cPath, finderTagsXattrName, &heapBuf, exactLen, 0, XATTR_NOFOLLOW)
                }
                guard retrySize > 0 else { return [] }
                return decodeFinderTagsPlist(Data(heapBuf.prefix(retrySize)))
            }
            return []
        }
    }

    private static func decodeFinderTagsPlist(_ data: Data) -> [FinderTag] {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ), let rawLabels = plist as? [String] else {
            return []
        }
        var tags: [FinderTag] = []
        tags.reserveCapacity(rawLabels.count)
        for raw in rawLabels where !raw.isEmpty {
            let parsed = FinderTagColor.fromTagLabel(raw)
            tags.append(FinderTag(name: parsed.name, color: parsed.color))
        }
        return tags
    }

    // MARK: - Low-Level Helpers

    private static func queryDirectoryEntryCount(atPath path: String) -> Int? {
        struct DirCountAttrBuf {
            var length: UInt32 = 0
            var entryCount: UInt32 = 0
        }
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.dirattr = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
        var out = DirCountAttrBuf()
        let rc = path.withCString { cPath in
            Darwin.getattrlist(cPath, &al, &out, MemoryLayout<DirCountAttrBuf>.size, UInt32(FSOPT_NOFOLLOW))
        }
        guard rc == 0 else { return nil }
        return Int(out.entryCount)
    }

    @inline(__always)
    static func extractLowercaseExtensionCString(_ cName: UnsafePointer<CChar>) -> String {
        guard cName[0] != 0,
              let lastDot = Darwin.strrchr(cName, Int32(0x2E)),
              lastDot != UnsafeMutablePointer(mutating: cName) else {
            return ""
        }
        let extStart = UnsafePointer<CChar>(lastDot).advanced(by: 1)
        if extStart[0] == 0 {
            return ""
        }
        var lowered: [UInt8] = []
        var idx = 0
        while true {
            let b = UInt8(bitPattern: extStart[idx])
            if b == 0 { break }
            if b >= 0x80 {
                return String(cString: extStart).lowercased()
            }
            lowered.append((b >= 0x41 && b <= 0x5A) ? (b + 32) : b)
            idx += 1
        }
        return String(decoding: lowered, as: UTF8.self)
    }

    @inline(__always)
    static func extractLowercaseExtension(from filename: String) -> String {
        guard let dotIdx = filename.lastIndex(of: "."),
              dotIdx != filename.startIndex else {
            return ""
        }
        let afterDot = filename.index(after: dotIdx)
        guard afterDot < filename.endIndex else { return "" }
        return filename[afterDot...].lowercased()
    }

    @inline(__always)
    static func dateFromTimespec(_ ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) * 1e-9)
    }

    @inline(__always)
    static func makePermissions(
        posixMode: UInt16,
        ownerID: uid_t,
        groupID: gid_t,
        currentUID: uid_t,
        currentGID: gid_t
    ) -> FilePermissions {
        let isReadable: Bool
        let isWritable: Bool
        let isExecutable: Bool

        if currentUID == 0 {
            isReadable = true
            isWritable = true
            isExecutable = (posixMode & 0o111) != 0
        } else if ownerID == currentUID {
            isReadable = (posixMode & 0o400) != 0
            isWritable = (posixMode & 0o200) != 0
            isExecutable = (posixMode & 0o100) != 0
        } else if groupID == currentGID {
            isReadable = (posixMode & 0o040) != 0
            isWritable = (posixMode & 0o020) != 0
            isExecutable = (posixMode & 0o010) != 0
        } else {
            isReadable = (posixMode & 0o004) != 0
            isWritable = (posixMode & 0o002) != 0
            isExecutable = (posixMode & 0o001) != 0
        }

        return FilePermissions(
            posixMode: posixMode,
            ownerID: ownerID,
            groupID: groupID,
            isReadable: isReadable,
            isWritable: isWritable,
            isExecutable: isExecutable
        )
    }

    static func mapErrno(_ err: Int32, for url: URL) -> FinderPlusError {
        switch err {
        case ENOENT:
            return .itemNotFound(url)
        case EACCES, EPERM:
            return .permissionDenied(url)
        default:
            let detail = String(cString: Darwin.strerror(err))
            return .ioFailure("Filesystem error on \(url.path): \(detail) (errno \(err))")
        }
    }
}
