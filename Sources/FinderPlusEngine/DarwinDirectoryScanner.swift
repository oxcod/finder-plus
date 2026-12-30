import Darwin
import Dispatch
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

// MARK: - Cooperative Scan Cancellation & Bounded I/O Gate

final class ScanCancellationToken: Sendable {
    private let cancelled = Atomic<Bool>(false)

    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

private actor ScanConcurrencyLimiter {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var queue: [Waiter?] = []
    private var headIndex: Int = 0
    private var indexByID: [UUID: Int] = [:]

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let idx = queue.count
                queue.append(Waiter(id: waiterID, continuation: continuation))
                indexByID[waiterID] = idx
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = indexByID.removeValue(forKey: id) else { return }
        if let waiter = queue[idx] {
            queue[idx] = nil
            compactHeadIfNeeded()
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    func release() {
        while headIndex < queue.count {
            let maybeWaiter = queue[headIndex]
            queue[headIndex] = nil
            headIndex += 1
            if let waiter = maybeWaiter {
                indexByID.removeValue(forKey: waiter.id)
                compactHeadIfNeeded()
                waiter.continuation.resume()
                return
            }
        }
        compactHeadIfNeeded()
        activeCount = max(0, activeCount - 1)
    }

    private func compactHeadIfNeeded() {
        while headIndex < queue.count && queue[headIndex] == nil {
            headIndex += 1
        }
        if headIndex >= queue.count {
            queue.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 64 && headIndex * 2 >= queue.count {
            let remaining = Array(queue[headIndex...])
            queue = remaining
            headIndex = 0
            indexByID.removeAll(keepingCapacity: true)
            for (i, entry) in queue.enumerated() {
                if let entry {
                    indexByID[entry.id] = i
                }
            }
        }
    }
}

// MARK: - DarwinDirectoryScanner

/// High-throughput Darwin `getattrlistbulk` directory scanner with strict record/NUL bounds safety,
/// bounded background I/O concurrency, cooperative cancellation, and full Finder-tag enrichment.
public struct DarwinDirectoryScanner: DirectoryScannerProtocol, Sendable {
    public static let finderTagsXattrName = "com.apple.metadata:_kMDItemUserTags"
    private static let parallelTagProbeThreshold = 256
    private static let cancellationCheckStride = 32
    private static let maxConcurrentScans = 6
    private static let scanLimiter = ScanConcurrencyLimiter(maxConcurrent: maxConcurrentScans)
    private static let scanQueue = DispatchQueue(
        label: "com.finderplus.engine.directory-scanner",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let tagProbeQueue = DispatchQueue(
        label: "com.finderplus.engine.tag-probe",
        qos: .userInitiated,
        attributes: .concurrent
    )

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

    private let currentUID: uid_t
    private let currentGID: gid_t

    public init() {
        self.currentUID = Darwin.getuid()
        self.currentGID = Darwin.getgid()
    }

    public func scanDirectory(at url: URL, includeHidden: Bool) async throws -> DirectorySnapshot {
        try await scanDirectory(at: url, includeHidden: includeHidden, readTags: true)
    }

    public func scanDirectory(
        at url: URL,
        includeHidden: Bool,
        readTags: Bool
    ) async throws -> DirectorySnapshot {
        try Task.checkCancellation()
        try await Self.scanLimiter.acquire()
        defer {
            Task { await Self.scanLimiter.release() }
        }
        try Task.checkCancellation()

        let uid = currentUID
        let gid = currentGID
        let cancelToken = ScanCancellationToken()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.scanQueue.async {
                    if cancelToken.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let snapshot = try Self.scanDirectorySync(
                            at: url,
                            includeHidden: includeHidden,
                            readTags: readTags,
                            currentUID: uid,
                            currentGID: gid,
                            cancelToken: cancelToken
                        )
                        continuation.resume(returning: snapshot)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }
    }

    public func statItem(at url: URL) async throws -> FileItem {
        try Task.checkCancellation()
        let uid = currentUID
        let gid = currentGID
        let cancelToken = ScanCancellationToken()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.scanQueue.async {
                    if cancelToken.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let item = try Self.statItemSync(
                            at: url,
                            currentUID: uid,
                            currentGID: gid
                        )
                        continuation.resume(returning: item)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelToken.cancel()
        }
    }

    // MARK: - Synchronous Core (`getattrlistbulk`)

    static func scanDirectorySync(
        at url: URL,
        includeHidden: Bool,
        readTags: Bool = true,
        currentUID: uid_t = Darwin.getuid(),
        currentGID: gid_t = Darwin.getgid(),
        cancelToken: ScanCancellationToken? = nil
    ) throws -> DirectorySnapshot {
        if cancelToken?.isCancelled == true {
            throw CancellationError()
        }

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
        let scratchCapacity = max(Int(PATH_MAX) + 4, prefixLen + 1_028)
        let scratchBase = UnsafeMutablePointer<CChar>.allocate(capacity: scratchCapacity)
        defer {
            scratchBase.deallocate()
        }
        _ = prefixUTF8.withUnsafeBufferPointer { src in
            memcpy(scratchBase, src.baseAddress!, prefixLen)
        }

        var items: [FileItem] = []
        items.reserveCapacity(128)

        var localCTI: [String: String] = [:]
        let options = UInt64(FSOPT_PACK_INVAL_ATTRS)

        while true {
            if cancelToken?.isCancelled == true {
                throw CancellationError()
            }

            let entryCount = Darwin.getattrlistbulk(fd, &attrList, buffer, bufferSize, options)
            if entryCount < 0 {
                let err = Darwin.errno
                if err == EINTR { continue }
                throw mapErrno(err, for: url)
            }
            if entryCount == 0 {
                break
            }

            if cancelToken?.isCancelled == true {
                throw CancellationError()
            }

            if items.capacity < items.count + Int(entryCount) {
                items.reserveCapacity(max(items.capacity * 2, items.count + Int(entryCount)))
            }

            parseRecordsFromBuffer(
                buffer: UnsafeRawPointer(buffer),
                bufferByteLength: bufferSize,
                entryCount: Int(entryCount),
                includeHidden: includeHidden,
                scratchBase: scratchBase,
                scratchCapacity: scratchCapacity,
                prefixLen: prefixLen,
                currentUID: currentUID,
                currentGID: currentGID,
                cancelToken: cancelToken,
                localCTI: &localCTI,
                into: &items
            )
        }

        if cancelToken?.isCancelled == true {
            throw CancellationError()
        }

        // Enrich Finder tags across ALL entries (no 512-entry cutoff!):
        // - Small/medium directories (< 256 items): single reusable stack buffer, zero GCD dispatch overhead.
        // - Large directories (>= 256 items, e.g. 650..50,000+ items): bounded parallel `getxattr` probe
        //   with cooperative cancellation checks per batch.
        if readTags && !items.isEmpty {
            try enrichFinderTagsForAllItems(&items, prefixUTF8: prefixUTF8, cancelToken: cancelToken)
        }

        if cancelToken?.isCancelled == true {
            throw CancellationError()
        }

        let elapsedMicros = (DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000
        return DirectorySnapshot(
            directoryURL: standardizedDir,
            items: items,
            scanDurationMicroseconds: elapsedMicros
        )
    }

    // MARK: - Bounds-Hardened Packed `getattrlistbulk` Record Parser

    /// Strictly bounds-checked binary decoder for `getattrlistbulk(..., FSOPT_PACK_INVAL_ATTRS)` buffers.
    /// Verifies every record length, field offset/size, and `ATTR_CMN_NAME` NUL-termination inside `[recordOffset, recordEnd)`.
    static func parseRecordsFromBuffer(
        buffer: UnsafeRawPointer,
        bufferByteLength: Int,
        entryCount: Int,
        includeHidden: Bool,
        scratchBase: UnsafeMutablePointer<CChar>,
        scratchCapacity: Int,
        prefixLen: Int,
        currentUID: uid_t,
        currentGID: gid_t,
        cancelToken: ScanCancellationToken? = nil,
        localCTI: inout [String: String],
        into items: inout [FileItem]
    ) {
        guard entryCount > 0, bufferByteLength >= 4 else { return }

        let ctiCache = ContentTypeCache.shared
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

        let attrSetSize = MemoryLayout<attribute_set_t>.size // 20B
        let attrRefSize = MemoryLayout<attrreference_t>.size // 8B
        let timespecSize = MemoryLayout<timespec>.size       // 16B
        // Common fixed attributes after `nameRef`:
        // objtype(4) + crtime(16) + modtime(16) + ownerid(4) + grpid(4) + accessmask(4) + flags(4) + fileid(8) = 60B
        let trailingCommonFixedBytes = 4 + timespecSize + timespecSize + 4 + 4 + 4 + 4 + 8

        var recordOffset = 0
        for entryIndex in 0..<entryCount {
            if (entryIndex & 63) == 0, cancelToken?.isCancelled == true {
                break
            }
            let remaining = bufferByteLength - recordOffset
            guard remaining >= 4 else {
                break
            }

            let rawRecordLength = buffer.loadUnaligned(fromByteOffset: recordOffset, as: UInt32.self)
            guard rawRecordLength >= 4, Int(rawRecordLength) <= remaining else {
                break
            }

            let recordLength = Int(rawRecordLength)
            let recordEnd = recordOffset + recordLength
            defer { recordOffset = recordEnd }

            // Minimum fixed header: length(4) + returned(20) + error(4) + nameRef(8) = 36 bytes
            var cursor = recordOffset + 4
            guard cursor + attrSetSize <= recordEnd else { continue }
            let returned = buffer.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
            cursor += attrSetSize

            guard cursor + 4 <= recordEnd else { continue }
            let entryError = buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += 4

            if (returned.commonattr & returnedErrorBit) != 0 && entryError != 0 {
                continue
            }

            guard cursor + attrRefSize <= recordEnd else { continue }
            let nameRefOffset = cursor
            let nameRef = buffer.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
            cursor += attrRefSize

            // Validate `attr_dataoffset` and `attr_length` strictly inside `[cursor, recordEnd]` without overflow
            let dataOffset = Int(nameRef.attr_dataoffset)
            let nameByteLimit = Int(nameRef.attr_length)
            guard dataOffset >= attrRefSize,
                  nameByteLimit >= 1,
                  dataOffset <= recordEnd - nameRefOffset else {
                continue
            }
            let nameStartOffset = nameRefOffset + dataOffset
            guard nameStartOffset >= cursor,
                  nameByteLimit <= recordEnd - nameStartOffset else {
                continue
            }

            // Require an explicit terminating NUL (`0`) byte inside `[nameStartOffset, nameStartOffset + nameByteLimit)`
            let nameBytesPtr = buffer.advanced(by: nameStartOffset).assumingMemoryBound(to: UInt8.self)
            guard let nulIndex = UnsafeBufferPointer(start: nameBytesPtr, count: nameByteLimit).firstIndex(of: 0),
                  nulIndex > 0 else {
                continue
            }

            // Bounds-safe "." and ".." check (indexing strictly `< nulIndex`)
            let firstChar = nameBytesPtr[0]
            if firstChar == 0x2E {
                if nulIndex == 1 || (nulIndex == 2 && nameBytesPtr[1] == 0x2E) {
                    continue
                }
            }

            // Ensure all 60 bytes of fixed common attributes fit cleanly before variable data (`nameStartOffset`) and `recordEnd`
            guard cursor + trailingCommonFixedBytes <= nameStartOffset,
                  cursor + trailingCommonFixedBytes <= recordEnd else {
                continue
            }

            let objType = buffer.loadUnaligned(fromByteOffset: cursor, as: fsobj_type_t.self)
            cursor += 4

            let rawCrTime = buffer.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
            cursor += timespecSize

            let rawModTime = buffer.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
            cursor += timespecSize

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
                   cursor + 4 <= recordEnd,
                   (returned.dirattr & returnedDirCountBit) != 0 {
                    childCount = Int(buffer.loadUnaligned(fromByteOffset: cursor, as: UInt32.self))
                }
            } else {
                if cursor + 16 <= nameStartOffset,
                   cursor + 16 <= recordEnd {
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

            let validNameSlice = UnsafeBufferPointer(start: nameBytesPtr, count: nulIndex)
            let name = String(decoding: validNameSlice, as: UTF8.self)
            let lowerExt = extractLowercaseExtensionBytes(validNameSlice)

            // Copy validated `nulIndex` name bytes into scratch path buffer + explicit NUL terminator
            guard prefixLen + nulIndex + 1 <= scratchCapacity else {
                continue
            }
            _ = memcpy(scratchBase + prefixLen, nameBytesPtr, nulIndex)
            scratchBase[prefixLen + nulIndex] = 0

            if isSymlink {
                var targetSt = Darwin.stat()
                if fstatat(AT_FDCWD, scratchBase, &targetSt, 0) == 0,
                   (targetSt.st_mode & S_IFMT) == S_IFDIR {
                    isDirectory = true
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
                cti = UTType.folder.identifier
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

    // MARK: - Full-Directory Finder Tag Enrichment (Zero Cutoff, Bounded Parallel + Cancellation-Aware)

    private static func enrichFinderTagsForAllItems(
        _ items: inout [FileItem],
        prefixUTF8: [CChar],
        cancelToken: ScanCancellationToken?
    ) throws {
        if cancelToken?.isCancelled == true {
            throw CancellationError()
        }

        let count = items.count
        let prefixLen = prefixUTF8.count
        let pathCapacity = max(Int(PATH_MAX) + 4, prefixLen + 1_028)

        if count < parallelTagProbeThreshold {
            var cancelled = false
            withUnsafeTemporaryAllocation(of: CChar.self, capacity: pathCapacity) { pathBuf in
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 1_024) { tagBuf in
                    guard let pathBase = pathBuf.baseAddress,
                          let tagBase = tagBuf.baseAddress else { return }
                    _ = prefixUTF8.withUnsafeBufferPointer { src in
                        memcpy(pathBase, src.baseAddress!, prefixLen)
                    }
                    for idx in 0..<count {
                        if (idx & (cancellationCheckStride - 1)) == 0, cancelToken?.isCancelled == true {
                            cancelled = true
                            return
                        }
                        let tags = readFinderTagsJoiningName(
                            items[idx].name,
                            pathBase: pathBase,
                            pathCapacity: pathCapacity,
                            prefixLen: prefixLen,
                            scratchBase: tagBase,
                            scratchCount: tagBuf.count
                        )
                        if !tags.isEmpty {
                            items[idx].finderTags = tags
                        }
                    }
                }
            }
            if cancelled || cancelToken?.isCancelled == true {
                throw CancellationError()
            }
            return
        }

        // Extract lightweight Swift names (zero `URL.path` Objective-C bridging!)
        let names = items.map(\.name)
        let workerCount = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        let chunkSize = (count + workerCount - 1) / workerCount
        let discovered = Mutex<[(Int, [FinderTag])]>([])
        let group = DispatchGroup()

        for worker in 0..<workerCount {
            let start = worker * chunkSize
            let end = min(count, start + chunkSize)
            guard start < end else { continue }

            group.enter()
            Self.tagProbeQueue.async {
                defer { group.leave() }
                if cancelToken?.isCancelled == true { return }

                var localMatches: [(Int, [FinderTag])] = []
                withUnsafeTemporaryAllocation(of: CChar.self, capacity: pathCapacity) { pathBuf in
                    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 1_024) { tagBuf in
                        guard let pathBase = pathBuf.baseAddress,
                              let tagBase = tagBuf.baseAddress else { return }
                        _ = prefixUTF8.withUnsafeBufferPointer { src in
                            memcpy(pathBase, src.baseAddress!, prefixLen)
                        }
                        for idx in start..<end {
                            if ((idx - start) & (cancellationCheckStride - 1)) == 0,
                               cancelToken?.isCancelled == true {
                                return
                            }
                            let tags = readFinderTagsJoiningName(
                                names[idx],
                                pathBase: pathBase,
                                pathCapacity: pathCapacity,
                                prefixLen: prefixLen,
                                scratchBase: tagBase,
                                scratchCount: tagBuf.count
                            )
                            if !tags.isEmpty {
                                localMatches.append((idx, tags))
                            }
                        }
                    }
                }
                if !localMatches.isEmpty && cancelToken?.isCancelled != true {
                    discovered.withLock { $0.append(contentsOf: localMatches) }
                }
            }
        }

        group.wait()

        if cancelToken?.isCancelled == true {
            throw CancellationError()
        }

        let hits = discovered.withLock { $0 }
        for (idx, tags) in hits {
            items[idx].finderTags = tags
        }
    }

    private static func readFinderTagsJoiningName(
        _ name: String,
        pathBase: UnsafeMutablePointer<CChar>,
        pathCapacity: Int,
        prefixLen: Int,
        scratchBase: UnsafeMutablePointer<UInt8>,
        scratchCount: Int
    ) -> [FinderTag] {
        var copied = false
        name.utf8.withContiguousStorageIfAvailable { utf8Buf in
            guard prefixLen + utf8Buf.count + 1 <= pathCapacity,
                  let src = utf8Buf.baseAddress else { return }
            _ = memcpy(pathBase + prefixLen, src, utf8Buf.count)
            pathBase[prefixLen + utf8Buf.count] = 0
            copied = true
        }
        if !copied {
            let cBytes = Array(name.utf8CString)
            guard prefixLen + cBytes.count <= pathCapacity else { return [] }
            _ = cBytes.withUnsafeBufferPointer { src in
                memcpy(pathBase + prefixLen, src.baseAddress!, cBytes.count)
            }
        }
        let size = Darwin.getxattr(
            pathBase,
            finderTagsXattrName,
            scratchBase,
            scratchCount,
            0,
            XATTR_NOFOLLOW
        )
        if size > 0 {
            return decodeFinderTagsPlist(Data(bytes: scratchBase, count: size))
        }
        if size < 0 && Darwin.errno == ERANGE {
            let exactLen = Darwin.getxattr(pathBase, finderTagsXattrName, nil, 0, 0, XATTR_NOFOLLOW)
            guard exactLen > 0, exactLen <= 64 * 1_024 else { return [] }
            var heapBuf = [UInt8](repeating: 0, count: exactLen)
            let retrySize = Darwin.getxattr(pathBase, finderTagsXattrName, &heapBuf, exactLen, 0, XATTR_NOFOLLOW)
            guard retrySize > 0 else { return [] }
            return decodeFinderTagsPlist(Data(heapBuf.prefix(retrySize)))
        }
        return []
    }

    // MARK: - Single-Item `lstat` / `fstatat`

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
            return readFinderTagsWithScratch(
                atPath: path,
                scratchBase: base,
                scratchCount: stackBuf.count
            )
        }
    }

    private static func readFinderTagsWithScratch(
        atPath path: String,
        scratchBase: UnsafeMutablePointer<UInt8>,
        scratchCount: Int
    ) -> [FinderTag] {
        let size = path.withCString { cPath in
            Darwin.getxattr(
                cPath,
                finderTagsXattrName,
                scratchBase,
                scratchCount,
                0,
                XATTR_NOFOLLOW
            )
        }
        if size > 0 {
            return decodeFinderTagsPlist(Data(bytes: scratchBase, count: size))
        }
        if size < 0 && Darwin.errno == ERANGE {
            let exactLen = path.withCString { cPath in
                Darwin.getxattr(cPath, finderTagsXattrName, nil, 0, 0, XATTR_NOFOLLOW)
            }
            guard exactLen > 0, exactLen <= 64 * 1_024 else { return [] }
            var heapBuf = [UInt8](repeating: 0, count: exactLen)
            let retrySize = path.withCString { cPath in
                Darwin.getxattr(cPath, finderTagsXattrName, &heapBuf, exactLen, 0, XATTR_NOFOLLOW)
            }
            guard retrySize > 0 else { return [] }
            return decodeFinderTagsPlist(Data(heapBuf.prefix(retrySize)))
        }
        return []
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
            var returned: attribute_set_t = attribute_set_t()
            var entryCount: UInt32 = 0
        }
        var al = attrlist()
        al.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        al.commonattr = ATTR_CMN_RETURNED_ATTRS
        al.dirattr = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
        var out = DirCountAttrBuf()
        let bufSize = MemoryLayout<DirCountAttrBuf>.size
        let rc = path.withCString { cPath in
            Darwin.getattrlist(cPath, &al, &out, bufSize, UInt32(FSOPT_NOFOLLOW | FSOPT_PACK_INVAL_ATTRS))
        }
        guard rc == 0,
              Int(out.length) >= bufSize,
              (out.returned.dirattr & attrgroup_t(ATTR_DIR_ENTRYCOUNT)) != 0 else {
            return nil
        }
        return Int(out.entryCount)
    }

    @inline(__always)
    static func extractLowercaseExtensionBytes(_ utf8Bytes: UnsafeBufferPointer<UInt8>) -> String {
        let count = utf8Bytes.count
        guard count > 1 else { return "" }
        var dotPos = -1
        var idx = count - 1
        while idx > 0 {
            if utf8Bytes[idx] == 0x2E {
                dotPos = idx
                break
            }
            idx -= 1
        }
        guard dotPos > 0, dotPos + 1 < count else { return "" }

        let extStart = dotPos + 1
        let extLen = count - extStart
        var lowered: [UInt8] = []
        lowered.reserveCapacity(extLen)
        for pos in extStart..<count {
            let b = utf8Bytes[pos]
            if b >= 0x80 {
                let rawExt = String(decoding: UnsafeBufferPointer(start: utf8Bytes.baseAddress! + extStart, count: extLen), as: UTF8.self)
                return rawExt.lowercased()
            }
            lowered.append((b >= 0x41 && b <= 0x5A) ? (b + 32) : b)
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
