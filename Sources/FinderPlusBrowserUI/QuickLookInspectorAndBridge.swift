import AppKit
import Combine
import Darwin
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
    let modificationDate: Date
    let logicalSize: Int64
    let theme: ThemePalette

    final class Coordinator {
        var currentURL: URL?
        var currentModificationDate: Date?
        var currentLogicalSize: Int64?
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
            context.coordinator.currentModificationDate = modificationDate
            context.coordinator.currentLogicalSize = logicalSize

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
        guard let qlView = host.subviews.compactMap({ $0 as? QLPreviewView }).first else {
            return
        }

        if context.coordinator.currentURL != standardized {
            context.coordinator.currentURL = standardized
            context.coordinator.currentModificationDate = modificationDate
            context.coordinator.currentLogicalSize = logicalSize
            qlView.previewItem = standardized as NSURL
        } else if context.coordinator.currentModificationDate != modificationDate
            || context.coordinator.currentLogicalSize != logicalSize {
            context.coordinator.currentModificationDate = modificationDate
            context.coordinator.currentLogicalSize = logicalSize
            qlView.refreshPreviewItem()
        }
    }

    static func dismantleNSView(_ host: NSView, coordinator: Coordinator) {
        coordinator.currentURL = nil
        coordinator.currentModificationDate = nil
        coordinator.currentLogicalSize = nil
        for sub in host.subviews {
            if let qlView = sub as? QLPreviewView {
                qlView.previewItem = nil
                qlView.close()
            }
        }
    }
}

// MARK: - Docked Right-Hand QuickLook & High-Density Metadata Inspector

private struct ChecksumTargetSignature: Equatable, Sendable {
    let url: URL
    let logicalSize: Int64
    let modificationDate: Date
    let inode: UInt64

    init(item: FileItem) {
        self.url = item.url.standardizedFileURL
        self.logicalSize = item.logicalSize
        self.modificationDate = item.modificationDate
        self.inode = item.inode
    }
}

private struct DiskFileVersionSnapshot: Equatable, Sendable {
    let deviceID: Int32
    let inode: UInt64
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let fileType: UInt16

    var isRegularFile: Bool {
        fileType == UInt16(S_IFREG)
    }

    static func capture(at url: URL) -> DiskFileVersionSnapshot? {
        var st = stat()
        guard Darwin.fstatat(AT_FDCWD, url.standardizedFileURL.path, &st, 0) == 0 else {
            return nil
        }
        return DiskFileVersionSnapshot(
            deviceID: st.st_dev,
            inode: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            fileType: UInt16(st.st_mode) & UInt16(S_IFMT)
        )
    }
}

@MainActor
private final class QuickLookInspectorLocalState: ObservableObject {
    @Published var computedChecksum: ChecksumResult?
    @Published var computedChecksumSignature: ChecksumTargetSignature?
    @Published var isComputingChecksum: Bool = false
    @Published var checksumCopiedToast: Bool = false
    @Published var checksumError: String?
    @Published var optimisticTagsByURL: (selectedURLs: [URL], perURL: [URL: [FinderTag]])?
    @Published var fallbackFolderInfo: (url: URL, info: FolderSizeInfo)?

    var activeChecksumTask: Task<Void, Never>?
    var activeChecksumTarget: ChecksumTargetSignature?
    var checksumGeneration: UInt64 = 0

    func cancelActiveChecksum(clearResults: Bool) {
        checksumGeneration &+= 1
        activeChecksumTask?.cancel()
        activeChecksumTask = nil
        activeChecksumTarget = nil
        isComputingChecksum = false
        if clearResults {
            computedChecksum = nil
            computedChecksumSignature = nil
            checksumError = nil
            checksumCopiedToast = false
        }
    }
}

public struct QuickLookInspectorView: View {
    public let selectedItems: [FileItem]
    public let folderSizeState: FolderSizeState?
    public let theme: ThemePalette
    public let services: FinderPlusServices
    private let explicitLanguage: AppLanguage?

    @ObservedObject private var langStore = BrowserUILanguageStore.shared
    @StateObject private var inspectorState = QuickLookInspectorLocalState()

    public init(
        selectedItems: [FileItem],
        folderSizeState: FolderSizeState? = nil,
        theme: ThemePalette = ThemeTokens.dark,
        services: FinderPlusServices = .mock(),
        language: AppLanguage? = nil
    ) {
        self.selectedItems = selectedItems
        self.folderSizeState = folderSizeState
        self.theme = theme
        self.services = services
        self.explicitLanguage = language
    }

    public var language: AppLanguage {
        (explicitLanguage ?? langStore.language).resolved
    }

