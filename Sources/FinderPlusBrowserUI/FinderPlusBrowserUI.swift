import AppKit
import Combine
import Foundation
import SwiftUI
import FinderPlusCore

@MainActor
private final class BrowserPaneLocalUIState: ObservableObject {
    @Published var isFilterBarExplicitlyOpen: Bool = false
    @Published var filterFocusGeneration: Int = 0

    func presentAndFocusFilterBar() {
        isFilterBarExplicitlyOpen = true
        filterFocusGeneration &+= 1
    }
}

/// Primary 120Hz virtualized file browser pane view (owned by `ui-browser` worker).
/// Preserves the exact public contract (`FileBrowserPaneView(configuration:services:callbacks:)`) for `FinderPlusChrome`.
public struct FileBrowserPaneView: View {
    public let configuration: BrowserPaneConfiguration
    public let services: FinderPlusServices
    public let callbacks: BrowserPaneCallbacks

    @StateObject private var localState = BrowserPaneLocalUIState()

    public init(
        configuration: BrowserPaneConfiguration,
        services: FinderPlusServices = .mock(),
        callbacks: BrowserPaneCallbacks = .noop
    ) {
        self.configuration = configuration
        self.services = services
        self.callbacks = callbacks
    }

    private var isFilterBarVisible: Bool {
        localState.isFilterBarExplicitlyOpen || !configuration.inlineFilterText.isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            if isFilterBarVisible {
                InlineFilterBarView(
                    query: configuration.inlineFilterText,
                    matchCount: configuration.items.count,
                    theme: configuration.theme,
                    focusGeneration: localState.filterFocusGeneration,
                    onActivatePane: callbacks.onActivatePane,
                    onQueryChange: { nextText in
                        callbacks.onInlineFilterChange(nextText)
                    },
                    onDismiss: {
                        localState.isFilterBarExplicitlyOpen = false
                        if !configuration.inlineFilterText.isEmpty {
                            callbacks.onInlineFilterChange("")
                        }
                    }
                )
                .frame(height: 26)
            }

            ZStack {
                browserEngineContent

                if configuration.items.isEmpty {
                    emptyOverlayView
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(
            (configuration.isActivePane
                ? configuration.theme.surfacePaneActive
                : configuration.theme.surfacePaneInactive
            ).swiftUIColor
        )
        .onChange(of: configuration.directoryURL) { _, _ in
            if configuration.inlineFilterText.isEmpty {
                localState.isFilterBarExplicitlyOpen = false
            }
        }
    }

    @ViewBuilder
    private var browserEngineContent: some View {
        switch configuration.viewMode {
        case .details:
            DetailsTableBrowserView(
                configuration: configuration,
                services: services,
                callbacks: callbacks,
                onActivateFilter: { _ in
                    localState.presentAndFocusFilterBar()
                }
            )

        case .grid:
            GridCollectionBrowserView(
                configuration: configuration,
                services: services,
                callbacks: callbacks,
                onActivateFilter: { _ in
                    localState.presentAndFocusFilterBar()
                }
            )

        case .columns:
            MillerColumnsBrowserView(
                configuration: configuration,
                services: services,
                callbacks: callbacks,
                onActivateFilter: { _ in
                    localState.presentAndFocusFilterBar()
                }
            )
        }
    }

    private var emptyOverlayView: some View {
        VStack(spacing: 6) {
            if configuration.isLoading {
                ProgressView()
                    .controlSize(.small)
                Text("Scanning directory…")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(configuration.theme.textTertiary.swiftUIColor)
            } else if !configuration.inlineFilterText.isEmpty {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(configuration.theme.textTertiary.swiftUIColor)
                Text("No items matching “\(configuration.inlineFilterText)”")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(configuration.theme.textSecondary.swiftUIColor)
                Text("Press Esc to clear inline filter")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(configuration.theme.textTertiary.swiftUIColor)
            } else {
                Image(systemName: "folder")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(configuration.theme.textTertiary.swiftUIColor)
                Text("Folder is Empty")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(configuration.theme.textSecondary.swiftUIColor)
                Text("Right-click to create a New Folder or New File, or drop files here")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(configuration.theme.textTertiary.swiftUIColor)
            }
        }
        .padding(16)
    }
}

// MARK: - Sleek `26pt` Inline Filter Bar (`/` or Instant Type-Ahead Filter)

private struct InlineFilterBarView: View {
    let query: String
    let matchCount: Int
    let theme: ThemePalette
    let focusGeneration: Int
    let onActivatePane: @MainActor () -> Void
    let onQueryChange: @MainActor (String) -> Void
    let onDismiss: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)

                InlineFilterTextFieldRepresentable(
                    text: query,
                    theme: theme,
                    focusGeneration: focusGeneration,
                    onActivatePane: onActivatePane,
                    onTextChange: onQueryChange,
                    onEscape: onDismiss
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Text("\(matchCount) \(matchCount == 1 ? "match" : "matches")")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(theme.textSecondary.swiftUIColor)

                Button {
                    onDismiss()
                } label: {
                    HStack(spacing: 3) {
                        Text("Esc")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(theme.surfacePaneInactive.swiftUIColor)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(theme.borderSubtle.swiftUIColor, lineWidth: 0.75)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("Clear Inline Filter (Esc)")
            }
            .padding(.horizontal, 10)
            .frame(height: 25)
            .background(theme.surfaceElevated.swiftUIColor)

            Rectangle()
                .fill(theme.borderStrong.swiftUIColor)
                .frame(height: 1)
        }
        .frame(height: 26)
    }
}

private struct InlineFilterTextFieldRepresentable: NSViewRepresentable {
    let text: String
    let theme: ThemePalette
    let focusGeneration: Int
    let onActivatePane: @MainActor () -> Void
    let onTextChange: @MainActor (String) -> Void
    let onEscape: @MainActor () -> Void

