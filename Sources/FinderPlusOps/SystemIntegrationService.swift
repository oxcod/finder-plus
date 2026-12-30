import Foundation
import AppKit
import UniformTypeIdentifiers
import Darwin
import FinderPlusCore

// MARK: - Injectable Backend Protocol (Zero Live Host Mutation in Unit Tests!)

public protocol SystemIntegrationBackendProtocol: Sendable {
    func readGlobalNSFileViewer() async -> String?
    func writeGlobalNSFileViewer(_ bundleID: String?) async throws

    func readDefaultFolderHandlerBundleID() async -> String?
    func writeDefaultFolderHandler(bundleID: String, appBundleURL: URL?) async throws

    func readFinderBool(key: String) async -> Bool?
    func writeFinderBool(key: String, value: Bool?) async throws

    func relaunchAppleFinderIfNeeded(shouldActivate: Bool) async
}

// MARK: - Live User-Space macOS Backend (100% SIP-Safe)

public struct LiveSystemIntegrationBackend: SystemIntegrationBackendProtocol, Sendable {
    private static let appleFinderBundleURL = URL(
        fileURLWithPath: "/System/Library/CoreServices/Finder.app",
        isDirectory: true
    )
    private static let defaultLSRegisterExecutableURL = URL(
        fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    )

    private let launchServicesPlistURL: URL
    private let lsregisterExecutableURL: URL
    private let setDefaultFolderHandlerAction: @Sendable (URL) async throws -> Void
    private let readEffectiveFolderHandlerAction: @Sendable () async -> String?
    private let resolveApplicationURLAction: @Sendable (String) -> URL?
    private let verificationPollAttempts: Int
    private let verificationPollDelayNs: UInt64

