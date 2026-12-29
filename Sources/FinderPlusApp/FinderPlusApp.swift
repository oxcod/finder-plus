import SwiftUI
import AppKit
import FinderPlusCore
import FinderPlusChrome

/// Executable entry target `FinderPlus` (owned by `ui-shell` worker).
/// `FinderPlusAppController` directly manages the deterministic `1280x800` main `NSWindow`
/// (`NSHostingView(rootView: FinderPlusRootView)`) so cold-launch `'aevt'/'odoc'` and `'misc'/'mvis'`
/// AppleEvents ALWAYS create and foreground the main window even when macOS omits `'aevt'/'oapp'`.
@main
struct FinderPlusMainApp: App {
    @NSApplicationDelegateAdaptor(FinderPlusAppDelegate.self) private var appDelegate
    private let controller: FinderPlusAppController

    init() {
        self.controller = FinderPlusAppController.shared
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            FinderPlusCommands(viewModel: controller.workspace)
        }
    }
}
