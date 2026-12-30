import AppKit
import Foundation
import QuickLookUI
import SwiftUI
import FinderPlusCore

// MARK: - SwiftUI Representable Entry Point (`ViewMode.columns`)

struct MillerColumnsBrowserView: NSViewControllerRepresentable {
    let configuration: BrowserPaneConfiguration
    let services: FinderPlusServices
    let callbacks: BrowserPaneCallbacks
    let onActivateFilter: @MainActor (String) -> Void

    func makeNSViewController(context: Context) -> MillerColumnsBrowserViewController {
        let controller = MillerColumnsBrowserViewController()
        controller.apply(
            configuration: configuration,
            services: services,
            callbacks: callbacks,
            onActivateFilter: onActivateFilter,
            isInitialMount: true
        )
        return controller
    }

    func updateNSViewController(_ controller: MillerColumnsBrowserViewController, context: Context) {
        controller.apply(
            configuration: configuration,
            services: services,
            callbacks: callbacks,
            onActivateFilter: onActivateFilter,
            isInitialMount: false
        )
    }

    static func dismantleNSViewController(_ controller: MillerColumnsBrowserViewController, coordinator: ()) {
        controller.cancelAllScanTasks()
    }
}

// MARK: - Recycled Miller Column Row & Cell (Proportional Size Bar + Icon + Middle-Truncated Name + Tag Dots + Chevron)

final class MillerColumnRowView: NSTableRowView {
    var theme: ThemePalette = ThemeTokens.dark
    var isPaneActive: Bool = true
    var isPrimaryColumn: Bool = true

    override var isEmphasized: Bool {
        get { isPaneActive && isPrimaryColumn }
        set { _ = newValue }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let fill: NSColor
        if isPrimaryColumn {
            fill = (isPaneActive ? theme.selectionActivePaneBg : theme.selectionInactivePaneBg).nsColor
        } else {
            // Ancestor path highlight: crisp subtle lineage indicator
            fill = theme.selectionInactivePaneBg.nsColor
        }
        let rect = bounds.insetBy(dx: 3.0, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 4.0, yRadius: 4.0)
        fill.setFill()
        path.fill()
    }
}

@MainActor
final class MillerColumnCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("FPMillerColumnCell")

    private let iconView = FileIconImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let sizeBadgeLabel = NSTextField(labelWithString: "")
    private let tagDotsView = FinderTagDotsView()
    private let chevronLabel = NSTextField(labelWithString: "›")
    private let renameEditor = InlineRenameEditorView(frame: .zero)

    private var thumbnailToken: ThumbnailRequestToken?
    private var boundSignature: ThumbnailBindingSignature?
    private var currentIconSize: CGFloat = 16.0
    private var barProportion: Double = 0.0
    private var barColor: NSColor = .clear

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.usesSingleLineMode = true
        titleLabel.drawsBackground = false
        titleLabel.isBordered = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false

        sizeBadgeLabel.alignment = .right
        sizeBadgeLabel.usesSingleLineMode = true
        sizeBadgeLabel.drawsBackground = false
        sizeBadgeLabel.isBordered = false
        sizeBadgeLabel.isEditable = false
        sizeBadgeLabel.isSelectable = false

        tagDotsView.dotDiameter = 5.5
        tagDotsView.dotSpacing = 2.5
        tagDotsView.maxVisibleDots = 3

        chevronLabel.alignment = .center
        chevronLabel.drawsBackground = false
        chevronLabel.isBordered = false
        chevronLabel.isEditable = false
        chevronLabel.isSelectable = false

        renameEditor.isHidden = true

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(sizeBadgeLabel)
        addSubview(tagDotsView)
        addSubview(chevronLabel)
        addSubview(renameEditor)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
        thumbnailToken = nil
        boundSignature = nil
        barProportion = 0.0
        if !renameEditor.isHidden {
            renameEditor.cancelEditing(notify: false)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if barProportion > 0.0 {
            let availW = max(0, bounds.width - 12.0)
            if availW >= 6.0 {
                let barW = min(availW * 0.42, max(4.0, round(CGFloat(barProportion) * availW * 0.42)))
                let barH = max(12.0, bounds.height - 6.0)
                let rect = NSRect(
                    x: bounds.maxX - 6.0 - barW,
                    y: round((bounds.height - barH) * 0.5),
                    width: barW,
                    height: barH
                )
                let path = NSBezierPath(
                    roundedRect: rect,
                    xRadius: ThemeTokens.folderSizeBarCornerRadius,
                    yRadius: ThemeTokens.folderSizeBarCornerRadius
                )
                barColor.setFill()
                path.fill()
            }
        }
        super.draw(dirtyRect)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let iconDim = currentIconSize
        iconView.frame = NSRect(
            x: 6.0,
            y: round((h - iconDim) * 0.5),
            width: iconDim,
            height: iconDim
        )

        var rightCursor = bounds.width - 6.0
        if !chevronLabel.isHidden {
            chevronLabel.frame = NSRect(x: rightCursor - 10.0, y: round((h - 15.0) * 0.5), width: 10.0, height: 15.0)
            rightCursor -= 13.0
        }

        if !sizeBadgeLabel.isHidden {
            let sizeW = min(64.0, ceil(sizeBadgeLabel.intrinsicContentSize.width) + 2.0)
            let sizeH: CGFloat = 14.0
            sizeBadgeLabel.frame = NSRect(
                x: rightCursor - sizeW,
                y: round((h - sizeH) * 0.5),
                width: sizeW,
                height: sizeH
            )
            rightCursor -= (sizeW + 4.0)
        }

        let dotsSize = tagDotsView.intrinsicContentSize
        if dotsSize.width > 0 {
            tagDotsView.isHidden = false
            tagDotsView.frame = NSRect(
                x: rightCursor - dotsSize.width,
                y: round((h - dotsSize.height) * 0.5),
                width: dotsSize.width,
                height: dotsSize.height
            )
            rightCursor -= (dotsSize.width + 5.0)
        } else {
            tagDotsView.isHidden = true
        }

        let titleX = iconView.frame.maxX + 6.0
        let fontH = (titleLabel.font?.ascender ?? 12.0) - (titleLabel.font?.descender ?? -3.0) + 3.0
        titleLabel.frame = NSRect(
            x: titleX,
            y: round((h - fontH) * 0.5),
            width: max(24.0, rightCursor - titleX),
            height: fontH
        )

        let editorH = min(h - 2.0, max(19.0, fontH + 3.0))
        renameEditor.frame = NSRect(
            x: titleX - 2.0,
            y: round((h - editorH) * 0.5),
            width: max(48.0, bounds.width - titleX - 4.0),
            height: editorH
        )
    }

    func configure(
        item: FileItem,
        folderSizeState: FolderSizeState?,
        isExcludedFromFolderSize: Bool,
        lang: AppLanguage,
        maxSiblingBytes: Int64,
        showInlineBars: Bool,
        logarithmicBars: Bool,
        density: RowDensity,
        theme: ThemePalette,
        showExtensions: Bool,
        isRenaming: Bool,
        onRenameCommit: @escaping (URL, String) -> Void,
        onRenameCancel: @escaping () -> Void
    ) {
        let nextSignature = ThumbnailBindingSignature(item: item, pointSize: density.iconSize)
        let iconChanged = (boundSignature != nextSignature)
        boundSignature = nextSignature
        currentIconSize = density.iconSize

        let font = ThemeTokens.primaryFont(density: density, medium: false)
        titleLabel.font = font
        titleLabel.textColor = theme.textPrimary.nsColor
        let displayTitle = (!showExtensions && !item.isDirectory && !item.ext.isEmpty) ? item.stem : item.name
        titleLabel.stringValue = displayTitle

        iconView.showSymlinkBadge = item.isSymlink || item.isAlias

        chevronLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        chevronLabel.textColor = theme.textTertiary.nsColor
        chevronLabel.isHidden = !(item.isDirectory && !item.isPackage)

        tagDotsView.tags = item.finderTags

        // Compact size & proportional bar (with subtle excluded directory `已跳过 / Skipped` badge)
        sizeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        sizeBadgeLabel.textColor = theme.textTertiary.nsColor
        barColor = theme.fillFolderSizeBar.nsColor

        if item.isDirectory && !item.isPackage {
            let resolvedState = folderSizeState ?? .uncalculated
            if let readyBytes = resolvedState.logicalBytes, resolvedState.isReady {
                sizeBadgeLabel.stringValue = ByteSizeFormatter.format(readyBytes)
                sizeBadgeLabel.isHidden = false
                barProportion = showInlineBars
                    ? FolderSizeState.computeProportion(bytes: readyBytes, maxBytes: maxSiblingBytes, logarithmic: logarithmicBars)
                    : 0.0
            } else if resolvedState == .uncalculated && isExcludedFromFolderSize {
                sizeBadgeLabel.stringValue = L10n.tr(lang, zh: "已跳过", en: "Skipped")
                sizeBadgeLabel.isHidden = false
                barProportion = 0.0
            } else {
                sizeBadgeLabel.stringValue = ""
                sizeBadgeLabel.isHidden = true
                barProportion = 0.0
            }
        } else {
            sizeBadgeLabel.stringValue = ByteSizeFormatter.format(item.logicalSize)
            sizeBadgeLabel.isHidden = false
            barProportion = showInlineBars
                ? FolderSizeState.computeProportion(bytes: item.logicalSize, maxBytes: maxSiblingBytes, logarithmic: logarithmicBars)
                : 0.0
        }

        if iconChanged {
            ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
            thumbnailToken = nil
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            if let cached = ThumbnailCacheManager.shared.cachedThumbnail(for: item, pointSize: density.iconSize, scale: scale) {
                iconView.image = cached
            } else {
                iconView.image = ThumbnailCacheManager.shared.genericIcon(for: item)
                thumbnailToken = ThumbnailCacheManager.shared.requestThumbnail(
                    for: item,
                    pointSize: density.iconSize,
                    scale: scale
                ) { [weak self] upgraded in
                    guard let self, self.boundSignature == nextSignature else { return }
                    self.thumbnailToken = nil
                    self.iconView.image = upgraded
                }
            }
        }

        renameEditor.onCommit = onRenameCommit
        renameEditor.onCancel = onRenameCancel
        if isRenaming {
            titleLabel.isHidden = true
            sizeBadgeLabel.isHidden = true
            tagDotsView.isHidden = true
            chevronLabel.isHidden = true
            needsLayout = true
            layoutSubtreeIfNeeded()
            renameEditor.beginEditing(item: item, theme: theme, font: font)
        } else {
            if !renameEditor.isHidden {
                renameEditor.cancelEditing(notify: false)
            }
            titleLabel.isHidden = false
        }

        needsLayout = true
        needsDisplay = true
    }
}