    private var lang: AppLanguage {
        language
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
        .onChange(of: selectedItems.map(ChecksumTargetSignature.init)) { _, newSignatures in
            let currentFirst = newSignatures.count == 1 ? newSignatures.first : nil
            if inspectorState.activeChecksumTarget != currentFirst
                || inspectorState.computedChecksumSignature != currentFirst {
                inspectorState.cancelActiveChecksum(
                    clearResults: inspectorState.computedChecksumSignature != currentFirst
                )
            }
            let newURLs = newSignatures.map(\.url)
            if inspectorState.optimisticTagsByURL?.selectedURLs.map(\.standardizedFileURL) != newURLs {
                inspectorState.optimisticTagsByURL = nil
            }
        }
        .onDisappear {
            inspectorState.cancelActiveChecksum(clearResults: false)
        }
        .task(id: singleDirectoryURLForSizing) {
            guard let dirURL = singleDirectoryURLForSizing, folderSizeState == nil else {
                return
            }
            if let info = try? await services.folderSizes.calculateFolderSize(at: dirURL, forceRefresh: false),
               !Task.isCancelled,
               singleDirectoryURLForSizing == dirURL {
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

            Text(L10n.tr(lang, zh: "无选中项", en: "No Selection"))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.textSecondary.swiftUIColor)

            Text(
                L10n.tr(
                    lang,
                    zh: "选择文件或文件夹以查看实时预览、权限、标签与 SHA-256 校验和。",
                    en: "Select a file or folder to inspect live Quick Look preview, permissions, tags, and SHA-256."
                )
            )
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
        EmbeddedQuickLookPreviewView(
            url: item.url,
            modificationDate: item.modificationDate,
            logicalSize: item.logicalSize,
            theme: theme
        )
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

            Text(item.localizedKindDescription(lang))
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.textSecondary.swiftUIColor)
        }

        inspectorDivider

