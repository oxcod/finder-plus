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
    public let homeDirectoryURL: URL

    public init(homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
    }

    public func listVolumes() async -> [VolumeInfo] {
        Self.enumerateMountedVolumesSync()
    }

    public func sidebarItems(includeTags: Bool) async -> [SidebarItem] {
        var items: [SidebarItem] = []

        // 1. Favorites (Home, Desktop, Downloads, Documents, /Users/pkq/projects, Applications)
        var favorites = SidebarItem.defaultFavorites(home: homeDirectoryURL)
        let explicitProjectsURL = URL(fileURLWithPath: "/Users/pkq/projects", isDirectory: true)
        if !favorites.contains(where: { $0.url?.standardizedFileURL == explicitProjectsURL.standardizedFileURL }) {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: explicitProjectsURL.path, isDirectory: &isDir), isDir.boolValue {
                favorites.append(SidebarItem(
                    id: "fav:pkq-projects",
                    title: "projects",
                    url: explicitProjectsURL,
                    section: .favorites,
                    sfSymbol: "hammer"
                ))
            }
        }
        items.append(contentsOf: favorites)

        // 2. Mounted Volumes
        let volumes = Self.enumerateMountedVolumesSync()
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

        // 3. iCloud Drive (if present on disk)
        let iCloudDocsURL = homeDirectoryURL
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isCloudDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: iCloudDocsURL.path, isDirectory: &isCloudDir), isCloudDir.boolValue {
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
        AsyncStream { continuation in
            continuation.yield(Self.enumerateMountedVolumesSync())

            let observerBox = WorkspaceObserverBox()
            let center = NSWorkspace.shared.notificationCenter
            let notificationNames: [Notification.Name] = [
                NSWorkspace.didMountNotification,
                NSWorkspace.didUnmountNotification,
                NSWorkspace.didRenameVolumeNotification
            ]

            let registered = notificationNames.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    continuation.yield(Self.enumerateMountedVolumesSync())
                }
            }
            observerBox.store(registered)

            continuation.onTermination = { @Sendable _ in
                observerBox.tearDown()
            }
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
