import SwiftUI
import AppKit
import FinderPlusCore
import FinderPlusEngine
import FinderPlusOps
import FinderPlusBrowserUI
import FinderPlusChrome

/// Executable entry target `FinderPlus` (owned by `ui-shell` worker).
@main
struct FinderPlusMainApp: App {
    private let services = FinderPlusServices(
        engine: FinderPlusEngineFactory.makeServices(),
        ops: FinderPlusOpsFactory.makeServices()
    )

    var body: some Scene {
        WindowGroup("FinderPlus") {
            FinderPlusRootView(services: services)
        }
    }
}
