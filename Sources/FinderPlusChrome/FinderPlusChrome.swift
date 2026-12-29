import SwiftUI
import FinderPlusCore
import FinderPlusBrowserUI

/// Root multi-pane workspace shell (owned by `ui-shell` worker).
public struct FinderPlusRootView: View {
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
    }

    public var body: some View {
        FileBrowserPaneView(
            configuration: BrowserPaneConfiguration(
                directoryURL: initialURLs.first ?? FileManager.default.homeDirectoryForCurrentUser,
                items: FileItem.previewSamples
            ),
            services: services
        )
        .frame(minWidth: 900, minHeight: 600)
    }
}
