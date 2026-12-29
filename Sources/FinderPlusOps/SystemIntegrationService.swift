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
    private static let lsregisterExecutableURL = URL(
        fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    )

    public init() {}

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
            guard out.terminationStatus == 0 else {
                throw FinderPlusError.systemIntegrationFailed("Failed to write -g NSFileViewer: \(out.stderrString)")
            }
        } else {
            if await readGlobalNSFileViewer() != nil {
                let out = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/defaults"),
                    arguments: ["delete", "-g", "NSFileViewer"]
                )
                if out.terminationStatus != 0 {
                    if await readGlobalNSFileViewer() != nil {
                        throw FinderPlusError.systemIntegrationFailed("Failed to delete -g NSFileViewer: \(out.stderrString)")
                    }
                }
            }
        }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
    }

    public func readDefaultFolderHandlerBundleID() async -> String? {
        if let plistBundleID = Self.readLSHandlersFolderBundleID() {
            return plistBundleID
        }
        if let appURL = NSWorkspace.shared.urlForApplication(toOpen: .folder),
           let bundleID = Bundle(url: appURL)?.bundleIdentifier {
            return bundleID
        }
        return FinderReplacementStatus.appleFinderBundleIdentifier
    }

    public func writeDefaultFolderHandler(bundleID: String, appBundleURL: URL?) async throws {
        let resolvedBundleURL: URL?
        if bundleID.caseInsensitiveCompare(FinderReplacementStatus.appleFinderBundleIdentifier) == .orderedSame {
            resolvedBundleURL = Self.appleFinderBundleURL
        } else if bundleID.caseInsensitiveCompare(FinderReplacementStatus.finderPlusBundleIdentifier) == .orderedSame {
            resolvedBundleURL = appBundleURL ?? Self.locateInstalledFinderPlusBundle()
        } else {
            // Arbitrary third-party folder handler (e.g. from pre-activation backup): resolve by its own bundle ID,
            // NEVER falling back to `locateInstalledFinderPlusBundle()`!
            resolvedBundleURL = appBundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        }

        // 1. Require target `.app` bundle to exist on disk.
        guard let resolvedBundleURL, FileManager.default.fileExists(atPath: resolvedBundleURL.path) else {
            throw FinderPlusError.systemIntegrationFailed("Target bundle for \(bundleID) not found")
        }

        // 2. Register bundle in LaunchServices and invoke `NSWorkspace.setDefaultApplication` best-effort
        // (macOS throws NSCocoaErrorDomain on `UTType.folder` from CLI/user-space even when LSHandlers succeeds).
        if FileManager.default.isExecutableFile(atPath: Self.lsregisterExecutableURL.path) {
            _ = try? await ProcessRunner.run(
                executableURL: Self.lsregisterExecutableURL,
                arguments: ["-f", resolvedBundleURL.path]
            )
        }
        try? await NSWorkspace.shared.setDefaultApplication(at: resolvedBundleURL, toOpen: .folder)

        // 3. Atomically synchronize `com.apple.launchservices.secure.plist` `LSHandlers` entry for `public.folder`
        // and verify readback matches `bundleID`!
        try Self.updateLSHandlersPlist(bundleID: bundleID)
        guard let verifiedBundleID = Self.readLSHandlersFolderBundleID(),
              verifiedBundleID.caseInsensitiveCompare(bundleID) == .orderedSame else {
            throw FinderPlusError.systemIntegrationFailed(
                "LaunchServices public.folder handler verification failed for \(bundleID)"
            )
        }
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
            guard out.terminationStatus == 0 else {
                throw FinderPlusError.systemIntegrationFailed("Failed to update com.apple.finder \(key): \(out.stderrString)")
            }
        } else {
            if await readFinderBool(key: key) != nil {
                let out = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/defaults"),
                    arguments: ["delete", "com.apple.finder", key]
                )
                if out.terminationStatus != 0 {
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

    private static var launchServicesPlistURL: URL {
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

    private static func readLSHandlersFolderBundleID() -> String? {
        let plistURL = launchServicesPlistURL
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
        let plistURL = customPlistURL ?? launchServicesPlistURL
        let fm = FileManager.default
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var root: [String: Any] = [:]
        if fm.fileExists(atPath: plistURL.path) {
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

        var handlers = (root["LSHandlers"] as? [[String: Any]]) ?? []
        // Only manage `public.folder`; leave any separate `public.directory` handler intact!
        handlers.removeAll { entry in
            guard let contentType = entry["LSHandlerContentType"] as? String else { return false }
            return contentType == "public.folder"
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
        try binaryPlist.write(to: plistURL, options: .atomic)
    }
}

// MARK: - SystemIntegrationService

/// SIP-safe user-space Apple Finder replacement (`NSFileViewer`, `public.folder` handler, `fp` CLI)
/// with guaranteed pre-activation backup snapshotting, third-party `fp` binary protection, and 100% atomic rollback.
public actor SystemIntegrationService: SystemIntegrationServiceProtocol {
    public static let cliLauncherMarker = "# FinderPlus CLI Launcher"

    private let backupFileURL: URL
    private let cliDirectories: [URL]
    private let hasCustomCLIDirectories: Bool
    private let defaultExecutableURL: URL?
    private let backend: any SystemIntegrationBackendProtocol

    public init(
        backupFileURL: URL = FinderPlusPaths.systemIntegrationBackupFileURL,
        cliDirectories: [URL]? = nil,
        defaultExecutableURL: URL? = nil,
        backend: any SystemIntegrationBackendProtocol = LiveSystemIntegrationBackend()
    ) {
        self.backupFileURL = backupFileURL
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

    public func currentStatus() async -> FinderReplacementStatus {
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
        // 1. Capture pre-activation snapshot ONCE (never overwrite an existing backup snapshot!).
        try await snapshotPreActivationStateIfNeeded()

        // 2. Set global `-g NSFileViewer` to `com.finderplus.app`.
        try await backend.writeGlobalNSFileViewer(FinderReplacementStatus.finderPlusBundleIdentifier)

        // 3. Register `com.finderplus.app` as default `public.folder` role handler.
        let appBundle = LiveSystemIntegrationBackend.locateInstalledFinderPlusBundle()
        try await backend.writeDefaultFolderHandler(
            bundleID: FinderReplacementStatus.finderPlusBundleIdentifier,
            appBundleURL: appBundle
        )

        // 4. Install `fp` CLI launcher into `~/.local/bin/fp` (and `/opt/homebrew/bin/fp` if writable & safe).
        if installCLI, let execURL = resolveExecutableForCLI(appBundleURL: appBundle) {
            _ = try? await installCLILauncher(executableURL: execURL)
        }

        // 5. Apply opt-in `com.apple.finder` QuitMenuItem & CreateDesktop switches.
        let prevDesktop = await backend.readFinderBool(key: "CreateDesktop")
        try await backend.writeFinderBool(key: "QuitMenuItem", value: allowQuitFinder)
        let desiredCreateDesktop = !hideFinderDesktop
        if hideFinderDesktop || prevDesktop == false {
            try await backend.writeFinderBool(key: "CreateDesktop", value: desiredCreateDesktop)
            if prevDesktop != desiredCreateDesktop {
                await backend.relaunchAppleFinderIfNeeded(shouldActivate: false)
            }
        }

        return await currentStatus()
    }

    public func restoreAppleFinder() async throws -> FinderReplacementStatus {
        let backup = try loadExistingBackupIfPresent()

        // 1. Restore or delete `-g NSFileViewer` (never restoring back to `com.finderplus.app`).
        let restoredViewer: String? = if let prev = backup?.previousNSFileViewer,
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

        // 4. Delete backup file ONLY after all restore steps above succeeded without throwing!
        if FileManager.default.fileExists(atPath: backupFileURL.path) {
            try FileManager.default.removeItem(at: backupFileURL)
        }

        if previousDesktopBeforeRestore == false && backup?.previousFinderCreateDesktop != false {
            await backend.relaunchAppleFinderIfNeeded(shouldActivate: false)
        }

        return await currentStatus()
    }

    public func installCLILauncher(executableURL: URL) async throws -> [URL] {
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
            if POSIXFileHelpers.existsNoFollow(at: launcherURL) {
                // Protect unrelated third-party `fp` binaries (e.g. Free Pascal `fp`)!
                guard Self.isManagedFinderPlusCLILauncher(at: launcherURL) else {
                    if skippedForeignBinaryURL == nil {
                        skippedForeignBinaryURL = launcherURL
                    }
                    continue
                }
                _ = Darwin.unlink(launcherURL.path)
            }

            let scriptText = Self.generateCLILauncherScript(targetExecutablePath: targetExec.path)
            let tempLauncherURL = cleanDir.appendingPathComponent(".fp-launcher-\(UUID().uuidString)")
            do {
                try Data(scriptText.utf8).write(to: tempLauncherURL)
                if Darwin.chmod(tempLauncherURL.path, mode_t(0o755)) != 0 {
                    let err = errno
                    _ = Darwin.unlink(tempLauncherURL.path)
                    throw FinderPlusError.ioFailure("chmod 0755 failed: \(String(cString: strerror(err)))")
                }
                if Darwin.rename(tempLauncherURL.path, launcherURL.path) != 0 {
                    let err = errno
                    _ = Darwin.unlink(tempLauncherURL.path)
                    throw FinderPlusError.ioFailure("rename failed: \(String(cString: strerror(err)))")
                }
                installedLinks.append(launcherURL)
            } catch {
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
            let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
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
    /// - Parses arguments sequentially honoring `--` end-of-options (so `fp -- --restore-finder` treats
    ///   `--restore-finder` as a literal file/folder path rather than executing a system rollback!).
    /// - GUI invocations inside `<AppBundle>.app/Contents/MacOS/FinderPlus` resolve positional paths against `$PWD`
    ///   and `exec /usr/bin/open -a "$APP_BUNDLE" "${RESOLVED_PATHS[@]}"`.
    nonisolated public static func generateCLILauncherScript(targetExecutablePath: String) -> String {
        let singleQuotedExec = "'" + targetExecutablePath.replacingOccurrences(of: "'", with: "'\\''") + "'"

        return """
        #!/bin/bash
        \(cliLauncherMarker) (managed by com.finderplus.app)
        set -euo pipefail

        TARGET_EXEC=\(singleQuotedExec)

        for arg in "$@"; do
          if [[ "$arg" == "--" ]]; then
            break
          fi
          case "$arg" in
            -h|--help|-v|--version|--activate-default|--restore-finder)
              exec "$TARGET_EXEC" "$@"
              ;;
          esac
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
            --window-size)
              EXTRA_ARGS+=("$1")
              if [[ $# -gt 1 ]]; then
                EXTRA_ARGS+=("$2")
                shift 2
              else
                shift
              fi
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

    // MARK: - Backup Snapshot Helpers

    private func snapshotPreActivationStateIfNeeded() async throws {
        if FileManager.default.fileExists(atPath: backupFileURL.path) {
            return
        }

        let currentViewer = await backend.readGlobalNSFileViewer()
        let currentHandler = await backend.readDefaultFolderHandlerBundleID()
        let currentDesktop = await backend.readFinderBool(key: "CreateDesktop")
        let currentQuit = await backend.readFinderBool(key: "QuitMenuItem")

        let backup = SystemIntegrationBackup(
            capturedAt: Date(),
            previousNSFileViewer: currentViewer,
            previousFolderHandlerBundleID: currentHandler,
            previousFinderCreateDesktop: currentDesktop,
            previousFinderQuitMenuItem: currentQuit
        )

        try FileManager.default.createDirectory(
            at: backupFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(backup)
        try data.write(to: backupFileURL, options: .atomic)
    }

    private func loadExistingBackupIfPresent() throws -> SystemIntegrationBackup? {
        guard FileManager.default.fileExists(atPath: backupFileURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: backupFileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SystemIntegrationBackup.self, from: data)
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