    public init() {
        self.launchServicesPlistURL = Self.defaultLaunchServicesPlistURL
        self.lsregisterExecutableURL = Self.defaultLSRegisterExecutableURL
        self.setDefaultFolderHandlerAction = { appURL in
            try await NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: .folder)
        }
        self.readEffectiveFolderHandlerAction = {
            guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: .folder) else {
                return nil
            }
            return Bundle(url: appURL)?.bundleIdentifier
        }
        self.resolveApplicationURLAction = { bundleID in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }
        self.verificationPollAttempts = 5
        self.verificationPollDelayNs = 40_000_000 // 40ms
    }

    init(
        launchServicesPlistURL: URL,
        lsregisterExecutableURL: URL = defaultLSRegisterExecutableURL,
        setDefaultFolderHandlerAction: @escaping @Sendable (URL) async throws -> Void,
        readEffectiveFolderHandlerAction: @escaping @Sendable () async -> String?,
        resolveApplicationURLAction: @escaping @Sendable (String) -> URL? = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        },
        verificationPollAttempts: Int = 2,
        verificationPollDelayNs: UInt64 = 5_000_000
    ) {
        self.launchServicesPlistURL = launchServicesPlistURL
        self.lsregisterExecutableURL = lsregisterExecutableURL
        self.setDefaultFolderHandlerAction = setDefaultFolderHandlerAction
        self.readEffectiveFolderHandlerAction = readEffectiveFolderHandlerAction
        self.resolveApplicationURLAction = resolveApplicationURLAction
        self.verificationPollAttempts = max(1, verificationPollAttempts)
        self.verificationPollDelayNs = verificationPollDelayNs
    }

    public func readGlobalNSFileViewer() async -> String? {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        if let val = CFPreferencesCopyValue(
            "NSFileViewer" as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? String, !val.isEmpty {
            return val
        }
        return nil
    }

    public func writeGlobalNSFileViewer(_ bundleID: String?) async throws {
        if let bundleID, !bundleID.isEmpty {
            let out = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/defaults"),
                arguments: ["write", "-g", "NSFileViewer", "-string", bundleID]
            )
            guard out.terminationStatus == 0, out.terminationReason == .exit else {
                throw FinderPlusError.systemIntegrationFailed("Failed to write -g NSFileViewer: \(out.stderrString)")
            }
        } else {
            if await readGlobalNSFileViewer() != nil {
                let out = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/defaults"),
                    arguments: ["delete", "-g", "NSFileViewer"]
                )
                if out.terminationStatus != 0 || out.terminationReason != .exit {
                    if await readGlobalNSFileViewer() != nil {
                        throw FinderPlusError.systemIntegrationFailed("Failed to delete -g NSFileViewer: \(out.stderrString)")
                    }
                }
            }
        }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
    }

    /// Queries the actual effective OS handler via `NSWorkspace` FIRST (never trusting a stale plist over LaunchServices!).
    public func readDefaultFolderHandlerBundleID() async -> String? {
        if let effectiveBundleID = await readEffectiveFolderHandlerAction(), !effectiveBundleID.isEmpty {
            return effectiveBundleID
        }
        if let plistBundleID = Self.readLSHandlersFolderBundleID(at: launchServicesPlistURL) {
            return plistBundleID
        }
        return FinderReplacementStatus.appleFinderBundleIdentifier
    }

    public func writeDefaultFolderHandler(bundleID: String, appBundleURL: URL?) async throws {
        let resolvedBundleURL: URL?
        if bundleID.caseInsensitiveCompare(FinderReplacementStatus.appleFinderBundleIdentifier) == .orderedSame {
            resolvedBundleURL = appBundleURL ?? Self.appleFinderBundleURL
        } else if bundleID.caseInsensitiveCompare(FinderReplacementStatus.finderPlusBundleIdentifier) == .orderedSame {
            resolvedBundleURL = appBundleURL ?? Self.locateInstalledFinderPlusBundle()
        } else {
            // Arbitrary third-party folder handler (e.g. from pre-activation backup): resolve by its own bundle ID,
            // NEVER falling back to `locateInstalledFinderPlusBundle()`!
            resolvedBundleURL = appBundleURL ?? resolveApplicationURLAction(bundleID)
        }

        // 1. Require target `.app` bundle to exist on disk and verify its bundle ID when readable.
        guard let resolvedBundleURL, FileManager.default.fileExists(atPath: resolvedBundleURL.path) else {
            throw FinderPlusError.systemIntegrationFailed("Target bundle for \(bundleID) not found")
        }
        if let actualBundleID = Bundle(url: resolvedBundleURL)?.bundleIdentifier,
           actualBundleID.caseInsensitiveCompare(bundleID) != .orderedSame {
            throw FinderPlusError.systemIntegrationFailed(
                "Target bundle at \(resolvedBundleURL.path) has bundle ID \(actualBundleID), expected \(bundleID)"
            )
        }

        // 2. Register bundle in LaunchServices (propagate failures instead of swallowing!).
        if FileManager.default.isExecutableFile(atPath: lsregisterExecutableURL.path) {
            let lsOut = try await ProcessRunner.run(
                executableURL: lsregisterExecutableURL,
                arguments: ["-f", resolvedBundleURL.path]
            )
            guard lsOut.terminationStatus == 0, lsOut.terminationReason == .exit else {
                let detail = lsOut.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                throw FinderPlusError.systemIntegrationFailed(
                    "lsregister failed for \(bundleID) (status \(lsOut.terminationStatus))" +
                    (detail.isEmpty ? "" : ": \(detail)")
                )
            }
        }

        // 3. Call official `NSWorkspace.shared.setDefaultApplication` and PROPAGATE any error!
        do {
            try await setDefaultFolderHandlerAction(resolvedBundleURL)
        } catch let fpError as FinderPlusError {
            throw fpError
        } catch {
            throw FinderPlusError.systemIntegrationFailed(
                "NSWorkspace.setDefaultApplication failed for \(bundleID): \(error.localizedDescription)"
            )
        }

        // 4. Atomically synchronize `com.apple.launchservices.secure.plist` `LSHandlers` entry for `public.folder`
        // with strict type validation and readback verification.
        try Self.updateLSHandlersPlist(bundleID: bundleID, at: launchServicesPlistURL)
        guard let verifiedPlistBundleID = Self.readLSHandlersFolderBundleID(at: launchServicesPlistURL),
              verifiedPlistBundleID.caseInsensitiveCompare(bundleID) == .orderedSame else {
            throw FinderPlusError.systemIntegrationFailed(
                "LaunchServices plist public.folder handler verification failed for \(bundleID)"
            )
        }

        // 5. Verify actual effective OS handler via `NSWorkspace` (NOT merely reading back the plist we wrote!).
        var lastObservedHandler: String?
        for attempt in 0..<verificationPollAttempts {
            let effective = await readEffectiveFolderHandlerAction()
            lastObservedHandler = effective
            if let effective, effective.caseInsensitiveCompare(bundleID) == .orderedSame {
                return
            }
            if attempt + 1 < verificationPollAttempts {
                try? await Task.sleep(nanoseconds: verificationPollDelayNs)
            }
        }

        throw FinderPlusError.systemIntegrationFailed(
            "Effective NSWorkspace folder handler verification failed: expected \(bundleID), observed \(lastObservedHandler ?? "nil")"
        )
    }

    public func readFinderBool(key: String) async -> Bool? {
        let domain = "com.apple.finder" as CFString
        CFPreferencesAppSynchronize(domain)
        guard let raw = CFPreferencesCopyAppValue(key as CFString, domain) else {
            return nil
        }
        if let boolVal = raw as? Bool {
            return boolVal
        }
        if let strVal = raw as? String {
            switch strVal.lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        }
        return nil
    }

    public func writeFinderBool(key: String, value: Bool?) async throws {
        if let value {
            let out = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/defaults"),
                arguments: ["write", "com.apple.finder", key, "-bool", value ? "true" : "false"]
            )
            guard out.terminationStatus == 0, out.terminationReason == .exit else {
                throw FinderPlusError.systemIntegrationFailed("Failed to update com.apple.finder \(key): \(out.stderrString)")
            }
        } else {
            if await readFinderBool(key: key) != nil {
                let out = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/defaults"),
                    arguments: ["delete", "com.apple.finder", key]
                )
                if out.terminationStatus != 0 || out.terminationReason != .exit {
                    if await readFinderBool(key: key) != nil {
                        throw FinderPlusError.systemIntegrationFailed("Failed to delete com.apple.finder \(key): \(out.stderrString)")
                    }
                }
            }
        }
        CFPreferencesAppSynchronize("com.apple.finder" as CFString)
    }

    public func relaunchAppleFinderIfNeeded(shouldActivate: Bool) async {
        _ = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/killall"),
            arguments: ["Finder"]
        )
        if shouldActivate {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: Self.appleFinderBundleURL, configuration: config)
        }
    }

    // MARK: - LaunchServices User-Domain Plist Helpers

    private static var defaultLaunchServicesPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist")
    }

    static func locateInstalledFinderPlusBundle() -> URL? {
        if Bundle.main.bundleURL.pathExtension.lowercased() == "app",
           Bundle.main.bundleIdentifier == FinderReplacementStatus.finderPlusBundleIdentifier {
            return Bundle.main.bundleURL
        }
        let fm = FileManager.default
        let candidates = [
            URL(fileURLWithPath: "/Applications/FinderPlus.app", isDirectory: true),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/FinderPlus.app", isDirectory: true),
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("build/FinderPlus.app", isDirectory: true)
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    static func readLSHandlersFolderBundleID(at customPlistURL: URL? = nil) -> String? {
        let plistURL = customPlistURL ?? defaultLaunchServicesPlistURL
        guard let data = try? Data(contentsOf: plistURL),
              let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let handlers = root["LSHandlers"] as? [[String: Any]] else {
            return nil
        }
        for entry in handlers {
            if let contentType = entry["LSHandlerContentType"] as? String,
               contentType == "public.folder",
               let roleAll = entry["LSHandlerRoleAll"] as? String,
               !roleAll.isEmpty {
                return roleAll
            }
        }
        return nil
    }

    static func updateLSHandlersPlist(bundleID: String, at customPlistURL: URL? = nil) throws {
        guard !bundleID.isEmpty else {
            throw FinderPlusError.systemIntegrationFailed("Bundle identifier for LSHandlers cannot be empty")
        }
        let plistURL = (customPlistURL ?? defaultLaunchServicesPlistURL).standardizedFileURL
        let parentDir = plistURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var root: [String: Any] = [:]
        if let st = POSIXFileHelpers.lstatInfo(at: plistURL) {
            if st.isSymlink || st.isDirectory {
                throw FinderPlusError.systemIntegrationFailed(
                    "Refusing to overwrite non-regular LaunchServices plist at \(plistURL.path)"
                )
            }
            let existingData: Data
            do {
                existingData = try Data(contentsOf: plistURL)
            } catch {
                throw FinderPlusError.systemIntegrationFailed(
                    "Unable to read LaunchServices plist at \(plistURL.path): \(error.localizedDescription)"
                )
            }
            if !existingData.isEmpty {
                guard let parsed = try? PropertyListSerialization.propertyList(from: existingData, options: [], format: nil),
                      let dict = parsed as? [String: Any] else {
                    // Fail safely instead of clobbering an unreadable LaunchServices plist with `[:]`!
                    throw FinderPlusError.systemIntegrationFailed(
                        "Refusing to overwrite unreadable LaunchServices plist at \(plistURL.path)"
                    )
                }
                root = dict
            }
        }

        // Strict type checking on `LSHandlers` (never silently drop malformed entries!).
        var handlers: [[String: Any]] = []
        if let rawHandlersValue = root["LSHandlers"] {
            guard let rawArray = rawHandlersValue as? [Any] else {
                throw FinderPlusError.systemIntegrationFailed(
                    "Malformed LSHandlers (expected Array) in LaunchServices plist at \(plistURL.path)"
                )
            }
            handlers.reserveCapacity(rawArray.count + 1)
            for item in rawArray {
                guard let entry = item as? [String: Any] else {
                    throw FinderPlusError.systemIntegrationFailed(
                        "Malformed LSHandlers element (expected Dictionary) in LaunchServices plist at \(plistURL.path)"
                    )
                }
                if let rawContentType = entry["LSHandlerContentType"], !(rawContentType is String) {
                    throw FinderPlusError.systemIntegrationFailed(
                        "Malformed LSHandlerContentType (expected String) in LaunchServices plist at \(plistURL.path)"
                    )
                }
                handlers.append(entry)
            }
        }

        // Only manage `public.folder`; leave any separate `public.directory` handler intact!
        handlers.removeAll { entry in
            (entry["LSHandlerContentType"] as? String) == "public.folder"
        }
        handlers.append([
            "LSHandlerContentType": "public.folder",
            "LSHandlerRoleAll": bundleID
        ])
        root["LSHandlers"] = handlers

        let binaryPlist = try PropertyListSerialization.data(
            fromPropertyList: root,
            format: .binary,
            options: 0
        )

        // Write exclusively to a sibling temp file, fsync, and atomically replace `plistURL`.
        let tempPlistURL = parentDir.appendingPathComponent(".ls-plist-\(UUID().uuidString).tmp")
        try Self.writeExclusiveFile(data: binaryPlist, to: tempPlistURL, mode: 0o600)
        if Darwin.rename(tempPlistURL.path, plistURL.path) != 0 {
            let err = errno
            _ = Darwin.unlink(tempPlistURL.path)
            throw FinderPlusError.systemIntegrationFailed(
                "Failed to atomically replace LaunchServices plist: \(String(cString: strerror(err)))"
            )
        }
    }

    /// Writes `data` to a brand-new file created with `O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `fchmod`, and `fsync`.
    static func writeExclusiveFile(data: Data, to url: URL, mode: mode_t) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else {
            let err = errno
            if err == EEXIST {
                throw FinderPlusError.destinationAlreadyExists(url)
            }
            throw FinderPlusError.ioFailure(
                "Failed to create exclusive file at \(url.path): \(String(cString: strerror(err)))"
            )
        }

        var succeeded = false
        defer {
            Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlink(url.path)
            }
        }

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    let err = errno
                    throw FinderPlusError.ioFailure(
                        "Write failed for \(url.path): \(String(cString: strerror(err)))"
                    )
                }
                offset += written
            }
        }

        if Darwin.fchmod(fd, mode) != 0 {
            let err = errno
            throw FinderPlusError.ioFailure(
                "fchmod failed for \(url.path): \(String(cString: strerror(err)))"
            )
        }
        if Darwin.fsync(fd) != 0 {
            let err = errno
            throw FinderPlusError.ioFailure(
                "fsync failed for \(url.path): \(String(cString: strerror(err)))"
            )
        }
        succeeded = true
    }
}

