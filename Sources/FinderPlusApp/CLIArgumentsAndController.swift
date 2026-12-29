import Foundation
import AppKit
import SwiftUI
import FinderPlusCore
import FinderPlusEngine
import FinderPlusOps
import FinderPlusChrome

// MARK: - CLI Argument Parsing & Headless Execution (`fp`)

enum CLILaunchAction: Sendable {
    case exitImmediately(Int32)
    case launchGUI(
        initialURLs: [URL],
        initialLayout: PaneLayout?,
        windowSize: CGSize?,
        initialSearchQuery: String?,
        openExcludedSettings: Bool
    )
}

enum FinderPlusCLI {
    static let versionString = "FinderPlus 1.0.0 (com.finderplus.app)"

    static let helpText = """
    FinderPlus (fp) — 120Hz ProMotion Native macOS File Manager

    USAGE:
      fp                           Open current working directory (or saved session)
      fp [paths...]                Open folder(s) or reveal file(s) in FinderPlus
      fp -d <dirA> <dirB>          Open <dirA> and <dirB> side-by-side in Dual Horizontal mode
      fp --search <query>          Open Everything Search (⌘F) immediately with <query>
      fp --settings-excluded       Open Settings directly on Excluded Scan Directories
      fp --window-size <WxH>       Set initial main window size (default: 1280x800)
      fp --activate-default        Set FinderPlus as default macOS file manager & exit 0
      fp --restore-finder          Atomically restore Apple Finder as default & exit 0
      fp --version, -v             Print version information
      fp --help, -h                Show this help message
    """

    /// Parses CLI arguments sequentially in a single pass, strictly honoring `--` POSIX option termination
    /// (so `fp -- --restore-finder` treats `--restore-finder` as a path rather than an option!).
    static func evaluateProcessArguments(_ rawArgs: [String] = CommandLine.arguments) -> CLILaunchAction {
        let executableName = rawArgs.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "FinderPlus"
        let args = Array(rawArgs.dropFirst())
        let pwdPath = FileManager.default.currentDirectoryPath
        let pwdURL = URL(fileURLWithPath: pwdPath, isDirectory: true).standardizedFileURL

        var optionsTerminated = false
        var dualModeRequested = false
        var parsedWindowSize: CGSize?
        var parsedSearchQuery: String?
        var openExcludedSettings = false
        var userPaths: [URL] = []

        var idx = 0
        while idx < args.count {
            let token = args[idx]

            if !optionsTerminated {
                if token == "--" {
                    optionsTerminated = true
                    idx += 1
                    continue
                }
                if token == "--help" || token == "-h" {
                    print(helpText)
                    return .exitImmediately(0)
                }
                if token == "--version" || token == "-v" {
                    print(versionString)
                    return .exitImmediately(0)
                }
                if token == "--restore-finder" {
                    let code = runHeadlessSystemAction(restoreFinder: true)
                    return .exitImmediately(code)
                }
                if token == "--activate-default" {
                    let code = runHeadlessSystemAction(restoreFinder: false)
                    return .exitImmediately(code)
                }
                if token == "-d" || token == "--dual" {
                    dualModeRequested = true
                    idx += 1
                    continue
                }
                if token == "--search" {
                    if idx + 1 < args.count {
                        parsedSearchQuery = args[idx + 1]
                        idx += 2
                    } else {
                        parsedSearchQuery = ""
                        idx += 1
                    }
                    continue
                }
                if token.hasPrefix("--search=") {
                    parsedSearchQuery = String(token.dropFirst("--search=".count))
                    idx += 1
                    continue
                }
                if token == "--settings-excluded" {
                    openExcludedSettings = true
                    idx += 1
                    continue
                }
                if token == "--window-size" {
                    if idx + 1 < args.count {
                        parsedWindowSize = parseWindowSize(args[idx + 1])
                        idx += 2
                    } else {
                        idx += 1
                    }
                    continue
                }
                if token.hasPrefix("--window-size=") {
                    let spec = String(token.dropFirst("--window-size=".count))
                    parsedWindowSize = parseWindowSize(spec)
                    idx += 1
                    continue
                }
                if token.hasPrefix("-psn_") {
                    idx += 1
                    continue
                }
                if token.hasPrefix("-NS") || token.hasPrefix("-Apple") {
                    if idx + 1 < args.count && !args[idx + 1].hasPrefix("-") {
                        idx += 2
                    } else {
                        idx += 1
                    }
                    continue
                }
            }

            if let resolved = PathUtilities.resolveAddressInput(token, relativeTo: pwdURL) {
                userPaths.append(resolved)
            }
            idx += 1
        }

        if dualModeRequested && userPaths.count >= 2 {
            return .launchGUI(
                initialURLs: Array(userPaths.prefix(2)),
                initialLayout: .dualHorizontal,
                windowSize: parsedWindowSize,
                initialSearchQuery: parsedSearchQuery,
                openExcludedSettings: openExcludedSettings
            )
        }

        if !userPaths.isEmpty {
            let layout: PaneLayout? = userPaths.count >= 4
                ? .quad
                : (userPaths.count >= 2 ? .dualHorizontal : nil)
            return .launchGUI(
                initialURLs: userPaths,
                initialLayout: layout,
                windowSize: parsedWindowSize,
                initialSearchQuery: parsedSearchQuery,
                openExcludedSettings: openExcludedSettings
            )
        }

        if executableName == "fp" && pwdPath != "/" {
            return .launchGUI(
                initialURLs: [pwdURL],
                initialLayout: nil,
                windowSize: parsedWindowSize,
                initialSearchQuery: parsedSearchQuery,
                openExcludedSettings: openExcludedSettings
            )
        }

        return .launchGUI(
            initialURLs: [],
            initialLayout: nil,
            windowSize: parsedWindowSize,
            initialSearchQuery: parsedSearchQuery,
            openExcludedSettings: openExcludedSettings
        )
    }

