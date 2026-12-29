import SwiftUI
import AppKit
import FinderPlusCore
import FinderPlusBrowserUI

/// CommandLineTools Swift 6.4 (`MacOSX27.0.sdk`) shadows `@propertyWrapper SwiftUI.State`
/// with `macro State()` (`SwiftUIMacros`, absent in CLT-only environments without Xcode.app).
/// Wrapping `SwiftUI.State<Value>` inside a `DynamicProperty` `@propertyWrapper` preserves
/// 100% native `SwiftUI.State` graph storage and `$binding` projection with zero macro plugin needed.
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private var storage: SwiftUI.State<Value>

    init(wrappedValue: Value) {
        self.storage = SwiftUI.State<Value>(wrappedValue: wrappedValue)
    }

    init(initialValue: Value) {
        self.storage = SwiftUI.State<Value>(initialValue: initialValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> {
        storage.projectedValue
    }
}

/// Root multi-pane workspace shell (owned by `ui-shell` worker).
/// Preserves the locked `init(services:initialURLs:initialLayout:)` entry point AND supports
/// injecting a shared `WorkspaceViewModel` from `FinderPlusApp` for AppleEvents, CLI & Menu bar wiring.
public struct FinderPlusRootView: View {
    private let externalViewModel: WorkspaceViewModel?
    @ViewState private var internalViewModel: WorkspaceViewModel?
    @ViewState private var usesInlineTrafficLights: Bool = false

    public let services: FinderPlusServices
    public let initialURLs: [URL]
    public let initialLayout: PaneLayout?

    public init(
        services: FinderPlusServices,
        initialURLs: [URL] = [],
        initialLayout: PaneLayout? = nil
    ) {
        self.services = services
        self.initialURLs = initialURLs
        self.initialLayout = initialLayout
        self.externalViewModel = nil
        self._internalViewModel = ViewState(
            initialValue: WorkspaceViewModel(
                services: services,
                initialURLs: initialURLs,
                initialLayout: initialLayout
            )
        )
    }

    public init(viewModel: WorkspaceViewModel) {
        self.services = viewModel.services
        self.initialURLs = []
        self.initialLayout = viewModel.layout
        self.externalViewModel = viewModel
        self._internalViewModel = ViewState(initialValue: nil)
    }

    private var activeViewModel: WorkspaceViewModel {
        externalViewModel ?? internalViewModel!
    }

    public var body: some View {
        let vm = activeViewModel
        let theme = vm.theme

        ZStack {
            VStack(spacing: 0) {
                // 1. Precision `38pt` Unified Toolbar
                FinderPlusToolbarView(
                    viewModel: vm,
                    leadingTrafficLightInset: usesInlineTrafficLights ? 74 : 0
                )

                // 2. Main Workspace Body: Sidebar | Multi-Pane Grid | Right QuickLook Inspector
                HStack(spacing: 0) {
                    if vm.settings.showNavigationSidebar {
                        FinderPlusSidebarView(viewModel: vm)
                            .frame(width: vm.sidebarWidth)

                        chromeResizeHandle(theme: theme)
                            .gesture(
                                DragGesture(minimumDistance: 1)
                                    .onChanged { value in
                                        let next = vm.sidebarWidth + value.translation.width
                                        vm.sidebarWidth = min(
                                            ThemeTokens.maxSidebarWidth,
                                            max(ThemeTokens.minSidebarWidth, next)
                                        )
                                    }
                            )
                    }

                    MultiPaneWorkspaceView(viewModel: vm)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if vm.settings.showInspectorSidebar {
                        chromeResizeHandle(theme: theme)
                            .gesture(
                                DragGesture(minimumDistance: 1)
                                    .onChanged { value in
                                        let next = vm.inspectorWidth - value.translation.width
                                        vm.inspectorWidth = min(
                                            ThemeTokens.maxInspectorWidth,
                                            max(ThemeTokens.minInspectorWidth, next)
                                        )
                                    }
                            )

                        QuickLookInspectorView(
                            selectedItems: vm.selectedItemsInActivePane,
                            folderSizeState: vm.selectedFolderSizeStateForInspector,
                            theme: theme,
                            services: vm.services
                        )
                        .frame(width: vm.inspectorWidth)
                        .background(theme.surfacePaneInactive.swiftUIColor)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(theme.borderSubtle.swiftUIColor)
                                .frame(width: 1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 3. Docked Bottom Stash Shelf (`36pt`, `Shift+Cmd+S`)
                if vm.settings.showStashShelf {
                    StashShelfBarView(viewModel: vm)
                }

                // 4. `24pt` Tabular-Nums Precision Status Bar
                FinderPlusStatusBarView(viewModel: vm)
            }
            .background(theme.surfaceWindowBg.swiftUIColor)

            // Floating Non-Blocking Operation Progress HUD & Undo Toast
            VStack(alignment: .trailing, spacing: 8) {
                Spacer()
                if let progress = vm.activeProgress {
                    OperationProgressHUDView(progress: progress, theme: theme)
                }
                if let undoRecord = vm.undoToastRecord {
                    UndoToastOverlayView(record: undoRecord, viewModel: vm)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.trailing, 14)
            .padding(.bottom, vm.settings.showStashShelf ? 72 : 36)
            .allowsHitTesting(vm.activeProgress != nil || vm.undoToastRecord != nil)

            // `0ms` Unified `Cmd+K` Command Palette & `Cmd+F` Everything Search Overlay
            if vm.isCommandPalettePresented {
                CommandAndSearchPaletteView(viewModel: vm)
                    .zIndex(100)
            }
        }
        .background(
            WindowChromeAndShortcutBridge(
                viewModel: vm,
                usesInlineTrafficLights: $usesInlineTrafficLights
            )
        )
        .frame(minWidth: 900, minHeight: 600)
        .preferredColorScheme(colorSchemeForAppearance(vm.settings.appearanceMode))
        .onAppear {
            vm.startIfNeeded()
        }
        // Power Modals & Sheets
        .sheet(
            item: Binding(
                get: { vm.activeConflict },
                set: { if $0 == nil && vm.activeConflict != nil {
                    vm.resolveActiveConflict(resolution: .skip, applyToAll: false)
                } }
            )
        ) { conflict in
            ConflictResolutionSheetView(conflict: conflict, viewModel: vm)
        }
        .sheet(
            item: Binding(
                get: { vm.batchRenameRequest },
                set: { vm.batchRenameRequest = $0 }
            )
        ) { req in
            BatchRenameSheetView(request: req, viewModel: vm)
        }
        .sheet(
            item: Binding(
                get: { vm.newItemRequest },
                set: { vm.newItemRequest = $0 }
            )
        ) { req in
            NewItemTemplateSheetView(request: req, viewModel: vm)
        }
        .sheet(
            item: Binding(
                get: { vm.fileInfoRequest },
                set: { vm.fileInfoRequest = $0 }
            )
        ) { req in
            FileInfoSheetView(request: req, viewModel: vm)
        }
        .sheet(
            item: Binding(
                get: { vm.permanentDeleteRequest },
                set: { vm.permanentDeleteRequest = $0 }
            )
        ) { req in
            PermanentDeleteSheetView(request: req, viewModel: vm)
        }
        .sheet(
            isPresented: Binding(
                get: { vm.isSettingsPresented },
                set: { vm.isSettingsPresented = $0 }
            )
        ) {
            SettingsSheetView(viewModel: vm)
        }
        .sheet(
            isPresented: Binding(
                get: { vm.isSaveWorkspacePresented },
                set: { vm.isSaveWorkspacePresented = $0 }
            )
        ) {
            SaveWorkspaceSheetView(viewModel: vm)
        }
    }

    @ViewBuilder
    private func chromeResizeHandle(theme: ThemePalette) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 4)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
    }

    private func colorSchemeForAppearance(_ mode: AppAppearanceMode) -> ColorScheme? {
        switch mode {
        case .dark: .dark
        case .light: .light
        case .system: nil
        }
    }
}

// MARK: - AppKit Window Chrome & Non-Menu Key Equivalent Bridge (`Tab` Pane Switch, `Ctrl+Tab`, `Esc`)

struct WindowChromeAndShortcutBridge: NSViewRepresentable {
    let viewModel: WorkspaceViewModel
    @Binding var usesInlineTrafficLights: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView()
        let binding = $usesInlineTrafficLights
        view.onWindowAttached = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window) { inlineTraffic in
                if binding.wrappedValue != inlineTraffic {
                    binding.wrappedValue = inlineTraffic
                }
            }
        }
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        context.coordinator.viewModel = viewModel
    }

    final class BridgeNSView: NSView {
        var onWindowAttached: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowAttached?(window)
        }
    }

    @MainActor
    final class Coordinator {
        var viewModel: WorkspaceViewModel
        private weak var observedWindow: NSWindow?
        private nonisolated(unsafe) var keyMonitor: Any?
        private nonisolated(unsafe) var fsObserver: NSObjectProtocol?
        private nonisolated(unsafe) var exitFsObserver: NSObjectProtocol?

        init(viewModel: WorkspaceViewModel) {
            self.viewModel = viewModel
            installKeyMonitor()
        }

        deinit {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
            if let fsObserver {
                NotificationCenter.default.removeObserver(fsObserver)
            }
            if let exitFsObserver {
                NotificationCenter.default.removeObserver(exitFsObserver)
            }
        }

        func attach(to window: NSWindow?, updateTrafficLights: @escaping @MainActor @Sendable (Bool) -> Void) {
            observedWindow = window
            guard let window else {
                updateTrafficLights(false)
                return
            }
            configureUnifiedWindow(window)
            let computeInline: @MainActor @Sendable () -> Bool = { [weak window] in
                guard let window else { return false }
                return window.styleMask.contains(.fullSizeContentView)
                    && !window.styleMask.contains(.fullScreen)
            }
            updateTrafficLights(computeInline())

            if let fsObserver { NotificationCenter.default.removeObserver(fsObserver) }
            if let exitFsObserver { NotificationCenter.default.removeObserver(exitFsObserver) }

            fsObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    updateTrafficLights(false)
                }
            }
            exitFsObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    updateTrafficLights(computeInline())
                }
            }
        }

        private func configureUnifiedWindow(_ window: NSWindow) {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = false
            if window.toolbar == nil {
                window.toolbar = NSToolbar(identifier: NSToolbar.Identifier("FinderPlusUnifiedToolbar"))
            }
            window.toolbarStyle = .unifiedCompact
        }

        private func installKeyMonitor() {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleKeyDown(event)
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard let keyWindow = NSApp?.keyWindow,
                  observedWindow == nil || keyWindow === observedWindow else {
                return event
            }

            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // 1. Escape closes Command Palette in `0ms` if open
            if event.keyCode == 53 { // Escape
                if viewModel.isCommandPalettePresented {
                    viewModel.dismissCommandPalette()
                    return nil
                }
                if !(keyWindow.firstResponder is NSText) {
                    if !viewModel.currentTab.inlineFilterText.isEmpty || viewModel.isEditingInlineFilter {
                        viewModel.setInlineFilter("")
                        viewModel.isEditingInlineFilter = false
                        return nil
                    }
                    if viewModel.clipboardOperation?.isCut == true {
                        viewModel.cancelCut()
                        return nil
                    }
                }
                return event
            }

            // Do not intercept keys while a modal sheet or palette is active
            if viewModel.isModalOrPalettePresented || keyWindow.attachedSheet != nil {
                return event
            }

            // 2. `Ctrl+Tab` cycles tabs in active pane
            if event.keyCode == 48 && flags == .control {
                viewModel.selectNextTabInActivePane()
                return nil
            }

            // 3. Bare `Tab` cycles active pane in `0ms` when no text field is being edited
            if event.keyCode == 48 && flags.isEmpty && !(keyWindow.firstResponder is NSText) {
                if viewModel.layout.paneCount > 1 {
                    viewModel.focusNextPane()
                    return nil
                }
            }

            return event
        }
    }
}