        // 3. High-Density Tabular Metadata Table
        VStack(alignment: .leading, spacing: 7) {
            sectionHeader(L10n.tr(lang, zh: "元数据", en: "METADATA"))

            metadataRow(
                label: L10n.tr(lang, zh: "种类", en: "Kind"),
                value: item.localizedKindDescription(lang)
            )

            if item.isDirectory && !item.isPackage {
                folderMetadataRows(for: item)
            } else {
                metadataRow(
                    label: L10n.tr(lang, zh: "逻辑大小", en: "Logical Size"),
                    value: "\(ByteSizeFormatter.format(item.logicalSize)) (\(formattedExactBytes(item.logicalSize)))"
                )
                metadataRow(
                    label: L10n.tr(lang, zh: "占用磁盘", en: "Allocated"),
                    value: ByteSizeFormatter.format(item.allocatedSize)
                )
            }

            metadataRow(
                label: L10n.tr(lang, zh: "修改时间", en: "Modified"),
                value: TabularDateFormatter.inspectorString(for: item.modificationDate)
            )
            metadataRow(
                label: L10n.tr(lang, zh: "创建时间", en: "Created"),
                value: TabularDateFormatter.inspectorString(for: item.creationDate)
            )
            metadataRow(
                label: L10n.tr(lang, zh: "权限", en: "Permissions"),
                value: "\(item.permissions.symbolicString(isDirectory: item.isDirectory, isSymlink: item.isSymlink)) · 0\(item.permissions.octalString)",
                monospaced: true
            )
            metadataRow(
                label: L10n.tr(lang, zh: "类型标识", en: "UTI"),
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
        let isSkippedByExclusion = folderSizeState == nil
            && inspectorState.fallbackFolderInfo?.url == item.url
            && inspectorState.fallbackFolderInfo?.info.isSkipped == true

        let resolvedState: FolderSizeState = {
            if let folderSizeState {
                return folderSizeState
            }
            if let fallbackFolderInfo = inspectorState.fallbackFolderInfo,
               fallbackFolderInfo.url == item.url,
               !fallbackFolderInfo.info.isSkipped {
                return .ready(from: fallbackFolderInfo.info)
            }
            return .uncalculated
        }()

        switch resolvedState {
        case .ready(let logical, let allocated, let fileCount, let dirCount, _):
            metadataRow(
                label: L10n.tr(lang, zh: "逻辑大小", en: "Logical Size"),
                value: ByteSizeFormatter.format(logical)
            )
            metadataRow(
                label: L10n.tr(lang, zh: "占用磁盘", en: "Allocated"),
                value: ByteSizeFormatter.format(allocated)
            )
            metadataRow(
                label: L10n.tr(lang, zh: "包含项数", en: "Items"),
                value: L10n.tr(
                    lang,
                    zh: "\(fileCount) 个文件，\(dirCount) 个文件夹",
                    en: "\(fileCount) files, \(dirCount) folders"
                )
            )

        case .calculating(let partial, let fileCount):
            metadataRow(
                label: L10n.tr(lang, zh: "逻辑大小", en: "Logical Size"),
                value: partial > 0
                    ? "⋯ \(ByteSizeFormatter.format(partial))"
                    : L10n.tr(lang, zh: "计算中…", en: "Computing…")
            )
            metadataRow(
                label: L10n.tr(lang, zh: "包含项数", en: "Items"),
                value: L10n.tr(lang, zh: "已扫描 \(fileCount) 个文件…", en: "\(fileCount) files…")
            )

        case .uncalculated, .failed:
            if isSkippedByExclusion {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(L10n.tr(lang, zh: "逻辑大小", en: "Logical Size"))
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Spacer(minLength: 6)
                    Text(L10n.tr(lang, zh: "已跳过", en: "Skipped"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Button(L10n.tr(lang, zh: "计算", en: "Calculate")) {
                        let targetURL = item.url
                        Task {
                            if let info = try? await services.folderSizes.calculateFolderSize(at: targetURL, forceRefresh: true),
                               singleDirectoryURLForSizing == targetURL {
                                inspectorState.fallbackFolderInfo = (targetURL, info)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                }
            } else if let immediate = item.childCount {
                metadataRow(
                    label: L10n.tr(lang, zh: "包含项数", en: "Items"),
                    value: L10n.tr(lang, zh: "\(immediate) 项", en: "\(immediate) items")
                )
            } else {
                metadataRow(
                    label: L10n.tr(lang, zh: "逻辑大小", en: "Logical Size"),
                    value: "—"
                )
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
                    Text(
                        L10n.tr(
                            lang,
                            zh: "已选中 \(selectedItems.count) 项",
                            en: "\(selectedItems.count) Items Selected"
                        )
                    )
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                        .monospacedDigit()

                    Text(
                        L10n.tr(
                            lang,
                            zh: "\(folderCount) 个文件夹 · \(fileCount) 个文件",
                            en: "\(folderCount) folders · \(fileCount) files"
                        )
                    )
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                        .monospacedDigit()
                }
            }

            inspectorDivider

            VStack(alignment: .leading, spacing: 7) {
                sectionHeader(L10n.tr(lang, zh: "元数据", en: "METADATA"))

                metadataRow(
                    label: L10n.tr(lang, zh: "总计大小", en: "Total Size"),
                    value: ByteSizeFormatter.format(totalLogical)
                )
                metadataRow(
                    label: L10n.tr(lang, zh: "占用磁盘", en: "Allocated"),
                    value: ByteSizeFormatter.format(totalAllocated)
                )
                if let latestMod {
                    metadataRow(
                        label: L10n.tr(lang, zh: "修改时间", en: "Modified"),
                        value: TabularDateFormatter.inspectorString(for: latestMod)
                    )
                }
                if let earliestCreate {
                    metadataRow(
                        label: L10n.tr(lang, zh: "创建时间", en: "Created"),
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
        let perURLTags: [URL: [FinderTag]] = {
            if let override = inspectorState.optimisticTagsByURL, override.selectedURLs == urls {
                return override.perURL
            }
            var dict: [URL: [FinderTag]] = [:]
            for item in items {
                dict[item.url] = item.finderTags
            }
            return dict
        }()

        // Union of distinct tags across selected items in deterministic order
        let unionTags: [FinderTag] = {
            var seen = Set<String>()
            var ordered: [FinderTag] = []
            for url in urls {
                for tag in (perURLTags[url] ?? []) where seen.insert(tag.id).inserted {
                    ordered.append(tag)
                }
            }
            return ordered
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader(L10n.tr(lang, zh: "访达标签", en: "FINDER TAGS"))
                Spacer()
                if !unionTags.isEmpty {
                    Button(L10n.tr(lang, zh: "清除", en: "Clear")) {
                        var cleared: [URL: [FinderTag]] = [:]
                        for url in urls { cleared[url] = [] }
                        applyPerItemTags(cleared, selectedURLs: urls)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                }
            }

            if !unionTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(unionTags) { tag in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(RGBAColor(hex: tag.color.dotHex).swiftUIColor)
                                    .frame(width: 6, height: 6)
                                Text(tag.localizedDisplayName(lang))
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

            // 7-color interactive dot selector preserving each item's own existing/custom tags
            HStack(spacing: 8) {
                ForEach([FinderTagColor.red, .orange, .yellow, .green, .blue, .purple, .gray], id: \.rawValue) { color in
                    let isAppliedToAll = !urls.isEmpty && urls.allSatisfy { url in
                        (perURLTags[url] ?? []).contains { $0.color == color }
                    }
                    let colorLabel = color.localizedName(lang)
                    Button {
                        var nextMap: [URL: [FinderTag]] = [:]
                        for url in urls {
                            var itemTags = perURLTags[url] ?? []
                            if isAppliedToAll {
                                itemTags.removeAll { $0.color == color }
                            } else if !itemTags.contains(where: { $0.color == color }) {
                                itemTags.append(FinderTag(name: color.displayName, color: color))
                            }
                            nextMap[url] = itemTags
                        }
                        applyPerItemTags(nextMap, selectedURLs: urls)
                    } label: {
                        Circle()
                            .fill(RGBAColor(hex: color.dotHex).swiftUIColor)
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        isAppliedToAll ? theme.textPrimary.swiftUIColor : Color.black.opacity(0.25),
                                        lineWidth: isAppliedToAll ? 1.75 : 0.75
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr(lang, zh: "切换\(colorLabel)标签", en: "Toggle \(colorLabel) Tag"))
                }
            }
        }
    }

    private func applyPerItemTags(_ nextMap: [URL: [FinderTag]], selectedURLs: [URL]) {
        inspectorState.optimisticTagsByURL = (selectedURLs, nextMap)
        Task {
            for url in selectedURLs {
                if let tags = nextMap[url] {
                    try? await services.fileOperations.setFinderTags(tags, for: [url])
                }
            }
        }
    }

    @ViewBuilder
    private func sha256Section(for item: FileItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeader(L10n.tr(lang, zh: "校验和 (SHA-256)", en: "CHECKSUM (SHA-256)"))
                Spacer()
                if inspectorState.checksumCopiedToast {
                    Text(L10n.tr(lang, zh: "已复制", en: "Copied"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(theme.statusGitAdded.swiftUIColor)
                }
            }

            let currentSignature = ChecksumTargetSignature(item: item)
            if let result = inspectorState.computedChecksum,
               inspectorState.computedChecksumSignature == currentSignature {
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
                            Text(L10n.tr(lang, zh: "再次复制 SHA-256", en: "Copy SHA-256 Again"))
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
                    computeAndCopySHA256(for: item)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: inspectorState.isComputingChecksum ? "hourglass" : "checkmark.shield")
                            .font(.system(size: 11, weight: .medium))
                        Text(
                            inspectorState.isComputingChecksum
                                ? L10n.tr(lang, zh: "计算中…", en: "Computing…")
                                : L10n.tr(lang, zh: "计算并复制 SHA-256", en: "Compute & Copy SHA-256")
                        )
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

    private func computeAndCopySHA256(for item: FileItem) {
        guard !inspectorState.isComputingChecksum else { return }
        let targetSignature = ChecksumTargetSignature(item: item)
        let url = targetSignature.url

        let preDiskSnapshot = DiskFileVersionSnapshot.capture(at: url)
        if let preDiskSnapshot, !preDiskSnapshot.isRegularFile {
            inspectorState.checksumError = L10n.tr(
                lang,
                zh: "只能对普通文件计算校验和",
                en: "Checksums can only be computed for regular files"
            )
            return
        }

        inspectorState.cancelActiveChecksum(clearResults: false)
        inspectorState.isComputingChecksum = true
        inspectorState.checksumError = nil
        inspectorState.activeChecksumTarget = targetSignature
        let expectedGeneration = inspectorState.checksumGeneration
        let activeLang = lang

        inspectorState.activeChecksumTask = Task { @MainActor in
            do {
                let result = try await services.fileOperations.computeChecksum(for: url, algorithm: .sha256)
                guard !Task.isCancelled,
                      inspectorState.checksumGeneration == expectedGeneration,
                      inspectorState.activeChecksumTarget == targetSignature,
                      selectedItems.count == 1,
                      let currentSelected = selectedItems.first,
                      ChecksumTargetSignature(item: currentSelected) == targetSignature else {
                    return
                }
                if let preDiskSnapshot {
                    let postDiskSnapshot = DiskFileVersionSnapshot.capture(at: url)
                    guard postDiskSnapshot == preDiskSnapshot else {
                        inspectorState.activeChecksumTask = nil
                        inspectorState.isComputingChecksum = false
                        inspectorState.computedChecksum = nil
                        inspectorState.computedChecksumSignature = nil
                        inspectorState.checksumError = L10n.tr(
                            activeLang,
                            zh: "文件在计算期间已被修改，请重新计算校验和",
                            en: "File changed during checksum calculation. Please compute again."
                        )
                        return
                    }
                }
                inspectorState.activeChecksumTask = nil
                inspectorState.isComputingChecksum = false
                inspectorState.computedChecksum = result
                inspectorState.computedChecksumSignature = targetSignature
                copyHexToPasteboard(result.hexDigest)
            } catch {
                guard !Task.isCancelled,
                      inspectorState.checksumGeneration == expectedGeneration,
                      inspectorState.activeChecksumTarget == targetSignature else {
                    return
                }
                inspectorState.activeChecksumTask = nil
                inspectorState.isComputingChecksum = false
                if !(error is CancellationError), (error as? FinderPlusError) != .operationCancelled {
                    inspectorState.checksumError = error.localizedDescription
                }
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
