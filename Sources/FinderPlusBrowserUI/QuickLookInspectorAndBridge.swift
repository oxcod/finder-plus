import AppKit
import Combine
import Foundation
@preconcurrency import QuickLookUI
import SwiftUI
import FinderPlusCore

// MARK: - Shared Floating Spacebar `QLPreviewPanel` Bridge

/// `@MainActor` controller managing macOS's floating `QLPreviewPanel.shared()` at 120Hz as arrow keys move.
@MainActor
public final class QuickLookPanelBridge: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public static let shared = QuickLookPanelBridge()

    private var previewURLs: [NSURL] = []

    private override init() {
        super.init()
    }

    // Primary signatures from frozen `FinderPlusBrowserUI.swift` contract
    public func togglePanel(for urls: [URL]) {
        toggle(urls: urls)
    }

    public func updateSelection(_ urls: [URL]) {
        update(urls: urls)
    }

    // Ergonomic aliases (`toggle(urls:)`, `update(urls:)`)
    public func toggle(urls: [URL]) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
            return
        }
        guard !urls.isEmpty else { return }
        previewURLs = urls.map { $0.standardizedFileURL as NSURL }
        panel.dataSource = self
        panel.delegate = self
        panel.makeKeyAndOrderFront(nil)
        panel.reloadData()
        if !previewURLs.isEmpty {
            panel.currentPreviewItemIndex = 0
        }
    }

    public func update(urls: [URL]) {
        previewURLs = urls.map { $0.standardizedFileURL as NSURL }
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared(),
              panel.isVisible else {
            return
        }
        if panel.dataSource !== self {
            panel.dataSource = self
            panel.delegate = self
        }
        panel.reloadData()
        if !previewURLs.isEmpty {
            panel.currentPreviewItemIndex = 0
        }
    }

    func attach(to panel: QLPreviewPanel?) {
        guard let panel else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    func detach(from panel: QLPreviewPanel?) {
        guard let panel else { return }
        if panel.dataSource === self {
            panel.dataSource = nil
        }
        if panel.delegate === self {
            panel.delegate = nil
        }
    }

    // MARK: - QLPreviewPanelDataSource

    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            previewURLs.count
        }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            guard index >= 0 && index < previewURLs.count else { return nil }
            return previewURLs[index]
        }
    }
}

// MARK: - Leak-Safe `QLPreviewView` Wrapper (`NSViewRepresentable`)

struct EmbeddedQuickLookPreviewView: NSViewRepresentable {
    let url: URL
    let theme: ThemePalette

    final class Coordinator {
        var currentURL: URL?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 180))
        host.wantsLayer = true
        host.layer?.cornerRadius = 8.0
        host.layer?.masksToBounds = true
        host.layer?.backgroundColor = theme.surfaceElevated.nsColor.cgColor
        host.layer?.borderWidth = 1.0
        host.layer?.borderColor = theme.borderSubtle.nsColor.cgColor

        if let qlView = QLPreviewView(frame: host.bounds, style: .compact) {
            qlView.translatesAutoresizingMaskIntoConstraints = false
            qlView.autostarts = true
            qlView.shouldCloseWithWindow = false
            let standardized = url.standardizedFileURL
            qlView.previewItem = standardized as NSURL
            context.coordinator.currentURL = standardized

            host.addSubview(qlView)
            NSLayoutConstraint.activate([
                qlView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                qlView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                qlView.topAnchor.constraint(equalTo: host.topAnchor),
                qlView.bottomAnchor.constraint(equalTo: host.bottomAnchor)
            ])
        }
        return host
    }

    func updateNSView(_ host: NSView, context: Context) {
        host.layer?.backgroundColor = theme.surfaceElevated.nsColor.cgColor
        host.layer?.borderColor = theme.borderSubtle.nsColor.cgColor

        let standardized = url.standardizedFileURL
        guard context.coordinator.currentURL != standardized else { return }
        context.coordinator.currentURL = standardized

        if let qlView = host.subviews.compactMap({ $0 as? QLPreviewView }).first {
            qlView.previewItem = standardized as NSURL
        }
    }

    static func dismantleNSView(_ host: NSView, coordinator: Coordinator) {
        coordinator.currentURL = nil
        for sub in host.subviews {
            if let qlView = sub as? QLPreviewView {
                qlView.previewItem = nil
                qlView.close()
            }
        }
    }
}