// MARK: - SystemIntegrationService

/// SIP-safe user-space Apple Finder replacement (`NSFileViewer`, `public.folder` handler, `fp` CLI)
/// with actor-serialized & cross-process `flock`-locked transactions, exclusive pre-activation backup
/// snapshotting with integrity checks, partial-failure compensation rollback, and verified restoration.
public actor SystemIntegrationService: SystemIntegrationServiceProtocol {
    public static let cliLauncherMarker = "# FinderPlus CLI Launcher"

    private let backupFileURL: URL
    private let lockFileURL: URL
    private let cliDirectories: [URL]
    private let hasCustomCLIDirectories: Bool
    private let defaultExecutableURL: URL?
    private let backend: any SystemIntegrationBackendProtocol

    // Non-reentrant actor transaction serialization across `await` suspension points.
    private var isTransactionActive: Bool = false
    private var transactionWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        backupFileURL: URL = FinderPlusPaths.systemIntegrationBackupFileURL,
        cliDirectories: [URL]? = nil,
        defaultExecutableURL: URL? = nil,
        backend: any SystemIntegrationBackendProtocol = LiveSystemIntegrationBackend()
    ) {
        let cleanBackupURL = backupFileURL.standardizedFileURL
        self.backupFileURL = cleanBackupURL
        self.lockFileURL = cleanBackupURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(cleanBackupURL.lastPathComponent).lock")
            .standardizedFileURL
        if let cliDirectories {
            self.cliDirectories = cliDirectories
            self.hasCustomCLIDirectories = true
        } else {
            let homeLocalBin = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/bin", isDirectory: true)
            self.cliDirectories = [
                homeLocalBin,
                URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true)
            ]
            self.hasCustomCLIDirectories = false
        }
        self.defaultExecutableURL = defaultExecutableURL
        self.backend = backend
    }

    /// Exposed internally for regression tests verifying cross-process `flock` serialization.
    nonisolated var transactionLockFileURL: URL {
        lockFileURL
    }

    // MARK: - Non-Reentrant Actor + Cross-Process `flock` Transaction Serialization

    private func withSerializedTransaction<T: Sendable>(
        _ operation: () async throws -> T
    ) async throws -> T {
        if Task.isCancelled {
            throw FinderPlusError.operationCancelled
        }
        while isTransactionActive {
            await withCheckedContinuation { continuation in
                transactionWaiters.append(continuation)
            }
        }
        isTransactionActive = true
        defer {
            isTransactionActive = false
            if !transactionWaiters.isEmpty {
                let next = transactionWaiters.removeFirst()
                next.resume()
            }
        }

        if Task.isCancelled {
            throw FinderPlusError.operationCancelled
        }

        let lockFD = try await Self.acquireCrossProcessLock(at: lockFileURL)
        defer {
            Self.releaseCrossProcessLock(fd: lockFD)
        }

        return try await operation()
    }

    private static func acquireCrossProcessLock(at lockURL: URL) async throws -> Int32 {
        try FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    let err = errno
                    continuation.resume(throwing: FinderPlusError.systemIntegrationFailed(
                        "Failed to open system integration lock file at \(lockURL.path): \(String(cString: strerror(err)))"
                    ))
                    return
                }

                while true {
                    if flock(fd, LOCK_EX) == 0 {
                        continuation.resume(returning: fd)
                        return
                    }
                    if errno == EINTR {
                        continue
                    }
                    let err = errno
                    Darwin.close(fd)
                    continuation.resume(throwing: FinderPlusError.systemIntegrationFailed(
                        "Failed to acquire cross-process lock on \(lockURL.path): \(String(cString: strerror(err)))"
                    ))
                    return
                }
            }
        }
    }

    private static func releaseCrossProcessLock(fd: Int32) {
        _ = flock(fd, LOCK_UN)
        Darwin.close(fd)
    }

    // MARK: - Public API

    public func currentStatus() async -> FinderReplacementStatus {
        await currentStatusUnlocked()
    }

    private func currentStatusUnlocked() async -> FinderReplacementStatus {
        let nsFileViewer = await backend.readGlobalNSFileViewer()
        let folderHandler = await backend.readDefaultFolderHandlerBundleID()
            ?? FinderReplacementStatus.appleFinderBundleIdentifier
        let quitEnabled = (await backend.readFinderBool(key: "QuitMenuItem")) ?? false
        let createDesktop = await backend.readFinderBool(key: "CreateDesktop")
        let desktopHidden = (createDesktop == false)
        let installedCLIs = probeInstalledCLILinks()
        let hasBackup = FileManager.default.fileExists(atPath: backupFileURL.path)

        return FinderReplacementStatus(
            isNSFileViewerActive: nsFileViewer == FinderReplacementStatus.finderPlusBundleIdentifier,
            isDefaultFolderHandler: folderHandler.caseInsensitiveCompare(FinderReplacementStatus.finderPlusBundleIdentifier) == .orderedSame,
            currentNSFileViewer: nsFileViewer,
            currentFolderHandlerBundleID: folderHandler,
            isFinderQuitMenuEnabled: quitEnabled,
            isFinderDesktopHidden: desktopHidden,
            installedCLIPaths: installedCLIs,
            hasBackupSnapshot: hasBackup
        )
    }

    public func activateAsDefaultFileManager(
        installCLI: Bool,
        allowQuitFinder: Bool,
        hideFinderDesktop: Bool
    ) async throws -> FinderReplacementStatus {
        try await withSerializedTransaction {
            // Capture current pre-call values so partial failures can compensate back cleanly.
            let preCallViewer = await backend.readGlobalNSFileViewer()
            let preCallHandler = await backend.readDefaultFolderHandlerBundleID()
                ?? FinderReplacementStatus.appleFinderBundleIdentifier
            let preCallQuit = await backend.readFinderBool(key: "QuitMenuItem")
            let preCallDesktop = await backend.readFinderBool(key: "CreateDesktop")

            // 1. Capture initial pre-activation snapshot exclusively (`O_CREAT|O_EXCL`) with integrity checks
            //    (NEVER overwriting an existing valid or corrupt backup snapshot!).
            let (_, createdNewBackup) = try await snapshotPreActivationStateIfNeeded(
                capturedViewer: preCallViewer,
                capturedHandler: preCallHandler,
                capturedDesktop: preCallDesktop,
                capturedQuit: preCallQuit
            )

            var mutatedNSFileViewer = false
            var mutatedFolderHandler = false
            var mutatedQuitMenuItem = false

            do {
                // 2. Set global `-g NSFileViewer` to `com.finderplus.app`.
                try await backend.writeGlobalNSFileViewer(FinderReplacementStatus.finderPlusBundleIdentifier)
                mutatedNSFileViewer = true

                // 3. Register `com.finderplus.app` as default `public.folder` role handler.
                let appBundle = LiveSystemIntegrationBackend.locateInstalledFinderPlusBundle()
                try await backend.writeDefaultFolderHandler(
                    bundleID: FinderReplacementStatus.finderPlusBundleIdentifier,
                    appBundleURL: appBundle
                )
                mutatedFolderHandler = true

                // 4. Install `fp` CLI launcher into `~/.local/bin/fp` (and `/opt/homebrew/bin/fp` if writable & safe).
                if installCLI, let execURL = resolveExecutableForCLI(appBundleURL: appBundle) {
                    _ = try? await installCLILauncherUnlocked(executableURL: execURL)
                }

                // 5. Apply opt-in `com.apple.finder` QuitMenuItem & CreateDesktop switches.
                try await backend.writeFinderBool(key: "QuitMenuItem", value: allowQuitFinder)
                mutatedQuitMenuItem = true

                let desiredCreateDesktop = !hideFinderDesktop
                if hideFinderDesktop || preCallDesktop == false {
                    try await backend.writeFinderBool(key: "CreateDesktop", value: desiredCreateDesktop)
                    if preCallDesktop != desiredCreateDesktop {
                        await backend.relaunchAppleFinderIfNeeded(shouldActivate: false)
                    }
                }
            } catch {
                // Compensate / roll back every step mutated during this failed activation transaction!
                var rollbackSucceeded = true

                if mutatedQuitMenuItem {
                    do {
                        try await backend.writeFinderBool(key: "QuitMenuItem", value: preCallQuit)
                    } catch {
                        rollbackSucceeded = false
                    }
                }
                if mutatedFolderHandler {
                    do {
                        try await backend.writeDefaultFolderHandler(bundleID: preCallHandler, appBundleURL: nil)
                    } catch {
                        rollbackSucceeded = false
                    }
                }
                if mutatedNSFileViewer {
                    do {
                        try await backend.writeGlobalNSFileViewer(preCallViewer)
                    } catch {
                        rollbackSucceeded = false
                    }
                }

                // Remove the newly created backup snapshot ONLY if rollback of all mutations succeeded;
                // if any rollback step failed, retain the snapshot so recovery remains possible.
                if createdNewBackup && rollbackSucceeded && FileManager.default.fileExists(atPath: backupFileURL.path) {
                    try? FileManager.default.removeItem(at: backupFileURL)
                }
                throw error
            }

            return await currentStatusUnlocked()
        }
    }

    public func restoreAppleFinder() async throws -> FinderReplacementStatus {
        try await withSerializedTransaction {
            let backup = try loadAndValidateExistingBackupIfPresent()

            // 1. Restore or delete `-g NSFileViewer` (never restoring back to `com.finderplus.app`).
            let restoredViewer: String? = if let prev = backup?.previousNSFileViewer,
                                             !prev.isEmpty,
                                             prev != FinderReplacementStatus.finderPlusBundleIdentifier {
                prev
            } else {
                nil
            }
            try await backend.writeGlobalNSFileViewer(restoredViewer)

            // 2. Restore `public.folder` handler to pre-activation handler (defaulting to `com.apple.finder`).
            let restoredFolderHandler: String = if let prevHandler = backup?.previousFolderHandlerBundleID,
                                                   !prevHandler.isEmpty,
                                                   prevHandler.caseInsensitiveCompare(FinderReplacementStatus.finderPlusBundleIdentifier) != .orderedSame {
                prevHandler
            } else {
                FinderReplacementStatus.appleFinderBundleIdentifier
            }
            try await backend.writeDefaultFolderHandler(bundleID: restoredFolderHandler, appBundleURL: nil)

            // 3. Restore `CreateDesktop` and `QuitMenuItem` from backup snapshot.
            let previousDesktopBeforeRestore = await backend.readFinderBool(key: "CreateDesktop")
            try await backend.writeFinderBool(key: "CreateDesktop", value: backup?.previousFinderCreateDesktop)
            try await backend.writeFinderBool(key: "QuitMenuItem", value: backup?.previousFinderQuitMenuItem)

            // 4. Verify EVERY restored setting BEFORE deleting the backup snapshot!
            let observedViewer = await backend.readGlobalNSFileViewer()
            if observedViewer != restoredViewer {
                throw FinderPlusError.systemIntegrationFailed(
                    "Post-restore verification failed for NSFileViewer: expected \(restoredViewer ?? "nil"), observed \(observedViewer ?? "nil")"
                )
            }

            let observedFolderHandler = await backend.readDefaultFolderHandlerBundleID()
            guard let observedFolderHandler,
                  observedFolderHandler.caseInsensitiveCompare(restoredFolderHandler) == .orderedSame else {
                throw FinderPlusError.systemIntegrationFailed(
                    "Post-restore verification failed for public.folder handler: expected \(restoredFolderHandler), observed \(observedFolderHandler ?? "nil")"
                )
            }

            let observedDesktop = await backend.readFinderBool(key: "CreateDesktop")
            if observedDesktop != backup?.previousFinderCreateDesktop {
                throw FinderPlusError.systemIntegrationFailed(
                    "Post-restore verification failed for CreateDesktop"
                )
            }

            let observedQuit = await backend.readFinderBool(key: "QuitMenuItem")
            if observedQuit != backup?.previousFinderQuitMenuItem {
                throw FinderPlusError.systemIntegrationFailed(
                    "Post-restore verification failed for QuitMenuItem"
                )
            }

            // 5. Delete backup snapshot ONLY after all restore AND verification steps succeeded!
            if FileManager.default.fileExists(atPath: backupFileURL.path) {
                try FileManager.default.removeItem(at: backupFileURL)
            }

            if previousDesktopBeforeRestore == false && backup?.previousFinderCreateDesktop != false {
                await backend.relaunchAppleFinderIfNeeded(shouldActivate: false)
            }

            return await currentStatusUnlocked()
        }
    }

    public func installCLILauncher(executableURL: URL) async throws -> [URL] {
        try await withSerializedTransaction {
            try await installCLILauncherUnlocked(executableURL: executableURL)
        }
    }

    private func installCLILauncherUnlocked(executableURL: URL) async throws -> [URL] {
        let targetExec = executableURL.standardizedFileURL
        guard POSIXFileHelpers.existsNoFollow(at: targetExec) else {
            throw FinderPlusError.itemNotFound(targetExec)
        }

        let fm = FileManager.default
        var installedLinks: [URL] = []
        var skippedForeignBinaryURL: URL?

        for (index, dir) in cliDirectories.enumerated() {
            let cleanDir = dir.standardizedFileURL
            if !fm.fileExists(atPath: cleanDir.path) {
                let homePath = fm.homeDirectoryForCurrentUser.standardizedFileURL.path
                if hasCustomCLIDirectories || cleanDir.path.hasPrefix(homePath) || index == 0 {
                    do {
                        try fm.createDirectory(at: cleanDir, withIntermediateDirectories: true)
                    } catch {
                        continue
                    }
                } else {
                    continue
                }
            }

            guard fm.isWritableFile(atPath: cleanDir.path) else {
                continue
            }

            let launcherURL = cleanDir.appendingPathComponent("fp")
            let existedAsManaged: Bool
            if POSIXFileHelpers.existsNoFollow(at: launcherURL) {
                // Protect unrelated third-party `fp` binaries (e.g. Free Pascal `fp`)!
                // NEVER unlink `launcherURL` before the replacement temp file is created and verified!
                guard Self.isManagedFinderPlusCLILauncher(at: launcherURL) else {
                    if skippedForeignBinaryURL == nil {
                        skippedForeignBinaryURL = launcherURL
                    }
                    continue
                }
                existedAsManaged = true
            } else {
                existedAsManaged = false
            }

            let scriptText = Self.generateCLILauncherScript(targetExecutablePath: targetExec.path)
            let tempLauncherURL = cleanDir.appendingPathComponent(".fp-launcher-\(UUID().uuidString)")
            do {
                try LiveSystemIntegrationBackend.writeExclusiveFile(
                    data: Data(scriptText.utf8),
                    to: tempLauncherURL,
                    mode: 0o755
                )

                if existedAsManaged {
                    // Atomically replace the verified managed launcher with zero missing-file window.
                    if Darwin.rename(tempLauncherURL.path, launcherURL.path) != 0 {
                        let err = errno
                        _ = Darwin.unlink(tempLauncherURL.path)
                        throw FinderPlusError.ioFailure("rename failed: \(String(cString: strerror(err)))")
                    }
                } else {
                    // New install: use `RENAME_EXCL` so a foreign binary racing into place is NEVER clobbered!
                    let dirFD = Darwin.open(cleanDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                    guard dirFD >= 0 else {
                        let err = errno
                        _ = Darwin.unlink(tempLauncherURL.path)
                        throw FinderPlusError.ioFailure("open dir failed: \(String(cString: strerror(err)))")
                    }
                    defer { Darwin.close(dirFD) }

                    let renameErr = POSIXFileHelpers.renameExclusive(
                        sourceDirFD: dirFD,
                        sourceName: tempLauncherURL.lastPathComponent,
                        destDirFD: dirFD,
                        destName: launcherURL.lastPathComponent,
                        allowRegularFileLinkFallback: true
                    )
                    if renameErr != 0 {
                        if renameErr == EEXIST && Self.isManagedFinderPlusCLILauncher(at: launcherURL) {
                            if Darwin.rename(tempLauncherURL.path, launcherURL.path) != 0 {
                                let err = errno
                                _ = Darwin.unlink(tempLauncherURL.path)
                                throw FinderPlusError.ioFailure("rename failed: \(String(cString: strerror(err)))")
                            }
                        } else {
                            _ = Darwin.unlink(tempLauncherURL.path)
                            if renameErr == EEXIST {
                                if skippedForeignBinaryURL == nil {
                                    skippedForeignBinaryURL = launcherURL
                                }
                                continue
                            }
                            throw FinderPlusError.ioFailure("exclusive rename failed: \(String(cString: strerror(renameErr)))")
                        }
                    }
                }

                installedLinks.append(launcherURL)
            } catch {
                _ = Darwin.unlink(tempLauncherURL.path)
                if index == 0 && installedLinks.isEmpty {
                    throw FinderPlusError.systemIntegrationFailed(
                        "Failed to install fp CLI launcher at \(launcherURL.path): \(error.localizedDescription)"
                    )
                }
            }
        }

        if installedLinks.isEmpty, let foreign = skippedForeignBinaryURL {
            throw FinderPlusError.systemIntegrationFailed(
                "Refusing to overwrite unrelated existing binary at \(foreign.path)"
            )
        }

        return installedLinks
    }

    /// Returns `true` ONLY when `url` is a FinderPlus-owned symlink or contains `# FinderPlus CLI Launcher`.
    nonisolated public static func isManagedFinderPlusCLILauncher(at url: URL) -> Bool {
        guard let st = POSIXFileHelpers.lstatInfo(at: url) else {
            return false
        }
        if st.isSymlink {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
                return false
            }
            let base = (target as NSString).lastPathComponent
            return base == "FinderPlus" || target.contains("FinderPlus.app")
        }
        if st.isRegularFile {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            var buf = [UInt8](repeating: 0, count: 512)
            let n = Darwin.read(fd, &buf, buf.count)
            guard n > 0 else { return false }
            let head = String(decoding: buf.prefix(n), as: UTF8.self)
            return head.contains(cliLauncherMarker)
        }
        return false
    }

    /// Generates a `0755` shell wrapper for `fp`:
    /// - Single-quotes `TARGET_EXEC` safely against shell expansion.
    /// - Parses arguments sequentially honoring `--` end-of-options AND two-argument flags (`--window-size`, `--search`),
    ///   so `fp --search "FolderSize" .` keeps `"FolderSize"` bound to `--search` and `fp -- --restore-finder` treats
    ///   `--restore-finder` as a literal file/folder path rather than executing a system rollback!
    /// - Kept strictly identical with `scripts/build-app-bundle.sh`'s `write_fp_launcher` template.
    nonisolated public static func generateCLILauncherScript(targetExecutablePath: String) -> String {
        let singleQuotedExec = "'" + targetExecutablePath.replacingOccurrences(of: "'", with: "'\\''") + "'"

        return """
        #!/bin/bash
        \(cliLauncherMarker) (managed by com.finderplus.app)
        set -euo pipefail

        TARGET_EXEC=\(singleQuotedExec)

        SCAN_ARGS=("$@")
        SCAN_IDX=0
        while [[ $SCAN_IDX -lt ${#SCAN_ARGS[@]} ]]; do
          arg="${SCAN_ARGS[$SCAN_IDX]}"
          if [[ "$arg" == "--" ]]; then
            break
          fi
          case "$arg" in
            --window-size|--search)
              SCAN_IDX=$((SCAN_IDX + 2))
              continue
              ;;
            -h|--help|-v|--version|--activate-default|--restore-finder)
              exec "$TARGET_EXEC" "$@"
              ;;
          esac
          SCAN_IDX=$((SCAN_IDX + 1))
        done

        APP_BUNDLE=""
        case "$TARGET_EXEC" in
          *.app/Contents/MacOS/*)
            APP_BUNDLE="${TARGET_EXEC%%/Contents/MacOS/*}"
            ;;
        esac

        if [[ -z "$APP_BUNDLE" || ! -d "$APP_BUNDLE" ]]; then
          exec "$TARGET_EXEC" "$@"
        fi

        resolve_abs_path() {
          local p="$1"
          if [[ "$p" != /* ]]; then
            p="${PWD}/${p}"
          fi
          if [[ -d "$p" ]]; then
            (cd "$p" 2>/dev/null && pwd) || printf '%s\\n' "$p"
          elif [[ -e "$p" || -L "$p" ]]; then
            local dir base
            dir="$(cd "$(dirname "$p")" 2>/dev/null && pwd)" || dir="$(dirname "$p")"
            base="$(basename "$p")"
            if [[ "$dir" == "/" ]]; then
              printf '/%s\\n' "$base"
            else
              printf '%s/%s\\n' "$dir" "$base"
            fi
          else
            printf '%s\\n' "$p"
          fi
        }

        RESOLVED_PATHS=()
        EXTRA_ARGS=()
        while [[ $# -gt 0 ]]; do
          case "$1" in
            -d|--dual)
              shift
              ;;
            --window-size|--search)
              EXTRA_ARGS+=("$1")
              if [[ $# -gt 1 ]]; then
                EXTRA_ARGS+=("$2")
                shift 2
              else
                shift
              fi
              ;;
            --window-size=*|--search=*)
              EXTRA_ARGS+=("$1")
              shift
              ;;
            --)
              shift
              while [[ $# -gt 0 ]]; do
                RESOLVED_PATHS+=("$(resolve_abs_path "$1")")
                shift
              done
              ;;
            -*)
              EXTRA_ARGS+=("$1")
              shift
              ;;
            *)
              RESOLVED_PATHS+=("$(resolve_abs_path "$1")")
              shift
              ;;
          esac
        done

        if [[ ${#RESOLVED_PATHS[@]} -eq 0 ]]; then
          RESOLVED_PATHS+=("$PWD")
        fi

        if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
          exec /usr/bin/open -a "$APP_BUNDLE" "${RESOLVED_PATHS[@]}" --args "${EXTRA_ARGS[@]}"
        else
          exec /usr/bin/open -a "$APP_BUNDLE" "${RESOLVED_PATHS[@]}"
        fi
        """ + "\n"
    }

    // MARK: - Exclusive Backup Snapshot Helpers (`O_CREAT|O_EXCL` + Integrity Checks)

    private func snapshotPreActivationStateIfNeeded(
        capturedViewer: String?,
        capturedHandler: String?,
        capturedDesktop: Bool?,
        capturedQuit: Bool?
    ) async throws -> (backup: SystemIntegrationBackup, createdNewBackup: Bool) {
        if let existing = try loadAndValidateExistingBackupIfPresent() {
            return (existing, false)
        }

        let backup = SystemIntegrationBackup(
            capturedAt: Date(),
            previousNSFileViewer: capturedViewer,
            previousFolderHandlerBundleID: capturedHandler,
            previousFinderCreateDesktop: capturedDesktop,
            previousFinderQuitMenuItem: capturedQuit
        )

        try FileManager.default.createDirectory(
            at: backupFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(backup)

        // Pre-write round-trip integrity check
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedCheck = try decoder.decode(SystemIntegrationBackup.self, from: data)
        guard decodedCheck.previousNSFileViewer == backup.previousNSFileViewer,
              decodedCheck.previousFolderHandlerBundleID == backup.previousFolderHandlerBundleID,
              decodedCheck.previousFinderCreateDesktop == backup.previousFinderCreateDesktop,
              decodedCheck.previousFinderQuitMenuItem == backup.previousFinderQuitMenuItem else {
            throw FinderPlusError.systemIntegrationFailed("Backup snapshot serialization integrity check failed")
        }

        do {
            try LiveSystemIntegrationBackend.writeExclusiveFile(data: data, to: backupFileURL, mode: 0o600)
        } catch FinderPlusError.destinationAlreadyExists {
            // Another process beat us to creating the initial backup snapshot: validate and preserve it!
            guard let existing = try loadAndValidateExistingBackupIfPresent() else {
                throw FinderPlusError.systemIntegrationFailed(
                    "Concurrent backup snapshot at \(backupFileURL.path) vanished or is invalid"
                )
            }
            return (existing, false)
        }

        // Post-write readback integrity verification
        guard let verified = try loadAndValidateExistingBackupIfPresent(),
              verified.previousNSFileViewer == backup.previousNSFileViewer,
              verified.previousFolderHandlerBundleID == backup.previousFolderHandlerBundleID,
              verified.previousFinderCreateDesktop == backup.previousFinderCreateDesktop,
              verified.previousFinderQuitMenuItem == backup.previousFinderQuitMenuItem else {
            _ = Darwin.unlink(backupFileURL.path)
            throw FinderPlusError.systemIntegrationFailed(
                "Post-write integrity verification failed for backup snapshot at \(backupFileURL.path)"
            )
        }

        return (verified, true)
    }

    private func loadAndValidateExistingBackupIfPresent() throws -> SystemIntegrationBackup? {
        guard let st = POSIXFileHelpers.lstatInfo(at: backupFileURL) else {
            return nil
        }
        guard st.isRegularFile else {
            throw FinderPlusError.systemIntegrationFailed(
                "Backup snapshot at \(backupFileURL.path) is not a regular file"
            )
        }
        let data: Data
        do {
            data = try Data(contentsOf: backupFileURL)
        } catch {
            throw FinderPlusError.systemIntegrationFailed(
                "Unable to read existing backup snapshot at \(backupFileURL.path): \(error.localizedDescription)"
            )
        }
        guard !data.isEmpty else {
            throw FinderPlusError.systemIntegrationFailed(
                "Existing backup snapshot at \(backupFileURL.path) is empty/corrupted"
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(SystemIntegrationBackup.self, from: data)
        } catch {
            throw FinderPlusError.systemIntegrationFailed(
                "Existing backup snapshot at \(backupFileURL.path) is corrupted: \(error.localizedDescription)"
            )
        }
    }

    private func probeInstalledCLILinks() -> [URL] {
        var found: [URL] = []
        for dir in cliDirectories {
            let candidate = dir.appendingPathComponent("fp").standardizedFileURL
            if Self.isManagedFinderPlusCLILauncher(at: candidate) {
                found.append(candidate)
            }
        }
        return found
    }

    private func resolveExecutableForCLI(appBundleURL: URL?) -> URL? {
        if let defaultExecutableURL, POSIXFileHelpers.existsNoFollow(at: defaultExecutableURL) {
            return defaultExecutableURL
        }
        if let appBundleURL {
            let bundledExec = appBundleURL.appendingPathComponent("Contents/MacOS/FinderPlus")
            if POSIXFileHelpers.existsNoFollow(at: bundledExec) {
                return bundledExec
            }
        }
        if let mainExec = Bundle.main.executableURL,
           mainExec.lastPathComponent == "FinderPlus",
           POSIXFileHelpers.existsNoFollow(at: mainExec) {
            return mainExec
        }
        return nil
    }
}
