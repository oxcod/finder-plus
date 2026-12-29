import SwiftUI
import AppKit
import QuickLookUI
import FinderPlusCore

/// Primary 120Hz file browser pane view (owned by `ui-browser` worker).
/// Keep this public initializer signature intact so `FinderPlusChrome` (`ui-shell` worker) compiles seamlessly in parallel.
public struct FileBrowserPaneView: View {
    public let configuration: BrowserPaneConfiguration
    public let services: FinderPlusServices
    public let callbacks: BrowserPaneCallbacks

    public init(
        configuration: BrowserPaneConfiguration,
        services: FinderPlusServices = .mock(),
        callbacks: BrowserPaneCallbacks = .noop
    ) {
        self.configuration = configuration
        self.services = services
        self.callbacks = callbacks
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(configuration.directoryURL.path)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(configuration.theme.textSecondary.swiftUIColor)
            List(configuration.items) { item in
                HStack {
                    Image(systemName: item.isDirectory ? "folder.fill" : "doc")
                    Text(item.name)
                    Spacer()
                    Text(ByteSizeFormatter.format(item.size))
                        .monospacedDigit()
                }
                .opacity(item.isCutPending ? configuration.theme.cutPendingAlpha : 1.0)
            }
        }
        .background(
            (configuration.isActivePane
                ? configuration.theme.surfacePaneActive
                : configuration.theme.surfacePaneInactive
            ).swiftUIColor
        )
    }
}

/// Docked right-hand Quick Look & Metadata Inspector pane (owned by `ui-browser` worker).
public struct QuickLookInspectorView: View {
    public let selectedItems: [FileItem]
    public let folderSizeState: FolderSizeState?
    public let theme: ThemePalette
    public let services: FinderPlusServices

    public init(
        selectedItems: [FileItem],
        folderSizeState: FolderSizeState? = nil,
        theme: ThemePalette = ThemeTokens.dark,
        services: FinderPlusServices = .mock()
    ) {
        self.selectedItems = selectedItems
        self.folderSizeState = folderSizeState
        self.theme = theme
        self.services = services
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let first = selectedItems.first {
                Text(first.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Text(ByteSizeFormatter.format(first.size))
                    .monospacedDigit()
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
            } else {
                Text("No Selection")
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
            }
            Spacer()
        }
        .padding(12)
        .frame(minWidth: ThemeTokens.minInspectorWidth)
    }
}

/// Shared floating Spacebar `QLPreviewPanel` bridge (owned by `ui-browser` worker).
@MainActor
public final class QuickLookPanelBridge: NSObject {
    public static let shared = QuickLookPanelBridge()

    private override init() {
        super.init()
    }

    public func togglePanel(for urls: [URL]) {
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    public func updateSelection(_ urls: [URL]) {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.reloadData()
        }
    }
}