// MARK: - Docked Right-Hand QuickLook & High-Density Metadata Inspector

@MainActor
private final class QuickLookInspectorLocalState: ObservableObject {
    @Published var computedChecksum: ChecksumResult?
    @Published var isComputingChecksum: Bool = false
    @Published var checksumCopiedToast: Bool = false
    @Published var checksumError: String?
    @Published var optimisticTagsOverride: (urls: [URL], tags: [FinderTag])?
    @Published var fallbackFolderInfo: (url: URL, info: FolderSizeInfo)?
}

public struct QuickLookInspectorView: View {
    public let selectedItems: [FileItem]
    public let folderSizeState: FolderSizeState?
    public let theme: ThemePalette
    public let services: FinderPlusServices

    @StateObject private var inspectorState = QuickLookInspectorLocalState()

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
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                if selectedItems.isEmpty {
                    emptyInspectorState
                } else if selectedItems.count == 1, let single = selectedItems.first {
                    singleItemInspector(for: single)
                } else {
                    multiItemAggregateInspector
                }
            }
            .padding(12)
        }
        .frame(
            minWidth: ThemeTokens.minInspectorWidth,
            idealWidth: ThemeTokens.defaultInspectorWidth,
            maxWidth: ThemeTokens.maxInspectorWidth,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .background(theme.surfacePaneInactive.swiftUIColor)
        .onChange(of: selectedItems.map(\.url)) { _, newURLs in
            if inspectorState.computedChecksum?.url != newURLs.first {
                inspectorState.computedChecksum = nil
                inspectorState.checksumError = nil
                inspectorState.checksumCopiedToast = false
                inspectorState.isComputingChecksum = false
            }
            if inspectorState.optimisticTagsOverride?.urls != newURLs {
                inspectorState.optimisticTagsOverride = nil
            }
        }
        .task(id: singleDirectoryURLForSizing) {
            guard let dirURL = singleDirectoryURLForSizing, folderSizeState == nil else {
                return
            }
            if let info = try? await services.folderSizes.calculateFolderSize(at: dirURL, forceRefresh: false) {
                inspectorState.fallbackFolderInfo = (dirURL, info)
            }
        }
    }

    private var singleDirectoryURLForSizing: URL? {
        guard selectedItems.count == 1,
              let first = selectedItems.first,
              first.isDirectory && !first.isPackage else {
            return nil
        }
        return first.url
    }

    // MARK: - Empty State

    private var emptyInspectorState: some View {
        VStack(spacing: 8) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .padding(.top, 36)

            Text("No Selection")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.textSecondary.swiftUIColor)

            Text("Select a file or folder to inspect live Quick Look preview, permissions, tags, and SHA-256.")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Single Item Inspector

    @ViewBuilder
    private func singleItemInspector(for item: FileItem) -> some View {
        // 1. Live `QLPreviewView` card
        EmbeddedQuickLookPreviewView(url: item.url, theme: theme)
            .frame(height: 176)

        // 2. Title, Kind & Git Badge
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    .lineLimit(2)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if let gitSpec = BrowserGitBadgeStyle.spec(for: item.gitStatus, theme: theme) {
                    Text(gitSpec.text)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(nsColor: gitSpec.foreground))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color(nsColor: gitSpec.background))
                        )
                }
            }

            Text(item.kindDescription)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.textSecondary.swiftUIColor)
        }

        inspectorDivider

        // 3. High-Density Tabular Metadata Table
        VStack(alignment: .leading, spacing: 7) {
            sectionHeader("METADATA")

            if item.isDirectory && !item.isPackage {
                folderMetadataRows(for: item)
            } else {
                metadataRow(
                    label: "Logical Size",
                    value: "\(ByteSizeFormatter.format(item.logicalSize)) (\(formattedExactBytes(item.logicalSize)))"
                )
                metadataRow(
                    label: "Allocated",
                    value: ByteSizeFormatter.format(item.allocatedSize)
                )
            }

            metadataRow(
                label: "Modified",
                value: TabularDateFormatter.inspectorString(for: item.modificationDate)
            )
            metadataRow(
                label: "Created",
                value: TabularDateFormatter.inspectorString(for: item.creationDate)
            )
            metadataRow(
                label: "Permissions",
                value: "\(item.permissions.symbolicString(isDirectory: item.isDirectory, isSymlink: item.isSymlink)) · 0\(item.permissions.octalString)",
                monospaced: true
            )
            metadataRow(
                label: "UTI",
                value: item.contentTypeIdentifier,
                monospaced: true
            )
        }

        inspectorDivider

        // 4. Interactive Finder Color Tag Pills
        interactiveTagsSection(for: [item])

        // 5. 1-Click SHA-256 Compute & Copy
        if !item.isDirectory {
            inspectorDivider
            sha256Section(for: item)
        }
    }

    @ViewBuilder
    private func folderMetadataRows(for item: FileItem) -> some View {
        let resolvedState: FolderSizeState = {
            if let folderSizeState {
                return folderSizeState
            }
            if let fallbackFolderInfo = inspectorState.fallbackFolderInfo, fallbackFolderInfo.url == item.url {
                return .ready(from: fallbackFolderInfo.info)
            }
            return .uncalculated
        }()

        switch resolvedState {
        case .ready(let logical, let allocated, let fileCount, let dirCount, _):
            metadataRow(label: "Recursive Size", value: ByteSizeFormatter.format(logical))
            metadataRow(label: "Allocated", value: ByteSizeFormatter.format(allocated))
            metadataRow(label: "Contents", value: "\(fileCount) files, \(dirCount) folders")

        case .calculating(let partial, let fileCount):
            metadataRow(
                label: "Recursive Size",
                value: partial > 0 ? "⋯ \(ByteSizeFormatter.format(partial))" : "Calculating…"
            )
            metadataRow(label: "Scanned", value: "\(fileCount) files…")

        case .uncalculated, .failed:
            if let immediate = item.childCount {
                metadataRow(label: "Direct Items", value: "\(immediate) items")
            } else {
                metadataRow(label: "Recursive Size", value: "—")
            }
        }
    }

    // MARK: - Multi-Item Aggregate Summary (`selectedItems.count > 1`)

    private var multiItemAggregateInspector: some View {
        let folderCount = selectedItems.filter { $0.isDirectory && !$0.isPackage }.count
        let fileCount = selectedItems.count - folderCount
        let totalLogical = selectedItems.reduce(Int64(0)) { $0 + max($1.size, $1.logicalSize) }
        let totalAllocated = selectedItems.reduce(Int64(0)) { $0 + $1.allocatedSize }
        let validDates = selectedItems.map(\.modificationDate).filter { $0 != .distantPast }
        let latestMod = validDates.max()
        let earliestCreate = selectedItems.map(\.creationDate).filter { $0 != .distantPast }.min()

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(theme.surfaceElevated.swiftUIColor)
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
                        )
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(theme.accentPrimary.swiftUIColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(selectedItems.count) Items Selected")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                        .monospacedDigit()

                    Text("\(folderCount) folders · \(fileCount) files")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                        .monospacedDigit()
                }
            }

            inspectorDivider

            VStack(alignment: .leading, spacing: 7) {
                sectionHeader("AGGREGATE SUMMARY")

                metadataRow(
                    label: "Total Logical",
                    value: ByteSizeFormatter.format(totalLogical)
                )
                metadataRow(
                    label: "Total Allocated",
                    value: ByteSizeFormatter.format(totalAllocated)
                )
                if let latestMod {
                    metadataRow(
                        label: "Latest Modified",
                        value: TabularDateFormatter.inspectorString(for: latestMod)
                    )
                }
                if let earliestCreate {
                    metadataRow(
                        label: "Earliest Created",
                        value: TabularDateFormatter.inspectorString(for: earliestCreate)
                    )
                }
            }

            inspectorDivider

            interactiveTagsSection(for: selectedItems)
        }
    }

    // MARK: - Interactive Tag Pills & 1-Click SHA-256 Compute/Copy

    @ViewBuilder
    private func interactiveTagsSection(for items: [FileItem]) -> some View {
        let urls = items.map(\.url)
        let activeTags: [FinderTag] = {
            if let override = inspectorState.optimisticTagsOverride, override.urls == urls {
                return override.tags
            }
            return items.first?.finderTags ?? []
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader("FINDER TAGS")
                Spacer()
                if !activeTags.isEmpty {
                    Button("Clear") {
                        applyTags([], to: urls)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                }
            }

            if !activeTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(activeTags) { tag in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(RGBAColor(hex: tag.color.dotHex).swiftUIColor)
                                    .frame(width: 6, height: 6)
                                Text(tag.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(theme.surfaceElevated.swiftUIColor)
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 0.75)
                                    )
                            )
                        }
                    }
                }
            }

            // 7-color interactive dot selector
            HStack(spacing: 8) {
                ForEach([FinderTagColor.red, .orange, .yellow, .green, .blue, .purple, .gray], id: \.rawValue) { color in
                    let isApplied = activeTags.contains { $0.color == color }
                    Button {
                        var updated = activeTags
                        if isApplied {
                            updated.removeAll { $0.color == color }
                        } else {
                            updated.append(FinderTag(name: color.displayName, color: color))
                        }
                        applyTags(updated, to: urls)
                    } label: {
                        Circle()
                            .fill(RGBAColor(hex: color.dotHex).swiftUIColor)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        isApplied ? theme.textPrimary.swiftUIColor : Color.black.opacity(0.25),
                                        lineWidth: isApplied ? 1.75 : 0.75
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Toggle \(color.displayName) Tag")
                }
            }
        }
    }

    private func applyTags(_ nextTags: [FinderTag], to urls: [URL]) {
        inspectorState.optimisticTagsOverride = (urls, nextTags)
        Task {
            try? await services.fileOperations.setFinderTags(nextTags, for: urls)
        }
    }

    @ViewBuilder
    private func sha256Section(for item: FileItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeader("CHECKSUM (SHA-256)")
                Spacer()
                if inspectorState.checksumCopiedToast {
                    Text("Copied")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(theme.statusGitAdded.swiftUIColor)
                }
            }

            if let result = inspectorState.computedChecksum, result.url == item.url {
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.hexDigest)
                        .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                        .textSelection(.enabled)
                        .lineLimit(3)

                    Button {
                        copyHexToPasteboard(result.hexDigest)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10.5, weight: .medium))
                            Text("Copy SHA-256 Again")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(theme.surfaceElevated.swiftUIColor)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Button {
                    computeAndCopySHA256(for: item.url)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: inspectorState.isComputingChecksum ? "hourglass" : "checkmark.shield")
                            .font(.system(size: 11, weight: .medium))
                        Text(inspectorState.isComputingChecksum ? "Computing SHA-256…" : "Compute & Copy SHA-256")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(theme.surfaceElevated.swiftUIColor)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(inspectorState.isComputingChecksum)
            }

            if let checksumError = inspectorState.checksumError {
                Text(checksumError)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(theme.statusDestructive.swiftUIColor)
            }
        }
    }

    private func computeAndCopySHA256(for url: URL) {
        guard !inspectorState.isComputingChecksum else { return }
        inspectorState.isComputingChecksum = true
        inspectorState.checksumError = nil
        Task { @MainActor in
            defer { inspectorState.isComputingChecksum = false }
            do {
                let result = try await services.fileOperations.computeChecksum(for: url, algorithm: .sha256)
                inspectorState.computedChecksum = result
                copyHexToPasteboard(result.hexDigest)
            } catch {
                inspectorState.checksumError = error.localizedDescription
            }
        }
    }

    private func copyHexToPasteboard(_ hex: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hex, forType: .string)
        inspectorState.checksumCopiedToast = true
    }

    // MARK: - Subcomponent Helpers

    private var inspectorDivider: some View {
        Rectangle()
            .fill(theme.borderSubtle.swiftUIColor)
            .frame(height: 1)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(theme.textTertiary.swiftUIColor)
    }

    private func metadataRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 4)

            Text(value)
                .font(
                    monospaced
                        ? .system(size: 11.0, weight: .regular, design: .monospaced)
                        : .system(size: 11.5, weight: .regular).monospacedDigit()
                )
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func formattedExactBytes(_ bytes: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let num = formatter.string(from: NSNumber(value: bytes)) ?? "\(bytes)"
        return "\(num) B"
    }
}