    @MainActor
    final class FilterField: NSTextField {
        var onMouseDownActivate: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            onMouseDownActivate?()
            super.mouseDown(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var lastFocusGeneration: Int = -1
        var isProgrammaticUpdate = false
        var onTextChange: (@MainActor (String) -> Void)?
        var onEscape: (@MainActor () -> Void)?

        func controlTextDidChange(_ obj: Notification) {
            guard !isProgrammaticUpdate, let field = obj.object as? NSTextField else { return }
            onTextChange?(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                onEscape?()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.moveDown(_:)) {
                // Return focus to the browser table/grid/column below so arrow keys & Return act immediately!
                control.window?.makeFirstResponder(control.nextKeyView)
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> FilterField {
        let field = FilterField(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.placeholderString = "Filter current folder…"
        field.font = NSFont.systemFont(ofSize: 12.0, weight: .regular)
        field.textColor = theme.textPrimary.nsColor
        field.stringValue = text
        field.delegate = context.coordinator
        field.onMouseDownActivate = onActivatePane

        context.coordinator.onTextChange = onTextChange
        context.coordinator.onEscape = onEscape
        return field
    }

    func updateNSView(_ field: FilterField, context: Context) {
        context.coordinator.onTextChange = onTextChange
        context.coordinator.onEscape = onEscape
        field.onMouseDownActivate = onActivatePane
        field.textColor = theme.textPrimary.nsColor

        if field.stringValue != text {
            context.coordinator.isProgrammaticUpdate = true
            field.stringValue = text
            context.coordinator.isProgrammaticUpdate = false
            if let editor = field.currentEditor(), field.window?.firstResponder === editor {
                let endPos = (text as NSString).length
                editor.selectedRange = NSRange(location: endPos, length: 0)
            }
        }

        if context.coordinator.lastFocusGeneration != focusGeneration {
            context.coordinator.lastFocusGeneration = focusGeneration
            DispatchQueue.main.async { [weak field] in
                guard let field, let win = field.window else { return }
                win.makeFirstResponder(field)
                if let editor = field.currentEditor() {
                    let endPos = (field.stringValue as NSString).length
                    editor.selectedRange = NSRange(location: endPos, length: 0)
                }
            }
        }
    }
}
