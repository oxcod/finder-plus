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
    case launchGUI(initialURLs: [URL], initialLayout: PaneLayout?, windowSize: CGSize?)
}

enum FinderPlusCLI {
    static let versionString = "FinderPlus 1.0.0 (com.finderplus.app)"

    static let helpText = """
    FinderPlus (fp) — 120Hz ProMotion Native macOS File Manager

    USAGE:
      fp                           Open current working directory (or saved session)
      fp [paths...]                Open folder(s) or reveal file(s) in FinderPlus
      fp -d <dirA> <dirB>          Open <dirA> and <dirB> side-by-side in Dual Horizontal mode
      fp --window-size <WxH>       Set initial main window size (default: 1280x800)
      fp --activate-default        Set FinderPlus as default macOS file manager & exit 0
      fp --restore-finder          Atomically restore Apple Finder as default & exit 0
      fp --version, -v             Print version information
      fp --help, -h                Show this help message
    """

    static func evaluateProcessArguments(_ rawArgs: [String] = CommandLine.arguments) -> CLILaunchAction {
        let executableName = rawArgs.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "FinderPlus"
        let args = Array(rawArgs.dropFirst())

        if args.contains("--help") || args.contains("-h") {
            print(helpText)
            return .exitImmediately(0)
        }

        if args.contains("--version") || args.contains("-v") {
            print(versionString)
            return .exitImmediately(0)
        }

        if args.contains("--restore-finder") {
            let code = runHeadlessSystemAction(restoreFinder: true)
            return .exitImmediately(code)
        }

        if args.contains("--activate-default") {
            let code = runHeadlessSystemAction(restoreFinder: false)
            return .exitImmediately(code)
        }

        let pwdPath = FileManager.default.currentDirectoryPath
        let pwdURL = URL(fileURLWithPath: pwdPath, isDirectory: true).standardizedFileURL

        // Extract optional `--window-size <WxH>` or `--window-size=<WxH>`
        var parsedWindowSize: CGSize?
        var filteredArgs: [String] = []
        var i = 0
        while i < args.count {
            let tok = args[i]
            if tok == "--window-size" {
                if i + 1 < args.count {
                    parsedWindowSize = parseWindowSize(args[i + 1])
                    i += 2
                    continue
                }
                i += 1
                continue
            } else if tok.hasPrefix("--window-size=") {
                let spec = String(tok.dropFirst("--window-size=".count))
                parsedWindowSize = parseWindowSize(spec)
                i += 1
                continue
            }
            filteredArgs.append(tok)
            i += 1
        }

        // Check `-d <dirA> <dirB>` / `--dual <dirA> <dirB>`
        if let dualIdx = filteredArgs.firstIndex(where: { $0 == "-d" || $0 == "--dual" }) {
            let remaining = Array(filteredArgs.dropFirst(dualIdx + 1)).filter { !isSystemLaunchFlag($0) }
            if remaining.count >= 2,
               let urlA = PathUtilities.resolveAddressInput(remaining[0], relativeTo: pwdURL),
               let urlB = PathUtilities.resolveAddressInput(remaining[1], relativeTo: pwdURL) {
                return .launchGUI(
                    initialURLs: [urlA, urlB],
                    initialLayout: .dualHorizontal,
                    windowSize: parsedWindowSize
                )
            }
        }

        // Parse positional `[paths...]` ignoring macOS LaunchServices / AppKit system flags
        var userPaths: [URL] = []
        var idx = 0
        while idx < filteredArgs.count {
            let token = filteredArgs[idx]
            if token.hasPrefix("-NS") || token.hasPrefix("-Apple") {
                if idx + 1 < filteredArgs.count && !filteredArgs[idx + 1].hasPrefix("-") {
                    idx += 2
                } else {
                    idx += 1
                }
                continue
            }
            if isSystemLaunchFlag(token) {
                idx += 1
                continue
            }
            if let resolved = PathUtilities.resolveAddressInput(token, relativeTo: pwdURL) {
                userPaths.append(resolved)
            }
            idx += 1
        }

        if !userPaths.isEmpty {
            let layout: PaneLayout? = userPaths.count >= 4
                ? .quad
                : (userPaths.count >= 2 ? .dualHorizontal : nil)
            return .launchGUI(
                initialURLs: userPaths,
                initialLayout: layout,
                windowSize: parsedWindowSize
            )
        }

        // When invoked via `fp` with no paths in a shell directory, open `$PWD`
        if executableName == "fp" && pwdPath != "/" {
            return .launchGUI(initialURLs: [pwdURL], initialLayout: nil, windowSize: parsedWindowSize)
        }

        return .launchGUI(initialURLs: [], initialLayout: nil, windowSize: parsedWindowSize)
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

    private static func isSystemLaunchFlag(_ arg: String) -> Bool {
        arg.hasPrefix("-psn_") || arg == "-d" || arg == "--dual"
    }

    private static func runHeadlessSystemAction(restoreFinder: Bool) -> Int32 {
        final class ExitCodeBox: @unchecked Sendable {
            var code: Int32 = 0
        }
        let box = ExitCodeBox()
        let semaphore = DispatchSemaphore(value: 0)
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
                box.code = 0
            } catch {
                fputs("FinderPlus error: \(error.localizedDescription)\n", stderr)
                box.code = 1
            }
            semaphore.signal()
        }

        semaphore.wait()
        return box.code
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
        case .launchGUI(let initialURLs, let initialLayout, let customSize):
            self.initialWindowSize = customSize.map { NSSize(width: $0.width, height: $0.height) }
                ?? Self.defaultWindowSize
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
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 900, height: 600)
        window.collectionBehavior = [.fullScreenPrimary, .managed]

        window.toolbar = NSToolbar(identifier: NSToolbar.Identifier("FinderPlusUnifiedToolbar"))
        window.toolbarStyle = .unifiedCompact

        let hostingView = NSHostingView(rootView: FinderPlusRootView(viewModel: workspace))
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: targetSize)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.setContentSize(targetSize)
        window.center()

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