    private static func parseWindowSize(_ raw: String) -> CGSize? {
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2,
              let w = Double(parts[0]),
              let h = Double(parts[1]),
              w >= 600,
              h >= 400 else {
            return nil
        }
        return CGSize(width: max(900, w), height: max(600, h))
    }

    /// Runs headless system integration (`--activate-default` / `--restore-finder`) while pumping
    /// `RunLoop.main` so main-queue / `@MainActor` LaunchServices callbacks never deadlock.
    private static func runHeadlessSystemAction(restoreFinder: Bool) -> Int32 {
        final class CompletionState: @unchecked Sendable {
            private let lock = NSLock()
            private var _finished = false
            private var _code: Int32 = 0

            var isFinished: Bool {
                lock.lock()
                defer { lock.unlock() }
                return _finished
            }

            var code: Int32 {
                lock.lock()
                defer { lock.unlock() }
                return _code
            }

            func complete(code: Int32) {
                lock.lock()
                _code = code
                _finished = true
                lock.unlock()
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        let state = CompletionState()
        let ops = FinderPlusOpsFactory.makeServices()

        Task.detached {
            do {
                if restoreFinder {
                    let status = try await ops.systemIntegration.restoreAppleFinder()
                    print("Restored Apple Finder as default file manager (handler: \(status.currentFolderHandlerBundleID ?? "com.apple.finder")).")
                } else {
                    let status = try await ops.systemIntegration.activateAsDefaultFileManager()
                    print("Activated FinderPlus as default file manager (NSFileViewer: \(status.currentNSFileViewer ?? "com.finderplus.app")).")
                }
                state.complete(code: 0)
            } catch {
                fputs("FinderPlus error: \(error.localizedDescription)\n", stderr)
                state.complete(code: 1)
            }
        }

        while !state.isFinished {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        return state.code
    }
}

// MARK: - Shared App Controller Owning Deterministic `1280x800` Main `NSWindow` & AppleEvents/CLI Routing

@MainActor
final class FinderPlusAppController {
    static let shared = FinderPlusAppController()
    static let defaultWindowSize = NSSize(width: 1280, height: 800)

    let services: FinderPlusServices
    let workspace: WorkspaceViewModel
    let initialWindowSize: NSSize
    private let initialSearchQuery: String?
    private let openExcludedSettingsOnLaunch: Bool
    private var didApplyInitialCLIOverlays = false
    private var mainWindow: NSWindow?

    private init() {
        let liveServices = FinderPlusServices(
            engine: FinderPlusEngineFactory.makeServices(),
            ops: FinderPlusOpsFactory.makeServices()
        )
        self.services = liveServices

        let launchAction = FinderPlusCLI.evaluateProcessArguments()
        switch launchAction {
        case .exitImmediately(let exitCode):
            Darwin.exit(exitCode)
        case .launchGUI(let initialURLs, let initialLayout, let customSize, let searchQuery, let openExcludedSettings):
            self.initialWindowSize = customSize.map { NSSize(width: $0.width, height: $0.height) }
                ?? Self.defaultWindowSize
            self.initialSearchQuery = searchQuery
            self.openExcludedSettingsOnLaunch = openExcludedSettings
            self.workspace = WorkspaceViewModel(
                services: liveServices,
                initialURLs: initialURLs,
                initialLayout: initialLayout
            )
        }
    }

    @discardableResult
    func ensureMainWindow() -> NSWindow {
        if let existing = mainWindow {
            return existing
        }

        let targetSize = initialWindowSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: targetSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "FinderPlus"
        window.toolbar = nil
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 900, height: 600)
        window.collectionBehavior = [.fullScreenPrimary, .managed]

        let hostingView = NSHostingView(rootView: FinderPlusRootView(viewModel: workspace))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        hostingView.frame = NSRect(origin: .zero, size: targetSize)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.setContentSize(targetSize)
        window.center()
        UnifiedWindowChromeLayout.alignTrafficLights(in: window)

        mainWindow = window
        return window
    }

    func handleIncomingURLs(_ urls: [URL], forceReveal: Bool) {
        workspace.startIfNeeded()
        if !urls.isEmpty {
            workspace.openOrRevealExternalURLs(urls, forceReveal: forceReveal)
        }
        bringMainWindowToFront()
    }

    func bringMainWindowToFront() {
        guard let app = NSApp else { return }
        app.setActivationPolicy(.regular)
        workspace.startIfNeeded()
        workspace.applyAppearanceToApplication()

        let window = ensureMainWindow()
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        activateApplicationIgnoringOtherApps(app)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        UnifiedWindowChromeLayout.alignTrafficLights(in: window)
        applyInitialCLIOverlaysIfNeeded()
    }

    private func applyInitialCLIOverlaysIfNeeded() {
        guard !didApplyInitialCLIOverlays else { return }
        didApplyInitialCLIOverlays = true

        if let query = initialSearchQuery {
            workspace.presentCommandPalette(tab: .search)
            workspace.commandPaletteQuery = query
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                workspace.triggerLiveSearch()
            }
        }

        if openExcludedSettingsOnLaunch {
            workspace.selectedSettingsSection = .excludedDirectories
            workspace.refreshFinderReplacementStatus()
            DispatchQueue.main.async { [workspace] in
                workspace.selectedSettingsSection = .excludedDirectories
                workspace.isSettingsPresented = true
            }
        }
    }

    func toggleGlobalSummon() {
        guard let app = NSApp else { return }
        if app.isActive,
           let window = mainWindow,
           window.isVisible,
           !window.isMiniaturized,
           window.isKeyWindow {
            app.hide(nil)
        } else {
            bringMainWindowToFront()
        }
    }

    /// Foregrounds FinderPlus reliably on Stage Manager & cold AppleEvent (`'odoc'`/`'mvis'`) launches
    /// without emitting macOS 14+ deprecation warnings.
    private func activateApplicationIgnoringOtherApps(_ app: NSApplication) {
        let sel = NSSelectorFromString("activateIgnoringOtherApps:")
        if app.responds(to: sel) {
            typealias ActivateIMP = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
            let imp = app.method(for: sel)
            let fn = unsafeBitCast(imp, to: ActivateIMP.self)
            fn(app, sel, ObjCBool(true))
        } else {
            app.activate()
        }
    }
}