// MARK: - Leaf File Preview Column View

@MainActor
final class MillerLeafPreviewView: NSView {
    private let iconView = FileIconImageView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let kindLabel = NSTextField(labelWithString: "")
    private let gitPill = GitStatusPillView()
    private let tagDots = FinderTagDotsView()
    private let metadataStack = NSStackView()
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let quickLookButton = NSButton(title: "Quick Look", target: nil, action: nil)

    private var thumbnailToken: ThumbnailRequestToken?
    private var boundURL: URL?
    private var boundSignature: ThumbnailBindingSignature?
    var onOpen: ((URL) -> Void)?
    var onQuickLook: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayout() {
        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.alignment = .center
        nameLabel.maximumNumberOfLines = 2
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.font = NSFont.systemFont(ofSize: 13.0, weight: .medium)

        kindLabel.translatesAutoresizingMaskIntoConstraints = false
        kindLabel.alignment = .center
        kindLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)

        gitPill.translatesAutoresizingMaskIntoConstraints = false
        tagDots.translatesAutoresizingMaskIntoConstraints = false
        tagDots.dotDiameter = 7.0
        tagDots.dotSpacing = 4.0

        metadataStack.translatesAutoresizingMaskIntoConstraints = false
        metadataStack.orientation = .vertical
        metadataStack.alignment = .leading
        metadataStack.spacing = 6.0

        openButton.bezelStyle = .rounded
        openButton.controlSize = .small
        openButton.target = self
        openButton.action = #selector(handleOpenTap)

        quickLookButton.bezelStyle = .rounded
        quickLookButton.controlSize = .small
        quickLookButton.target = self
        quickLookButton.action = #selector(handleQuickLookTap)

        let buttonRow = NSStackView(views: [openButton, quickLookButton])
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8.0

