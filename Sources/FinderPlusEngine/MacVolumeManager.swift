import AppKit
import Darwin
import Foundation
import Synchronization
import FinderPlusCore

// MARK: - Notification Observer Lifecycle Box

private final class WorkspaceObserverBox: Sendable {
    private struct ObserverHandle: @unchecked Sendable {
        let token: any NSObjectProtocol
    }

    private let tokens = Mutex<[ObserverHandle]>([])

    func store(_ observers: [any NSObjectProtocol]) {
        let wrapped = observers.map { ObserverHandle(token: $0) }
        tokens.withLock { $0 = wrapped }
    }

    func tearDown() {
        let removed = tokens.withLock { list -> [ObserverHandle] in
            let copy = list
            list.removeAll()
            return copy
        }
        guard !removed.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for handle in removed {
            center.removeObserver(handle.token)
        }
    }

    deinit {
        tearDown()
    }
}

// MARK: - MacVolumeManager

/// Enumerates mounted volumes, constructs FinderPlus sidebar sections (Favorites, Volumes, iCloud Drive,
/// and Finder Color Tags), streams live mount/unmount updates, and ejects removable volumes safely.
public struct MacVolumeManager: VolumeManagerProtocol, Sendable {
    private static let ioQueue = DispatchQueue(
        label: "com.finderplus.engine.volumes",
        qos: .utility
    )

    public let homeDirectoryURL: URL

    public init(homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
    }

