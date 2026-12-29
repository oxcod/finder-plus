import Foundation
import AppKit
import FinderPlusCore

/// Auto-discovers installed Terminals, Code Editors, IDEs, and Archivers and launches targets in 1 click.
public struct ExternalAppLauncher: ExternalAppLauncherProtocol, Sendable {
    private static let appleFinderAppURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)

    public init() {}

    // MARK: - Detection (`KnownExternalAppCatalog` + Dynamic `/Applications` & `~/Applications` Scan)

    public func detectInstalledApps() async -> [DetectedExternalApp] {
        var discovered = KnownExternalAppCatalog.probeCurrentHost()
        var knownBundleIDs = Set(discovered.compactMap(\.bundleIdentifier))
        var knownBundlePaths = Set(discovered.compactMap { $0.appBundleURL?.standardizedFileURL.path })

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let scanRoots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Setapp", isDirectory: true),
            home.appendingPathComponent("Applications", isDirectory: true)
        ]

        for root in scanRoots {
            guard let urls = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for appURL in urls where appURL.pathExtension.lowercased() == "app" {
                let cleanURL = appURL.standardizedFileURL
                if knownBundlePaths.contains(cleanURL.path) { continue }
                guard let bundle = Bundle(url: cleanURL),
                      let info = bundle.infoDictionary else {
                    continue
                }
                let bundleID = bundle.bundleIdentifier
                if let bundleID, knownBundleIDs.contains(bundleID) { continue }

                let displayName = (info["CFBundleDisplayName"] as? String)
                    ?? (info["CFBundleName"] as? String)
                    ?? cleanURL.deletingPathExtension().lastPathComponent

                guard let category = Self.classifyDynamicApp(
                    name: displayName,
                    bundleID: bundleID,
                    appCategoryType: info["LSApplicationCategoryType"] as? String
                ) else {
                    continue
                }

                let appID = bundleID ?? "app.\(cleanURL.deletingPathExtension().lastPathComponent.lowercased())"
                discovered.append(DetectedExternalApp(
                    id: appID,
                    name: displayName,
                    bundleIdentifier: bundleID,
                    appBundleURL: cleanURL,
                    cliExecutableURL: nil,
                    category: category,
                    openDirectoryArguments: ["{path}"],
                    openFileArguments: ["{path}"],
                    priorityRank: 200
                ))
                knownBundlePaths.insert(cleanURL.path)
                if let bundleID {
                    knownBundleIDs.insert(bundleID)
                }
            }
        }

        return discovered.sorted { lhs, rhs in
            if lhs.priorityRank != rhs.priorityRank {
                return lhs.priorityRank < rhs.priorityRank
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - Open in Terminal (Ghostty Default, Kaku, iTerm, Warp, Apple Terminal)

    public func openInTerminal(directoryURL: URL, preferredAppID: String?) async throws {
        let resolvedDir = try resolveDirectoryTarget(from: directoryURL)
        let apps = await detectInstalledApps()
        let terminals = apps.filter { $0.category == .terminal }

        guard let terminal = Self.selectApp(from: terminals, preferredAppID: preferredAppID) else {
            throw FinderPlusError.externalAppNotFound(preferredAppID ?? "Terminal")
        }

        try await launchTerminal(terminal, at: resolvedDir, commandToExecute: nil)
    }

    // MARK: - Open in Code Editor (Antigravity Default, Zed, VS Code, Trae, Neovim in Terminal, `.app`)

    public func openInEditor(targetURL: URL, line: Int?, preferredAppID: String?) async throws {
        let target = targetURL.standardizedFileURL
        guard POSIXFileHelpers.existsNoFollow(at: target) else {
            throw FinderPlusError.itemNotFound(target)
        }
        let targetStat = POSIXFileHelpers.lstatInfo(at: target)
        let isDirectory = (targetStat?.isDirectory ?? false) && !(targetStat?.isSymlink ?? false)

        let apps = await detectInstalledApps()
        let editors = apps.filter { $0.category == .editor || $0.category == .ide }

        guard let editor = Self.selectApp(from: editors, preferredAppID: preferredAppID) else {
            throw FinderPlusError.externalAppNotFound(preferredAppID ?? "Editor")
        }

        // 1. CLI-only Editor (e.g. Neovim): launch inside preferred detected Terminal!
        if editor.id == "cli.neovim" || (editor.appBundleURL == nil && editor.cliExecutableURL != nil) {
            guard let cliURL = editor.cliExecutableURL else {
                throw FinderPlusError.externalAppNotFound(editor.name)
            }
            let workingDir = isDirectory ? target : target.deletingLastPathComponent()
            var commandArgs = [cliURL.path]
            if let line, line > 0, !isDirectory {
                commandArgs.append("+\(line)")
            }
            commandArgs.append("--")
            commandArgs.append(target.path)

            let terminals = apps.filter { $0.category == .terminal }
            guard let terminal = terminals.first else {
                throw FinderPlusError.externalAppNotFound("Terminal for \(editor.name)")
            }
            try await launchTerminal(terminal, at: workingDir, commandToExecute: commandArgs)
            return
        }

        // 2. CLI-capable Editors supporting exact `:line` navigation (`agy`, `zed`, `code -g`, `trae -g`, `cursor -g`, `xed`).
        if let cliURL = editor.cliExecutableURL {
            if let line, line > 0, !isDirectory {
                let args = Self.buildEditorCLIArguments(for: editor, targetPath: target.path, line: line)
                do {
                    try ProcessRunner.spawnDetached(
                        executableURL: cliURL,
                        arguments: args,
                        currentDirectoryURL: target.deletingLastPathComponent()
                    )
                    return
                } catch {
                    // Fall through to NSWorkspace bundle launch if CLI spawn fails.
                }
            } else if editor.id == "com.google.antigravity" {
                do {
                    try ProcessRunner.spawnDetached(
                        executableURL: cliURL,
                        arguments: ["--", target.path],
                        currentDirectoryURL: isDirectory ? target : target.deletingLastPathComponent()
                    )
                    return
                } catch {
                    // Fall through to NSWorkspace bundle launch.
                }
            }
        }

        // 3. Native `.app` bundle launch via `NSWorkspace`.
        guard let bundleURL = editor.appBundleURL else {
            throw FinderPlusError.externalAppNotFound(editor.name)
        }
        try await openURLs([target], withApplicationAt: bundleURL)
    }

    // MARK: - Default & Explicit App Launch

    public func openWithDefaultApp(urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        let standardized = urls.map(\.standardizedFileURL)
        for url in standardized {
            guard POSIXFileHelpers.existsNoFollow(at: url) else {
                throw FinderPlusError.itemNotFound(url)
            }
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            for url in standardized {
                _ = try await NSWorkspace.shared.open(url, configuration: config)
            }
        } catch {
            throw FinderPlusError.externalLaunchFailed(error.localizedDescription)
        }
    }

    public func open(urls: [URL], withApp app: DetectedExternalApp) async throws {
        guard !urls.isEmpty else { return }
        let standardized = urls.map(\.standardizedFileURL)
        for url in standardized {
            guard POSIXFileHelpers.existsNoFollow(at: url) else {
                throw FinderPlusError.itemNotFound(url)
            }
        }

        if app.category == .terminal {
            for url in standardized {
                let dir = try resolveDirectoryTarget(from: url)
                try await launchTerminal(app, at: dir, commandToExecute: nil)
            }
            return
        }

        if app.appBundleURL == nil {
            for url in standardized {
                try await openInEditor(targetURL: url, line: nil, preferredAppID: app.id)
            }
            return
        }

        guard let bundleURL = app.appBundleURL else {
            throw FinderPlusError.externalAppNotFound(app.name)
        }
        try await openURLs(standardized, withApplicationAt: bundleURL)
    }

    // MARK: - Reveal Explicitly in Apple Finder (`/System/Library/CoreServices/Finder.app`)

    public func revealInAppleFinder(urls: [URL]) async {
        let targets = urls.map(\.standardizedFileURL).filter { POSIXFileHelpers.existsNoFollow(at: $0) }
        guard !targets.isEmpty else { return }

        let finderRunning = !NSRunningApplication.runningApplications(
            withBundleIdentifier: FinderReplacementStatus.appleFinderBundleIdentifier
        ).isEmpty

        if !finderRunning {
            let launchConfig = NSWorkspace.OpenConfiguration()
            launchConfig.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: Self.appleFinderAppURL, configuration: launchConfig)
        }

        let sentViaAppleEvent = Self.sendRevealAppleEventToAppleFinder(urls: targets)
        if !sentViaAppleEvent {
            let parentDirs = Array(Set(targets.map { $0.deletingLastPathComponent() }))
            _ = try? await openURLs(parentDirs, withApplicationAt: Self.appleFinderAppURL)
        }
    }

    // MARK: - Private Helpers

    private func resolveDirectoryTarget(from url: URL) throws -> URL {
        let clean = url.standardizedFileURL
        guard let stat = POSIXFileHelpers.lstatInfo(at: clean) else {
            throw FinderPlusError.itemNotFound(clean)
        }
        if stat.isDirectory {
            return clean
        }
        return clean.deletingLastPathComponent()
    }

    private func launchTerminal(
        _ terminal: DetectedExternalApp,
        at directoryURL: URL,
        commandToExecute: [String]?
    ) async throws {
        if let commandToExecute, !commandToExecute.isEmpty {
            switch terminal.id {
            case "com.mitchellh.ghostty":
                if let bundleURL = terminal.appBundleURL {
                    var args = ["-na", bundleURL.path, "--args", "--working-directory=\(directoryURL.path)", "-e"]
                    args.append(contentsOf: commandToExecute)
                    let out = try await ProcessRunner.run(
                        executableURL: URL(fileURLWithPath: "/usr/bin/open"),
                        arguments: args
                    )
                    guard out.terminationStatus == 0 else {
                        throw FinderPlusError.externalLaunchFailed(
                            out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "Failed to launch Ghostty (exit \(out.terminationStatus))"
                                : out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    return
                } else if let cli = terminal.cliExecutableURL {
                    do {
                        try ProcessRunner.spawnDetached(
                            executableURL: cli,
                            arguments: ["--working-directory=\(directoryURL.path)", "-e"] + commandToExecute,
                            currentDirectoryURL: directoryURL
                        )
                        return
                    } catch {
                        throw FinderPlusError.externalLaunchFailed(error.localizedDescription)
                    }
                }

            case "fun.tw93.kaku":
                if let cli = terminal.cliExecutableURL {
                    do {
                        try ProcessRunner.spawnDetached(
                            executableURL: cli,
                            arguments: ["start", "--cwd", directoryURL.path, "--"] + commandToExecute,
                            currentDirectoryURL: directoryURL
                        )
                        return
                    } catch {
                        throw FinderPlusError.externalLaunchFailed(error.localizedDescription)
                    }
                }

            default:
                break
            }

            // Parameterized `on run argv` AppleScript (ZERO string interpolation into AppleScript source!):
            let shellCmd = Self.buildSafeShellExecCommand(directoryPath: directoryURL.path, commandArgs: commandToExecute)
            let appleScript = """
            on run argv
                set cmd to item 1 of argv
                tell application "Terminal"
                    do script cmd
                    activate
                end tell
            end run
            """
            let out = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
                arguments: ["-e", appleScript, "--", shellCmd]
            )
            guard out.terminationStatus == 0 else {
                throw FinderPlusError.externalLaunchFailed(
                    out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "Failed to open Terminal via AppleScript (exit \(out.terminationStatus))"
                        : out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            return
        }

        if let bundleURL = terminal.appBundleURL {
            try await openURLs([directoryURL], withApplicationAt: bundleURL)
            return
        }

        if let cliURL = terminal.cliExecutableURL {
            let args = terminal.openDirectoryArguments.map {
                $0.replacingOccurrences(of: "{path}", with: directoryURL.path)
            }
            do {
                try ProcessRunner.spawnDetached(
                    executableURL: cliURL,
                    arguments: args,
                    currentDirectoryURL: directoryURL
                )
                return
            } catch {
                throw FinderPlusError.externalLaunchFailed(error.localizedDescription)
            }
        }

        throw FinderPlusError.externalAppNotFound(terminal.name)
    }

    static func buildSafeShellExecCommand(directoryPath: String, commandArgs: [String]) -> String {
        (["cd", "--", shellSingleQuote(directoryPath), "&&", "exec"] + commandArgs.map(shellSingleQuote))
            .joined(separator: " ")
    }

    private func openURLs(_ urls: [URL], withApplicationAt appBundleURL: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await NSWorkspace.shared.open(urls, withApplicationAt: appBundleURL, configuration: config)
        } catch {
            throw FinderPlusError.externalLaunchFailed(error.localizedDescription)
        }
    }

    private static func selectApp(
        from candidates: [DetectedExternalApp],
        preferredAppID: String?
    ) -> DetectedExternalApp? {
        if let preferredAppID, !preferredAppID.isEmpty {
            if let exact = candidates.first(where: {
                $0.id == preferredAppID
                    || $0.bundleIdentifier == preferredAppID
                    || $0.name.caseInsensitiveCompare(preferredAppID) == .orderedSame
            }) {
                return exact
            }
            return nil
        }
        return candidates.first
    }

    static func buildEditorCLIArguments(
        for editor: DetectedExternalApp,
        targetPath: String,
        line: Int
    ) -> [String] {
        switch editor.id {
        case "com.google.antigravity", "com.microsoft.VSCode", "com.trae.app", "com.todesktop.230313mzl4w4u92":
            return ["-g", "\(targetPath):\(line)"]
        case "dev.zed.Zed":
            return ["\(targetPath):\(line)"]
        default:
            return editor.openFileArguments.map {
                $0.replacingOccurrences(of: "{path}", with: targetPath)
                  .replacingOccurrences(of: "{line}", with: String(line))
            }
        }
    }

    private static func sendRevealAppleEventToAppleFinder(urls: [URL]) -> Bool {
        let miscClass: AEEventClass = 0x6D69_7363 // 'misc'
        let mvisID: AEEventID = 0x6D76_6973       // 'mvis' (Show / Reveal)
        let actvID: AEEventID = 0x6163_7476       // 'actv' (Activate)

        let targetDesc = NSAppleEventDescriptor(
            bundleIdentifier: FinderReplacementStatus.appleFinderBundleIdentifier
        )

        let revealEvent = NSAppleEventDescriptor.appleEvent(
            withEventClass: miscClass,
            eventID: mvisID,
            targetDescriptor: targetDesc,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )

        let urlList = NSAppleEventDescriptor.list()
        for (idx, url) in urls.enumerated() {
            let itemDesc = NSAppleEventDescriptor(fileURL: url)
            urlList.insert(itemDesc, at: idx + 1)
        }
        revealEvent.setParam(urlList, forKeyword: AEKeyword(keyDirectObject))

        guard let aePtr = revealEvent.aeDesc else { return false }
        let sendStatus = AESendMessage(aePtr, nil, AESendMode(kAENoReply), kAEDefaultTimeout)

        let activateEvent = NSAppleEventDescriptor.appleEvent(
            withEventClass: miscClass,
            eventID: actvID,
            targetDescriptor: targetDesc,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        if let actPtr = activateEvent.aeDesc {
            _ = AESendMessage(actPtr, nil, AESendMode(kAENoReply), kAEDefaultTimeout)
        }

        return sendStatus == noErr
    }

    private static func classifyDynamicApp(
        name: String,
        bundleID: String?,
        appCategoryType: String?
    ) -> ExternalAppCategory? {
        let lowerName = name.lowercased()
        let lowerID = (bundleID ?? "").lowercased()

        let terminalKeywords = ["alacritty", "wezterm", "kitty", "tabby", "hyper", "rio", "termius", "cmux"]
        if terminalKeywords.contains(where: { lowerName.contains($0) || lowerID.contains($0) }) {
            return .terminal
        }

        let editorKeywords = [
            "sublime", "bbedit", "coteditor", "nova", "textmate", "windsurf",
            "fleet", "macvim", "vimr", "emacs", "obsidian", "logseq"
        ]
        if editorKeywords.contains(where: { lowerName.contains($0) || lowerID.contains($0) }) {
            return .editor
        }

        if appCategoryType == "public.app-category.developer-tools" {
            if lowerName.contains("studio") || lowerName.contains("idea") || lowerName.contains("charm") || lowerName.contains("goland") || lowerName.contains("rubymine") || lowerName.contains("rider") {
                return .ide
            }
        }
        return nil
    }

    static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