        addSubview(iconView)
        addSubview(nameLabel)
        addSubview(kindLabel)
        addSubview(gitPill)
        addSubview(tagDots)
        addSubview(metadataStack)
        addSubview(buttonRow)

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 20.0),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 108.0),
            iconView.heightAnchor.constraint(equalToConstant: 108.0),

            nameLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 12.0),
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14.0),
            nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14.0),

            kindLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 3.0),
            kindLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14.0),
            kindLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14.0),

            gitPill.topAnchor.constraint(equalTo: kindLabel.bottomAnchor, constant: 6.0),
            gitPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            gitPill.widthAnchor.constraint(equalToConstant: 24.0),
            gitPill.heightAnchor.constraint(equalToConstant: 16.0),

            tagDots.topAnchor.constraint(equalTo: gitPill.bottomAnchor, constant: 6.0),
            tagDots.centerXAnchor.constraint(equalTo: centerXAnchor),

            buttonRow.topAnchor.constraint(equalTo: tagDots.bottomAnchor, constant: 10.0),
            buttonRow.centerXAnchor.constraint(equalTo: centerXAnchor),

            metadataStack.topAnchor.constraint(equalTo: buttonRow.bottomAnchor, constant: 16.0),
            metadataStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16.0),
            metadataStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16.0)
        ])
    }

    func configure(
        item: FileItem,
        lang: AppLanguage,
        theme: ThemePalette,
        isPaneActive: Bool,
        showGitBadges: Bool
    ) {
        let bg = (isPaneActive ? theme.surfacePaneActive : theme.surfacePaneInactive).nsColor
        layer?.backgroundColor = bg.cgColor

        let nextSignature = ThumbnailBindingSignature(item: item, pointSize: 108.0)
        let signatureChanged = (boundSignature != nextSignature)
        boundSignature = nextSignature
        boundURL = item.url

        openButton.title = L10n.tr(lang, zh: "在默认应用中打开", en: "Open")
        quickLookButton.title = L10n.tr(lang, zh: "快速预览", en: "Quick Look")

        nameLabel.stringValue = item.name
        nameLabel.textColor = theme.textPrimary.nsColor
        let localizedKind = item.localizedKindDescription(lang)
        kindLabel.stringValue = localizedKind
        kindLabel.textColor = theme.textSecondary.nsColor

        iconView.showSymlinkBadge = item.isSymlink || item.isAlias
        gitPill.configure(status: item.gitStatus, theme: theme, enabled: showGitBadges)
        tagDots.tags = item.finderTags

        if signatureChanged {
            ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
            thumbnailToken = nil
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            if let cached = ThumbnailCacheManager.shared.cachedThumbnail(for: item, pointSize: 108.0, scale: scale) {
                iconView.image = cached
            } else {
                iconView.image = ThumbnailCacheManager.shared.genericIcon(for: item)
                thumbnailToken = ThumbnailCacheManager.shared.requestThumbnail(
                    for: item,
                    pointSize: 108.0,
                    scale: scale
                ) { [weak self] upgraded in
                    guard let self, self.boundSignature == nextSignature else { return }
                    self.thumbnailToken = nil
                    self.iconView.image = upgraded
                }
            }
        }

        // Rebuild compact tabular metadata rows
        for view in metadataStack.arrangedSubviews {
            metadataStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let rows: [(String, String, Bool)] = [
            (L10n.tr(lang, zh: "类型", en: "Kind"), localizedKind, false),
            (L10n.tr(lang, zh: "大小", en: "Size"), ByteSizeFormatter.format(item.logicalSize), false),
            (L10n.tr(lang, zh: "占用磁盘", en: "Allocated"), ByteSizeFormatter.format(item.allocatedSize), false),
            (L10n.tr(lang, zh: "修改时间", en: "Modified"), TabularDateFormatter.compactString(for: item.modificationDate, lang: lang), false),
            (L10n.tr(lang, zh: "创建时间", en: "Created"), TabularDateFormatter.compactString(for: item.creationDate, lang: lang), false),
            (L10n.tr(lang, zh: "权限", en: "Permissions"), "\(item.permissions.symbolicString(isDirectory: item.isDirectory, isSymlink: item.isSymlink)) \(item.permissions.octalString)", true)
        ]

        for (key, value, isMono) in rows {
            let kField = NSTextField(labelWithString: key)
            kField.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
            kField.textColor = theme.textTertiary.nsColor
            kField.setContentHuggingPriority(.required, for: .horizontal)

            let vField = NSTextField(labelWithString: value)
            vField.alignment = .right
            vField.lineBreakMode = .byTruncatingMiddle
            vField.font = isMono
                ? ThemeTokens.monoCodeFont(size: 11.0)
                : NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
            vField.textColor = theme.textSecondary.nsColor

            let hRow = NSStackView(views: [kField, vField])
            hRow.orientation = .horizontal
            hRow.distribution = .fill
            hRow.translatesAutoresizingMaskIntoConstraints = false
            metadataStack.addArrangedSubview(hRow)
            hRow.widthAnchor.constraint(equalTo: metadataStack.widthAnchor).isActive = true
        }
    }

    @objc private func handleOpenTap() {
        if let boundURL {
            onOpen?(boundURL)
        }
    }

    @objc private func handleQuickLookTap() {
        onQuickLook?()
    }
}

// MARK: - Single Column Table Subclass (Left/Right/Up/Down Keyboard Traversal + Context Menu)

@MainActor
final class MillerSingleColumnTableView: NSTableView {
    enum ColumnRole {
        case ancestor(directoryURL: URL)
        case active
        case childPreview(directoryURL: URL)
    }

    var role: ColumnRole = .active
    weak var ownerController: MillerColumnsBrowserViewController?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        ownerController?.notifyPaneActivated()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        ownerController?.notifyPaneActivated()
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        ownerController?.notifyPaneActivated()
        let local = convert(event.locationInWindow, from: nil)
        let hitRow = row(at: local)
        return ownerController?.buildContextMenu(for: self, clickedRow: hitRow)
    }

    override func keyDown(with event: NSEvent) {
        if let ownerController, ownerController.handleColumnKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
           let ownerController,
           ownerController.handleKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookPanelBridge.shared.attach(to: panel)
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookPanelBridge.shared.detach(from: panel)
        }
    }
}

// MARK: - Miller Columns Browser View Controller