    public func listVolumes() async -> [VolumeInfo] {
        await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                continuation.resume(returning: Self.enumerateMountedVolumesSync())
            }
        }
    }

    public func sidebarItems(includeTags: Bool) async -> [SidebarItem] {
        var items: [SidebarItem] = []

        // 1. Favorites (Home, Desktop, Downloads, Documents, ~/projects, Applications)
        let favorites = SidebarItem.defaultFavorites(home: homeDirectoryURL)
        items.append(contentsOf: favorites)

        // 2. Mounted Volumes + 3. iCloud Drive probe offloaded to background I/O queue
        let homeURL = homeDirectoryURL
        let (volumes, iCloudDocsURL): ([VolumeInfo], URL?) = await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                let enumerated = Self.enumerateMountedVolumesSync()
                let candidateCloudURL = homeURL
                    .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
                var isCloudDir: ObjCBool = false
                let hasCloud = FileManager.default.fileExists(atPath: candidateCloudURL.path, isDirectory: &isCloudDir)
                    && isCloudDir.boolValue
                continuation.resume(returning: (enumerated, hasCloud ? candidateCloudURL : nil))
            }
        }

        for volume in volumes {
            let symbol: String
            if volume.isNetwork {
                symbol = "network"
            } else if volume.isRemovable || volume.isEjectable || !volume.isInternal {
                symbol = "externaldrive"
            } else {
                symbol = "internaldrive"
            }

            items.append(SidebarItem(
                id: "vol:\(volume.mountPoint.path)",
                title: volume.name,
                url: volume.mountPoint,
                section: .volumes,
                sfSymbol: symbol,
                subtitle: "\(ByteSizeFormatter.format(volume.availableCapacityBytes)) free",
                usageFraction: volume.usageFraction,
                isEjectable: volume.isEjectable || volume.isRemovable
            ))
        }

        if let iCloudDocsURL {
            items.append(SidebarItem(
                id: "cloud:icloud-drive",
                title: "iCloud Drive",
                url: iCloudDocsURL,
                section: .iCloud,
                sfSymbol: "icloud"
            ))
        }

        // 4. Finder Color Tags
        if includeTags {
            let tagColors: [FinderTagColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]
            for color in tagColors {
                let tag = FinderTag(name: color.displayName, color: color)
                items.append(SidebarItem(
                    id: "tag:\(tag.id)",
                    title: color.displayName,
                    tagFilter: tag,
                    section: .tags,
                    sfSymbol: "circle.fill"
                ))
            }
        }

        return items
    }

    public func observeVolumes() -> AsyncStream<[VolumeInfo]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let stateLock = Mutex<(terminated: Bool, refreshPending: Bool)>((false, false))

            let scheduleRefresh: @Sendable () -> Void = {
                let shouldDispatch = stateLock.withLock { state -> Bool in
                    guard !state.terminated, !state.refreshPending else { return false }
                    state.refreshPending = true
                    return true
                }
                guard shouldDispatch else { return }
                Self.ioQueue.async {
                    let isTerminatedBefore = stateLock.withLock { state -> Bool in
                        state.refreshPending = false
                        return state.terminated
                    }
                    guard !isTerminatedBefore else { return }
                    let snapshot = Self.enumerateMountedVolumesSync()
                    let isTerminatedAfter = stateLock.withLock { $0.terminated }
                    guard !isTerminatedAfter else { return }
                    continuation.yield(snapshot)
                }
            }

            let observerBox = WorkspaceObserverBox()
            let center = NSWorkspace.shared.notificationCenter
            let notificationNames: [Notification.Name] = [
                NSWorkspace.didMountNotification,
                NSWorkspace.didUnmountNotification,
                NSWorkspace.didRenameVolumeNotification
            ]

            let registered = notificationNames.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    scheduleRefresh()
                }
            }
            observerBox.store(registered)

            continuation.onTermination = { @Sendable _ in
                stateLock.withLock { $0.terminated = true }
                observerBox.tearDown()
            }

            // Defer initial volume enumeration onto background `ioQueue` so callers
            // (including `@MainActor`) never block on `mountedVolumeURLs` / `statfs`.
            scheduleRefresh()
        }
    }

    public func ejectVolume(at mountPoint: URL) async throws {
        let standardized = mountPoint.standardizedFileURL
        if standardized.path == "/" {
            throw FinderPlusError.volumeEjectFailed(
                standardized,
                "Cannot eject the startup root volume."
            )
        }
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            throw FinderPlusError.itemNotFound(standardized)
        }

        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: standardized)
        } catch {
            throw FinderPlusError.volumeEjectFailed(standardized, error.localizedDescription)
        }
    }

    // MARK: - Synchronous Volume Discovery

    static func enumerateMountedVolumesSync() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeLocalizedNameKey,
            .volumeLocalizedFormatDescriptionKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey
        ]

        var mountURLs = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        let rootURL = URL(fileURLWithPath: "/", isDirectory: true)
        if !mountURLs.contains(where: { $0.standardizedFileURL.path == "/" }) {
            mountURLs.insert(rootURL, at: 0)
        }

        var seenMountPaths = Set<String>()
        var volumes: [VolumeInfo] = []
        volumes.reserveCapacity(mountURLs.count)

        for rawURL in mountURLs {
            let stdURL = rawURL.standardizedFileURL
            guard seenMountPaths.insert(stdURL.path).inserted else {
                continue
            }
            if let info = buildVolumeInfo(for: stdURL, keys: Set(keys)) {
                volumes.append(info)
            }
        }

        volumes.sort { lhs, rhs in
            if lhs.mountPoint.path == "/" { return true }
            if rhs.mountPoint.path == "/" { return false }
            if lhs.isInternal != rhs.isInternal {
                return lhs.isInternal && !rhs.isInternal
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        return volumes
    }

    private static func buildVolumeInfo(
        for mountURL: URL,
        keys: Set<URLResourceKey>
    ) -> VolumeInfo? {
        let resourceValues = try? mountURL.resourceValues(forKeys: keys)

        var sfs = Darwin.statfs()
        let hasStatFS = mountURL.path.withCString { statfs($0, &sfs) == 0 }

        let fsType: String
        if hasStatFS {
            let rawType = withUnsafePointer(to: sfs.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { cPtr in
                    String(cString: cPtr)
                }
            }
            fsType = rawType.isEmpty ? (resourceValues?.volumeLocalizedFormatDescription ?? "apfs") : rawType
        } else {
            fsType = resourceValues?.volumeLocalizedFormatDescription ?? "apfs"
        }

        let fallbackTotal: Int64 = hasStatFS ? Int64(sfs.f_blocks) * Int64(sfs.f_bsize) : 0
        let fallbackAvail: Int64 = hasStatFS ? Int64(sfs.f_bavail) * Int64(sfs.f_bsize) : 0

        let totalBytes = Int64(resourceValues?.volumeTotalCapacity ?? 0) > 0
            ? Int64(resourceValues!.volumeTotalCapacity!)
            : fallbackTotal

        let importantAvail = resourceValues?.volumeAvailableCapacityForImportantUsage ?? 0
        let basicAvail = Int64(resourceValues?.volumeAvailableCapacity ?? 0)
        let availableBytes: Int64
        if importantAvail > 0 && (totalBytes == 0 || importantAvail <= totalBytes) {
            availableBytes = importantAvail
        } else if basicAvail > 0 {
            availableBytes = basicAvail
        } else {
            availableBytes = max(0, fallbackAvail)
        }

        let rawName = resourceValues?.volumeLocalizedName
            ?? resourceValues?.volumeName
            ?? (mountURL.path == "/" ? "Macintosh HD" : mountURL.lastPathComponent)
        let name = rawName.isEmpty ? "Macintosh HD" : rawName

        let isRoot = (mountURL.path == "/")
        let isLocal = resourceValues?.volumeIsLocal ?? (!hasStatFS || (sfs.f_flags & UInt32(MNT_LOCAL)) != 0)
        let isNetwork = !isLocal
        let isRemovable = resourceValues?.volumeIsRemovable ?? false
        let isEjectable = resourceValues?.volumeIsEjectable ?? false
        let isInternal = resourceValues?.volumeIsInternal ?? (isRoot || (!isNetwork && !isRemovable && !isEjectable))
        let isReadOnly = resourceValues?.volumeIsReadOnly ?? (hasStatFS && (sfs.f_flags & UInt32(MNT_RDONLY)) != 0)

        return VolumeInfo(
            name: name,
            mountPoint: mountURL,
            fileSystemType: fsType,
            totalCapacityBytes: max(0, totalBytes),
            availableCapacityBytes: max(0, min(totalBytes > 0 ? totalBytes : availableBytes, availableBytes)),
            isInternal: isInternal,
            isRemovable: isRemovable,
            isEjectable: isEjectable,
            isNetwork: isNetwork,
            isReadOnly: isReadOnly
        )
    }
}