@MainActor
final class MillerColumnsBrowserViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let columnWidth: CGFloat = 232.0
    private static let previewColumnWidth: CGFloat = 256.0
    private static let maxVisibleAncestorColumns: Int = 2
    private static let maxCachedDirectories: Int = 24
    private static let maxCachedTotalItems: Int = 25_000
    private static let cacheEntryTTL: Duration = .seconds(10)

    private struct CachedDirectoryScan {
        let items: [FileItem]
        let cachedAt: ContinuousClock.Instant
    }

    @MainActor
    private final class HostedColumnPane {
        let containerView = NSView()
        let headerLabel = NSTextField(labelWithString: "")
        let scrollView = NSScrollView()
        let tableView = MillerSingleColumnTableView()
        let emptyLabel = NSTextField(labelWithString: "")
        let dividerView = NSView()
        var directoryURL: URL
        var items: [FileItem] = []
        var isScanComplete: Bool = false

        init(directoryURL: URL) {
            self.directoryURL = directoryURL
        }
    }

    private let horizontalScrollView = NSScrollView()
    private let columnsCanvasView = NSView()
    private let leafPreviewView = MillerLeafPreviewView(frame: .zero)

    private var ancestorPanes: [HostedColumnPane] = []
    private let activePane = HostedColumnPane(directoryURL: URL(fileURLWithPath: "/"))
    private var childDirectoryPane: HostedColumnPane?

    private(set) var configuration = BrowserPaneConfiguration()
    private var services: FinderPlusServices = .mock()
    private var callbacks: BrowserPaneCallbacks = .noop
    private var onActivateFilter: (@MainActor (String) -> Void)?

    private var directoryScanCache: [URL: CachedDirectoryScan] = [:]
    private var directoryScanCacheOrder: [URL] = []
    private var directoryScanCacheTotalItems: Int = 0
    private var scanConfigGeneration: UInt64 = 0
    private var ancestorScanTasks: [URL: (id: UUID, task: Task<Void, Never>)] = [:]
    private var childScanTask: (id: UUID, task: Task<Void, Never>)?
    private var loadedChildDirectoryURL: URL?

    private var currentActiveDirectoryURL: URL?
    private var cachedShowHidden: Bool = false
    private var cachedSortDescriptor: FileSortDescriptor = .default
    private var activeColumnURLs: [URL] = []
    private var effectiveMaxSiblingBytes: Int64 = 0
    private var effectiveExcludedFolderSizeNames: Set<String> = []
    private var activeLanguage: AppLanguage = .chineseSimplified
    private var isProgrammaticSelectionSync = false

    override func loadView() {
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        rootView.wantsLayer = true

        horizontalScrollView.translatesAutoresizingMaskIntoConstraints = false
        horizontalScrollView.hasHorizontalScroller = true
        horizontalScrollView.hasVerticalScroller = false
        horizontalScrollView.autohidesScrollers = true
        horizontalScrollView.borderType = .noBorder
        horizontalScrollView.drawsBackground = true
        horizontalScrollView.documentView = columnsCanvasView

        rootView.addSubview(horizontalScrollView)
        NSLayoutConstraint.activate([
            horizontalScrollView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            horizontalScrollView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            horizontalScrollView.topAnchor.constraint(equalTo: rootView.topAnchor),
            horizontalScrollView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollBoundsDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: horizontalScrollView
        )
        horizontalScrollView.postsFrameChangedNotifications = true

        configureColumnPane(activePane, role: .active)

        leafPreviewView.onOpen = { [weak self] url in
            self?.callbacks.onOpenItems([url])
        }
        leafPreviewView.onQuickLook = { [weak self] in
            self?.callbacks.onRequestToggleQuickLook()
        }

        self.view = rootView
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        cancelAllScanTasks()
    }

    func cancelAllScanTasks() {
        for entry in ancestorScanTasks.values {
            entry.task.cancel()
        }
        ancestorScanTasks.removeAll()
        childScanTask?.task.cancel()
        childScanTask = nil
    }

    private func clearDirectoryScanCache() {
        scanConfigGeneration &+= 1
        cancelAllScanTasks()
        directoryScanCache.removeAll()
        directoryScanCacheOrder.removeAll()
        directoryScanCacheTotalItems = 0
        loadedChildDirectoryURL = nil
    }

    private func cachedItems(for rawURL: URL) -> [FileItem]? {
        let url = rawURL.standardizedFileURL
        guard let entry = directoryScanCache[url] else { return nil }
        if entry.cachedAt.duration(to: ContinuousClock.now) > Self.cacheEntryTTL {
            removeCachedDirectoryScan(for: url)
            if loadedChildDirectoryURL == url && childScanTask == nil {
                loadedChildDirectoryURL = nil
            }
            return nil
        }
        touchCachedDirectoryScan(url)
        return entry.items
    }

    private func touchCachedDirectoryScan(_ url: URL) {
        if directoryScanCacheOrder.last == url { return }
        if let idx = directoryScanCacheOrder.firstIndex(of: url) {
            directoryScanCacheOrder.remove(at: idx)
        }
        directoryScanCacheOrder.append(url)
    }

    private func removeCachedDirectoryScan(for rawURL: URL) {
        let url = rawURL.standardizedFileURL
        if let removed = directoryScanCache.removeValue(forKey: url) {
            directoryScanCacheTotalItems = max(0, directoryScanCacheTotalItems - removed.items.count)
        }
        directoryScanCacheOrder.removeAll { $0 == url }
    }

    private func storeCachedDirectoryScan(_ items: [FileItem], for rawURL: URL) {
        let url = rawURL.standardizedFileURL
        if let existing = directoryScanCache.removeValue(forKey: url) {
            directoryScanCacheTotalItems = max(0, directoryScanCacheTotalItems - existing.items.count)
            directoryScanCacheOrder.removeAll { $0 == url }
        }
        // Avoid pinning a single gigantic directory in the bounded preview cache.
        guard items.count <= Self.maxCachedTotalItems else { return }

        directoryScanCache[url] = CachedDirectoryScan(items: items, cachedAt: ContinuousClock.now)
        directoryScanCacheOrder.append(url)
        directoryScanCacheTotalItems += items.count
        evictDirectoryScanCacheIfNeeded(keeping: url)
    }

    private func evictDirectoryScanCacheIfNeeded(keeping justInsertedURL: URL) {
        guard directoryScanCache.count > Self.maxCachedDirectories
            || directoryScanCacheTotalItems > Self.maxCachedTotalItems else {
            return
        }

        var protected: Set<URL> = [justInsertedURL]
        if let current = currentActiveDirectoryURL?.standardizedFileURL {
            protected.insert(current)
        }
        if let child = loadedChildDirectoryURL?.standardizedFileURL {
            protected.insert(child)
        }
        for pane in ancestorPanes {
            protected.insert(pane.directoryURL.standardizedFileURL)
        }

        // First evict oldest non-protected entries.
        var idx = 0
        while (directoryScanCache.count > Self.maxCachedDirectories
            || directoryScanCacheTotalItems > Self.maxCachedTotalItems),
              idx < directoryScanCacheOrder.count {
            let candidate = directoryScanCacheOrder[idx]
            if protected.contains(candidate) {
                idx += 1
                continue
            }
            directoryScanCacheOrder.remove(at: idx)
            if let removed = directoryScanCache.removeValue(forKey: candidate) {
                directoryScanCacheTotalItems = max(0, directoryScanCacheTotalItems - removed.items.count)
            }
        }

        // If protected entries alone exceed the item cap, evict oldest remaining except `justInsertedURL`.
        idx = 0
        while (directoryScanCache.count > Self.maxCachedDirectories
            || directoryScanCacheTotalItems > Self.maxCachedTotalItems),
              idx < directoryScanCacheOrder.count {
            let candidate = directoryScanCacheOrder[idx]
            if candidate == justInsertedURL {
                idx += 1
                continue
            }
            directoryScanCacheOrder.remove(at: idx)
            if let removed = directoryScanCache.removeValue(forKey: candidate) {
                directoryScanCacheTotalItems = max(0, directoryScanCacheTotalItems - removed.items.count)
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleScrollBoundsDidChange(_ notification: Notification) {
        layoutColumnsHorizontally(autoScrollToEnd: false)
    }

    // MARK: - Apply Configuration

    func apply(
        configuration nextConfig: BrowserPaneConfiguration,
        services nextServices: FinderPlusServices,
        callbacks nextCallbacks: BrowserPaneCallbacks,
        onActivateFilter nextActivateFilter: @escaping @MainActor (String) -> Void,
        isInitialMount: Bool
    ) {
        let prevConfig = self.configuration
        self.configuration = nextConfig
        self.services = nextServices
        self.callbacks = nextCallbacks
        self.onActivateFilter = nextActivateFilter

        guard isViewLoaded else { return }

        if cachedShowHidden != nextConfig.settings.showHiddenFiles
            || cachedSortDescriptor != nextConfig.sortDescriptor {
            cachedShowHidden = nextConfig.settings.showHiddenFiles
            cachedSortDescriptor = nextConfig.sortDescriptor
            clearDirectoryScanCache()
        }

        var maxBytes = nextConfig.maxSiblingLogicalBytes
        for state in nextConfig.folderSizes.values {
            if let b = state.logicalBytes, b > maxBytes { maxBytes = b }
        }
        for item in nextConfig.items where item.logicalSize > maxBytes {
            maxBytes = item.logicalSize
        }
        self.effectiveMaxSiblingBytes = maxBytes
        self.effectiveExcludedFolderSizeNames = nextConfig.settings.effectiveFolderSizeExcludedDirectories
        let lang = nextConfig.settings.language.resolved
        self.activeLanguage = lang
        BrowserUILanguageStore.shared.sync(lang)

        let bg = (nextConfig.isActivePane ? nextConfig.theme.surfacePaneActive : nextConfig.theme.surfacePaneInactive).nsColor
        horizontalScrollView.backgroundColor = bg
        columnsCanvasView.wantsLayer = true
        columnsCanvasView.layer?.backgroundColor = bg.cgColor

        let directoryChanged = (currentActiveDirectoryURL != nextConfig.directoryURL)
        currentActiveDirectoryURL = nextConfig.directoryURL
        if directoryChanged {
            removeCachedDirectoryScan(for: nextConfig.directoryURL)
            loadedChildDirectoryURL = nil
        }

        // 1. Rebuild / refresh ancestor columns on the left
        syncAncestorColumns(for: nextConfig.directoryURL)

        // 2. Sync active directory column
        activePane.directoryURL = nextConfig.directoryURL
        activePane.headerLabel.stringValue = displayDirectoryTitle(nextConfig.directoryURL)
        styleColumnPane(activePane)

        let nextURLs = nextConfig.items.map(\.url)
        let rowHeightChanged = (activePane.tableView.rowHeight != nextConfig.rowDensity.rowHeight)
        if rowHeightChanged {
            activePane.tableView.rowHeight = nextConfig.rowDensity.rowHeight
        }

        if !isInitialMount && !directoryChanged && !rowHeightChanged && activeColumnURLs == nextURLs {
            activePane.items = nextConfig.items
            refreshVisibleRows(in: activePane, isPrimary: true)
            syncActiveSelection(nextConfig.selectedURLs)
        } else {
            activePane.items = nextConfig.items
            activeColumnURLs = nextURLs
            activePane.tableView.reloadData()
            syncActiveSelection(nextConfig.selectedURLs)

            if let scrollTarget = nextConfig.scrollToURL ?? nextConfig.focusedURL ?? nextConfig.selectedURLs.first,
               let idx = nextURLs.firstIndex(of: scrollTarget) {
                activePane.tableView.scrollRowToVisible(idx)
            }
        }

        // 3. Sync right-hand Child Directory Column OR Leaf File Preview Column
        syncTrailingChildOrPreviewColumn()

        // 4. Horizontal layout & scroll active+preview columns into view on directory transitions
        layoutColumnsHorizontally(autoScrollToEnd: directoryChanged || isInitialMount)

        if nextConfig.isActivePane && !prevConfig.isActivePane && nextConfig.inlineRenameTargetURL == nil && nextConfig.inlineFilterText.isEmpty {
            if let win = view.window, !(win.firstResponder is NSTextView) {
                win.makeFirstResponder(activePane.tableView)
            }
        }
    }

    // MARK: - Ancestor & Child Async Column Loading via `services.scanner.scanDirectory`

    private func syncAncestorColumns(for activeDirectory: URL) {
        let segments = PathUtilities.breadcrumbs(for: activeDirectory)
        let ancestorSegments = Array(segments.dropLast().suffix(Self.maxVisibleAncestorColumns))
        let desiredURLs = ancestorSegments.map { $0.url.standardizedFileURL }
        let existingURLs = ancestorPanes.map { $0.directoryURL.standardizedFileURL }

        if existingURLs != desiredURLs {
            for old in ancestorPanes {
                old.containerView.removeFromSuperview()
            }
            ancestorPanes = desiredURLs.map { url in
                let pane = HostedColumnPane(directoryURL: url)
                configureColumnPane(pane, role: .ancestor(directoryURL: url))
                return pane
            }
        }

        for (idx, pane) in ancestorPanes.enumerated() {
            let childOnPath: URL = (idx + 1 < ancestorPanes.count)
                ? ancestorPanes[idx + 1].directoryURL.standardizedFileURL
                : activeDirectory.standardizedFileURL

            pane.headerLabel.stringValue = displayDirectoryTitle(pane.directoryURL)
            pane.tableView.rowHeight = configuration.rowDensity.rowHeight
            styleColumnPane(pane)

            if let cached = cachedItems(for: pane.directoryURL) {
                if pane.items != cached {
                    pane.items = cached
                    pane.tableView.reloadData()
                } else {
                    refreshVisibleRows(in: pane, isPrimary: false)
                }
                highlightLineageRow(in: pane, targetChildURL: childOnPath)
            } else {
                loadDirectoryIntoColumn(url: pane.directoryURL.standardizedFileURL, lineageChild: childOnPath)
            }
        }
    }

    private func loadDirectoryIntoColumn(url: URL, lineageChild: URL) {
        guard ancestorScanTasks[url] == nil else { return }
        let scanner = services.scanner
        let includeHidden = configuration.settings.showHiddenFiles
        let sortDesc = configuration.sortDescriptor
        let expectedGen = scanConfigGeneration
        let taskID = UUID()

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.ancestorScanTasks[url]?.id == taskID {
                    self.ancestorScanTasks.removeValue(forKey: url)
                }
            }
            do {
                let snapshot = try await scanner.scanDirectory(at: url, includeHidden: includeHidden)
                guard !Task.isCancelled,
                      let self,
                      self.scanConfigGeneration == expectedGen,
                      self.cachedShowHidden == includeHidden,
                      self.cachedSortDescriptor == sortDesc else {
                    return
                }
                let sorted = sortDesc.sorted(snapshot.items)
                self.storeCachedDirectoryScan(sorted, for: url)
                if let pane = self.ancestorPanes.first(where: { $0.directoryURL.standardizedFileURL == url }) {
                    pane.items = sorted
                    pane.tableView.reloadData()
                    self.highlightLineageRow(in: pane, targetChildURL: lineageChild)
                }
            } catch {
                // Keep column empty on permission errors.
            }
        }
        ancestorScanTasks[url] = (id: taskID, task: task)
    }

    private func highlightLineageRow(in pane: HostedColumnPane, targetChildURL: URL) {
        guard let row = pane.items.firstIndex(where: { $0.url.standardizedFileURL == targetChildURL }) else {
            return
        }
        if pane.tableView.selectedRow != row {
            isProgrammaticSelectionSync = true
            pane.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            pane.tableView.scrollRowToVisible(row)
            isProgrammaticSelectionSync = false
        }
    }

    private func syncTrailingChildOrPreviewColumn() {
        let selected = selectedActiveItems()
        guard selected.count == 1, let single = selected.first else {
            removeChildPane()
            leafPreviewView.removeFromSuperview()
            loadedChildDirectoryURL = nil
            return
        }

        if single.isDirectory && !single.isPackage {
            // Selected item is a navigable folder -> render asynchronous child directory column!
            leafPreviewView.removeFromSuperview()
            let targetURL = single.url.standardizedFileURL

            let pane: HostedColumnPane
            if let existing = childDirectoryPane {
                pane = existing
                pane.directoryURL = targetURL
                pane.tableView.role = .childPreview(directoryURL: targetURL)
            } else {
                let created = HostedColumnPane(directoryURL: targetURL)
                configureColumnPane(created, role: .childPreview(directoryURL: targetURL))
                childDirectoryPane = created
                pane = created
            }

            pane.headerLabel.stringValue = single.name
            pane.tableView.rowHeight = configuration.rowDensity.rowHeight
            styleColumnPane(pane)

            if let cached = cachedItems(for: targetURL) {
                loadedChildDirectoryURL = targetURL
                pane.isScanComplete = true
                if pane.items != cached {
                    pane.items = cached
                    pane.tableView.reloadData()
                } else {
                    refreshVisibleRows(in: pane, isPrimary: false)
                }
                updateColumnEmptyState(pane)
            } else if loadedChildDirectoryURL != targetURL {
                loadedChildDirectoryURL = targetURL
                pane.isScanComplete = false
                pane.items = []
                pane.tableView.reloadData()
                updateColumnEmptyState(pane)
                childScanTask?.task.cancel()

                let scanner = services.scanner
                let includeHidden = configuration.settings.showHiddenFiles
                let sortDesc = configuration.sortDescriptor
                let expectedGen = scanConfigGeneration
                let taskID = UUID()

                let task = Task { @MainActor [weak self] in
                    defer {
                        if let self, self.childScanTask?.id == taskID {
                            self.childScanTask = nil
                        }
                    }
                    do {
                        let snapshot = try await scanner.scanDirectory(at: targetURL, includeHidden: includeHidden)
                        guard !Task.isCancelled,
                              let self,
                              self.childScanTask?.id == taskID,
                              self.scanConfigGeneration == expectedGen,
                              self.cachedShowHidden == includeHidden,
                              self.cachedSortDescriptor == sortDesc,
                              self.loadedChildDirectoryURL == targetURL else {
                            return
                        }
                        let sorted = sortDesc.sorted(snapshot.items)
                        self.storeCachedDirectoryScan(sorted, for: targetURL)
                        if let childPane = self.childDirectoryPane, childPane.directoryURL.standardizedFileURL == targetURL {
                            childPane.isScanComplete = true
                            childPane.items = sorted
                            childPane.tableView.reloadData()
                            self.updateColumnEmptyState(childPane)
                        }
                    } catch {
                        guard let self,
                              !Task.isCancelled,
                              self.childScanTask?.id == taskID,
                              self.loadedChildDirectoryURL == targetURL else {
                            return
                        }
                        if let childPane = self.childDirectoryPane, childPane.directoryURL.standardizedFileURL == targetURL {
                            childPane.isScanComplete = true
                            self.updateColumnEmptyState(childPane)
                        }
                    }
                }
                childScanTask = (id: taskID, task: task)
            } else {
                updateColumnEmptyState(pane)
            }
        } else {
            // Selected item is a leaf file or package -> render rich Leaf File Preview Column!
            removeChildPane()
            loadedChildDirectoryURL = nil
            leafPreviewView.configure(
                item: single,
                lang: activeLanguage,
                theme: configuration.theme,
                isPaneActive: configuration.isActivePane,
                showGitBadges: configuration.settings.showGitStatusBadges
            )
            if leafPreviewView.superview !== columnsCanvasView {
                columnsCanvasView.addSubview(leafPreviewView)
            }
        }
    }

    private func removeChildPane() {
        childScanTask?.task.cancel()
        childScanTask = nil
        childDirectoryPane?.containerView.removeFromSuperview()
        childDirectoryPane = nil
    }

    // MARK: - Column Pane Setup & Horizontal Layout

    private func configureColumnPane(_ pane: HostedColumnPane, role: MillerSingleColumnTableView.ColumnRole) {
        pane.containerView.wantsLayer = true

        pane.headerLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .medium)
        pane.headerLabel.lineBreakMode = .byTruncatingMiddle
        pane.headerLabel.usesSingleLineMode = true

        pane.tableView.role = role
        pane.tableView.ownerController = self
        pane.tableView.headerView = nil
        pane.tableView.style = .plain
        pane.tableView.usesStaticContents = false
        pane.tableView.allowsMultipleSelection = {
            if case .active = role { return true }
            return false
        }()
        pane.tableView.allowsEmptySelection = true
        pane.tableView.focusRingType = .none
        pane.tableView.intercellSpacing = .zero
        pane.tableView.rowHeight = configuration.rowDensity.rowHeight
        pane.tableView.dataSource = self
        pane.tableView.delegate = self
        pane.tableView.target = self
        pane.tableView.doubleAction = #selector(handleColumnDoubleClick(_:))

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MillerCol"))
        col.width = Self.columnWidth - 4.0
        col.resizingMask = .autoresizingMask
        pane.tableView.addTableColumn(col)
        pane.tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        pane.tableView.registerForDraggedTypes([.fileURL])
        pane.tableView.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        pane.tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        pane.scrollView.hasVerticalScroller = true
        pane.scrollView.hasHorizontalScroller = false
        pane.scrollView.autohidesScrollers = true
        pane.scrollView.borderType = .noBorder
        pane.scrollView.drawsBackground = true
        pane.scrollView.documentView = pane.tableView

        pane.emptyLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        pane.emptyLabel.alignment = .center
        pane.emptyLabel.lineBreakMode = .byTruncatingTail
        pane.emptyLabel.usesSingleLineMode = true
        pane.emptyLabel.isHidden = true

        pane.dividerView.wantsLayer = true

        pane.containerView.addSubview(pane.headerLabel)
        pane.containerView.addSubview(pane.scrollView)
        pane.containerView.addSubview(pane.emptyLabel)
        pane.containerView.addSubview(pane.dividerView)
    }

    private func updateColumnEmptyState(_ pane: HostedColumnPane) {
        let lang = activeLanguage
        pane.emptyLabel.stringValue = L10n.tr(lang, zh: "此文件夹为空", en: "This folder is empty")
        pane.emptyLabel.textColor = configuration.theme.textTertiary.nsColor
        if case .active = pane.tableView.role {
            // `FileBrowserPaneView.emptyOverlayView` renders the full-pane empty state when `activePane` is empty.
            pane.emptyLabel.isHidden = true
        } else {
            pane.emptyLabel.isHidden = !(pane.isScanComplete && pane.items.isEmpty)
        }
    }

    private func styleColumnPane(_ pane: HostedColumnPane) {
        let theme = configuration.theme
        let isPrimary: Bool = {
            if case .active = pane.tableView.role { return true }
            return false
        }()
        let bg = (configuration.isActivePane && isPrimary)
            ? theme.surfacePaneActive.nsColor
            : theme.surfacePaneInactive.nsColor

        pane.containerView.layer?.backgroundColor = bg.cgColor
        pane.scrollView.backgroundColor = bg
        pane.tableView.backgroundColor = bg
        pane.headerLabel.textColor = (isPrimary ? theme.textPrimary : theme.textSecondary).nsColor
        pane.dividerView.layer?.backgroundColor = theme.borderSubtle.nsColor.cgColor
        updateColumnEmptyState(pane)
    }

    private func layoutColumnsHorizontally(autoScrollToEnd: Bool) {
        let viewportHeight = max(200.0, horizontalScrollView.contentView.bounds.height)
        let headerHeight: CGFloat = 24.0
        var cursorX: CGFloat = 0.0

        var orderedPanes: [HostedColumnPane] = ancestorPanes + [activePane]
        if let child = childDirectoryPane {
            orderedPanes.append(child)
        }

        for pane in orderedPanes {
            if pane.containerView.superview !== columnsCanvasView {
                columnsCanvasView.addSubview(pane.containerView)
            }
            let w = Self.columnWidth
            pane.containerView.frame = NSRect(x: cursorX, y: 0, width: w, height: viewportHeight)
            // Note: AppKit NSView default non-flipped coordinates (y=0 at bottom)
            pane.headerLabel.frame = NSRect(x: 10.0, y: viewportHeight - headerHeight + 4.0, width: w - 20.0, height: 16.0)
            pane.scrollView.frame = NSRect(x: 0, y: 0, width: w - 1.0, height: viewportHeight - headerHeight)
            pane.emptyLabel.frame = NSRect(
                x: 10.0,
                y: round((viewportHeight - headerHeight) * 0.5) - 9.0,
                width: w - 20.0,
                height: 18.0
            )
            pane.dividerView.frame = NSRect(x: w - 1.0, y: 0, width: 1.0, height: viewportHeight)
            if let col = pane.tableView.tableColumns.first {
                col.width = w - 2.0
            }
            cursorX += w
        }

        if leafPreviewView.superview === columnsCanvasView {
            let pw = Self.previewColumnWidth
            leafPreviewView.frame = NSRect(x: cursorX, y: 0, width: pw, height: viewportHeight)
            cursorX += pw
        }

        let totalWidth = max(cursorX, horizontalScrollView.contentView.bounds.width)
        columnsCanvasView.frame = NSRect(x: 0, y: 0, width: totalWidth, height: viewportHeight)

        if autoScrollToEnd {
            let maxOffsetX = max(0.0, cursorX - horizontalScrollView.contentView.bounds.width)
            horizontalScrollView.contentView.scroll(to: NSPoint(x: maxOffsetX, y: 0))
            horizontalScrollView.reflectScrolledClipView(horizontalScrollView.contentView)
        }
    }

    private func refreshVisibleRows(in pane: HostedColumnPane, isPrimary: Bool) {
        guard pane.tableView.numberOfRows > 0 else { return }
        var indices = IndexSet()
        let range = pane.tableView.rows(in: pane.tableView.visibleRect)
        if range.length > 0 {
            let lower = max(0, range.location)
            let upper = min(pane.items.count, range.location + range.length)
            if lower < upper {
                indices.insert(integersIn: lower..<upper)
            }
        }
        pane.tableView.enumerateAvailableRowViews { _, idx in
            if idx >= 0 && idx < pane.items.count {
                indices.insert(idx)
            }
        }

        for idx in indices {
            let item = pane.items[idx]
            if let rv = pane.tableView.rowView(atRow: idx, makeIfNecessary: false) as? MillerColumnRowView {
                rv.theme = configuration.theme
                rv.isPaneActive = configuration.isActivePane
                rv.isPrimaryColumn = isPrimary
                rv.alphaValue = item.isCutPending ? CGFloat(configuration.theme.cutPendingAlpha) : 1.0
                rv.needsDisplay = true
            }
            if let cell = pane.tableView.view(atColumn: 0, row: idx, makeIfNecessary: false) as? MillerColumnCellView {
                configureCell(cell, item: item, isPrimaryColumn: isPrimary)
            }
        }
    }

    private func displayDirectoryTitle(_ url: URL) -> String {
        let name = url.lastPathComponent
        return (name.isEmpty || name == "/") ? (Host.current().localizedName ?? "Macintosh HD") : name
    }

    // MARK: - Selection, Keyboard Traversal (`Left` / `Right` / `Up` / `Down`) & Context Menu

    func notifyPaneActivated() {
        if !configuration.isActivePane {
            callbacks.onActivatePane()
        }
    }

    private func syncActiveSelection(_ selectedURLs: Set<URL>) {
        var desired = IndexSet()
        for (idx, url) in activeColumnURLs.enumerated() where selectedURLs.contains(url) {
            desired.insert(idx)
        }
        if activePane.tableView.selectedRowIndexes != desired {
            isProgrammaticSelectionSync = true
            activePane.tableView.selectRowIndexes(desired, byExtendingSelection: false)
            isProgrammaticSelectionSync = false
        }
    }

    private func selectedActiveItems() -> [FileItem] {
        activePane.tableView.selectedRowIndexes.compactMap { idx in
            (idx >= 0 && idx < activePane.items.count) ? activePane.items[idx] : nil
        }
    }

    func handleColumnKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Miller Columns Left Arrow: ascend one level to parent column
        if event.keyCode == 123 && flags.isEmpty {
            callbacks.onNavigateUp()
            return true
        }

        // Miller Columns Right Arrow: descend into selected folder column
        if event.keyCode == 124 && flags.isEmpty {
            let sel = selectedActiveItems()
            if sel.count == 1, let folder = sel.first, folder.isDirectory && !folder.isPackage {
                callbacks.onNavigateToDirectory(folder.url, false)
                return true
            }
            return true
        }

        return BrowserKeyRouter.handleKeyDown(
            event: event,
            configuration: configuration,
            selectedItems: selectedActiveItems(),
            callbacks: callbacks,
            onSelectAll: { [weak self] in
                self?.activePane.tableView.selectAll(nil)
            },
            onActivateFilter: { [weak self] seed in
                self?.onActivateFilter?(seed)
            }
        )
    }

    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isReturn = (event.keyCode == 36 || event.keyCode == 76)
        let isBackspace = (event.keyCode == 51)
        let isUpOrDown = (event.keyCode == 125 || event.keyCode == 126)

        if flags.contains(.command) && (isReturn || isBackspace || isUpOrDown) {
            return handleColumnKeyDown(event)
        }
        return false
    }

    @objc private func handleColumnDoubleClick(_ sender: Any?) {
        notifyPaneActivated()
        guard let table = sender as? MillerSingleColumnTableView,
              let pane = hostedPane(for: table) else { return }
        let row = table.clickedRow
        guard row >= 0, row < pane.items.count else { return }
        let item = pane.items[row]
        let inNewTab = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        BrowserKeyRouter.triggerOpenOrEnter(items: [item], inNewTab: inNewTab, callbacks: callbacks)
    }

    func buildContextMenu(for tableView: MillerSingleColumnTableView, clickedRow: Int) -> NSMenu {
        guard let pane = hostedPane(for: tableView) else {
            return BrowserContextMenuBuilder.buildMenu(
                targetItems: [],
                configuration: configuration,
                services: services,
                callbacks: callbacks
            )
        }

        let targets: [FileItem]
        if clickedRow >= 0 && clickedRow < pane.items.count {
            if case .active = tableView.role, tableView.selectedRowIndexes.contains(clickedRow) {
                targets = selectedActiveItems()
            } else {
                if case .active = tableView.role {
                    tableView.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
                }
                targets = [pane.items[clickedRow]]
            }
        } else {
            targets = []
        }

        var effectiveConfig = configuration
        effectiveConfig.directoryURL = pane.directoryURL

        return BrowserContextMenuBuilder.buildMenu(
            targetItems: targets,
            configuration: effectiveConfig,
            services: services,
            callbacks: callbacks
        )
    }

    private func hostedPane(for tableView: NSTableView) -> HostedColumnPane? {
        if tableView === activePane.tableView { return activePane }
        if let child = childDirectoryPane, tableView === child.tableView { return child }
        return ancestorPanes.first(where: { $0.tableView === tableView })
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        hostedPane(for: tableView)?.items.count ?? 0
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard let pane = hostedPane(for: tableView) else { return nil }
        let rowID = NSUserInterfaceItemIdentifier("FPMillerRowView")
        let rv = (tableView.makeView(withIdentifier: rowID, owner: nil) as? MillerColumnRowView)
            ?? {
                let created = MillerColumnRowView()
                created.identifier = rowID
                return created
            }()

        let isPrimary = (pane === activePane)
        rv.theme = configuration.theme
        rv.isPaneActive = configuration.isActivePane
        rv.isPrimaryColumn = isPrimary
        if row >= 0 && row < pane.items.count {
            rv.alphaValue = pane.items[row].isCutPending ? CGFloat(configuration.theme.cutPendingAlpha) : 1.0
        }
        return rv
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let pane = hostedPane(for: tableView),
              row >= 0,
              row < pane.items.count else {
            return nil
        }

        let cell = (tableView.makeView(withIdentifier: MillerColumnCellView.reuseID, owner: nil) as? MillerColumnCellView)
            ?? {
                let c = MillerColumnCellView(frame: .zero)
                c.identifier = MillerColumnCellView.reuseID
                return c
            }()

        let isPrimary = (pane === activePane)
        configureCell(cell, item: pane.items[row], isPrimaryColumn: isPrimary)
        return cell
    }

    private func configureCell(_ cell: MillerColumnCellView, item: FileItem, isPrimaryColumn: Bool) {
        let isRenaming = isPrimaryColumn && (configuration.inlineRenameTargetURL == item.url)
        let isExcluded = item.isDirectory && !item.isPackage && effectiveExcludedFolderSizeNames.contains(item.name)
        cell.configure(
            item: item,
            folderSizeState: isPrimaryColumn ? configuration.folderSizes[item.url] : nil,
            isExcludedFromFolderSize: isExcluded,
            lang: activeLanguage,
            maxSiblingBytes: isPrimaryColumn ? effectiveMaxSiblingBytes : 0,
            showInlineBars: isPrimaryColumn && configuration.settings.showInlineFolderSizeBars,
            logarithmicBars: configuration.settings.logarithmicFolderSizeBars,
            density: configuration.rowDensity,
            theme: configuration.theme,
            showExtensions: configuration.settings.showFileExtensions,
            isRenaming: isRenaming,
            onRenameCommit: { [weak self] url, newName in
                guard let self else { return }
                self.callbacks.onInlineRenameCommit(url, newName)
                self.view.window?.makeFirstResponder(self.activePane.tableView)
            },
            onRenameCancel: { [weak self] in
                guard let self else { return }
                self.callbacks.onInlineRenameCancel()
                self.view.window?.makeFirstResponder(self.activePane.tableView)
            }
        )
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelectionSync,
              let table = notification.object as? MillerSingleColumnTableView,
              let pane = hostedPane(for: table) else {
            return
        }

        switch table.role {
        case .active:
            let selected = selectedActiveItems()
            let urlSet = Set(selected.map(\.url))
            let focusedRow = table.selectedRow
            let focusedURL = (focusedRow >= 0 && focusedRow < pane.items.count)
                ? pane.items[focusedRow].url
                : selected.first?.url
            QuickLookPanelBridge.shared.update(urls: selected.map(\.url))
            callbacks.onSelectionChange(urlSet, focusedURL)
            syncTrailingChildOrPreviewColumn()
            layoutColumnsHorizontally(autoScrollToEnd: true)

        case .ancestor(let ancestorDir):
            let row = table.selectedRow
            guard row >= 0, row < pane.items.count else { return }
            let clicked = pane.items[row]
            if clicked.isDirectory && !clicked.isPackage {
                callbacks.onNavigateToDirectory(clicked.url, false)
            } else {
                callbacks.onNavigateToDirectory(ancestorDir, false)
                callbacks.onSelectionChange([clicked.url], clicked.url)
            }

        case .childPreview(let childDir):
            let row = table.selectedRow
            guard row >= 0, row < pane.items.count else { return }
            let clicked = pane.items[row]
            if clicked.isDirectory && !clicked.isPackage {
                callbacks.onNavigateToDirectory(clicked.url, false)
            } else {
                callbacks.onNavigateToDirectory(childDir, false)
                callbacks.onSelectionChange([clicked.url], clicked.url)
            }
        }
    }

    // MARK: - Drag & Drop Across All Miller Columns

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard let pane = hostedPane(for: tableView), row >= 0, row < pane.items.count else {
            return nil
        }
        return BrowserDragDropHelper.pasteboardWriter(for: pane.items[row].url)
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard let pane = hostedPane(for: tableView) else { return [] }
        if dropOperation == .on,
           row >= 0,
           row < pane.items.count,
           pane.items[row].isDirectory,
           !pane.items[row].isPackage {
            guard let validated = BrowserDragDropHelper.validateDrop(
                draggingInfo: info,
                targetDirectory: pane.items[row].url
            ) else { return [] }
            return validated.operation
        }

        tableView.setDropRow(-1, dropOperation: .on)
        guard let validated = BrowserDragDropHelper.validateDrop(
            draggingInfo: info,
            targetDirectory: pane.directoryURL
        ) else { return [] }
        return validated.operation
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        notifyPaneActivated()
        guard let pane = hostedPane(for: tableView) else { return false }
        let targetDir: URL
        if dropOperation == .on,
           row >= 0,
           row < pane.items.count,
           pane.items[row].isDirectory,
           !pane.items[row].isPackage {
            targetDir = pane.items[row].url
        } else {
            targetDir = pane.directoryURL
        }

        guard let validated = BrowserDragDropHelper.validateDrop(
            draggingInfo: info,
            targetDirectory: targetDir
        ) else { return false }

        callbacks.onDropURLs(validated.urls, targetDir, validated.copyInsteadOfMove)
        return true
    }
}
