import AppKit
import Foundation
import QuickLookUI
import SwiftUI
import FinderPlusCore

// MARK: - SwiftUI Representable Entry Point (`ViewMode.grid`)

struct GridCollectionBrowserView: NSViewControllerRepresentable {
    let configuration: BrowserPaneConfiguration
    let services: FinderPlusServices
    let callbacks: BrowserPaneCallbacks
    let onActivateFilter: @MainActor (String) -> Void

    func makeNSViewController(context: Context) -> GridCollectionBrowserViewController {
        let controller = GridCollectionBrowserViewController()
        controller.apply(
            configuration: configuration,
            services: services,
            callbacks: callbacks,
            onActivateFilter: onActivateFilter,
            isInitialMount: true
        )
        return controller
    }

    func updateNSViewController(_ controller: GridCollectionBrowserViewController, context: Context) {
        controller.apply(
            configuration: configuration,
            services: services,
            callbacks: callbacks,
            onActivateFilter: onActivateFilter,
            isInitialMount: false
        )
    }
}

// MARK: - Recycled Tile View & `NSCollectionViewItem` (`64pt` QuickLook Thumbnail + 2-Line Middle-Truncated Label)

@MainActor
final class GridTileContainerView: NSView {
    var theme: ThemePalette = ThemeTokens.dark
    var isPaneActive: Bool = true
    var isTileSelected: Bool = false {
        didSet { if oldValue != isTileSelected { needsDisplay = true } }
    }
    var isDropTargetHighlighted: Bool = false {
        didSet { if oldValue != isDropTargetHighlighted { needsDisplay = true } }
    }
    var isHovered: Bool = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let cardRect = bounds.insetBy(dx: 2.0, dy: 2.0)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 7.0, yRadius: 7.0)

        if isDropTargetHighlighted {
            theme.selectionActivePaneBg.nsColor.setFill()
            cardPath.fill()
            theme.accentPrimary.nsColor.setStroke()
            cardPath.lineWidth = 1.5
            cardPath.stroke()
        } else if isTileSelected {
            let fill = (isPaneActive ? theme.selectionActivePaneBg : theme.selectionInactivePaneBg).nsColor
            fill.setFill()
            cardPath.fill()
        } else if isHovered {
            theme.surfaceRowHover.nsColor.setFill()
            cardPath.fill()
        }
    }
}

@MainActor
final class GridGitDotView: NSView {
    var dotColor: NSColor? {
        didSet {
            isHidden = (dotColor == nil)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let dotColor else { return }
        let oval = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        dotColor.setFill()
        oval.fill()
        NSColor.black.withAlphaComponent(0.3).setStroke()
        oval.lineWidth = 0.75
        oval.stroke()
    }
}

@MainActor
final class GridFileCollectionViewItem: NSCollectionViewItem {
    static let reuseID = NSUserInterfaceItemIdentifier("FPGridCollectionViewItem")
    static let thumbnailPointSize: CGFloat = 64.0
    static let tileSize = NSSize(width: 108.0, height: 122.0)

    private let tileView = GridTileContainerView()
    private let iconView = FileIconImageView()
    private let gitDotView = GridGitDotView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let sizeBadgeLabel = NSTextField(labelWithString: "")
    private let tagDotsView = FinderTagDotsView()
    private let renameEditor = InlineRenameEditorView(frame: .zero)

    private var thumbnailToken: ThumbnailRequestToken?
    private var boundSignature: ThumbnailBindingSignature?

    override func loadView() {
        tileView.frame = NSRect(origin: .zero, size: Self.tileSize)

        iconView.frame = NSRect(x: 22.0, y: 8.0, width: 64.0, height: 64.0)
        gitDotView.frame = NSRect(x: 78.0, y: 7.0, width: 8.0, height: 8.0)
        gitDotView.isHidden = true

        titleLabel.alignment = .center
        titleLabel.maximumNumberOfLines = 2
        titleLabel.usesSingleLineMode = false
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.cell?.wraps = true
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.drawsBackground = false
        titleLabel.isBordered = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.frame = NSRect(x: 6.0, y: 76.0, width: 96.0, height: 32.0)

        sizeBadgeLabel.alignment = .center
        sizeBadgeLabel.usesSingleLineMode = true
        sizeBadgeLabel.lineBreakMode = .byTruncatingTail
        sizeBadgeLabel.drawsBackground = false
        sizeBadgeLabel.isBordered = false
        sizeBadgeLabel.isEditable = false
        sizeBadgeLabel.isSelectable = false
        sizeBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .regular)
        sizeBadgeLabel.frame = NSRect(x: 6.0, y: 107.0, width: 96.0, height: 13.0)
        sizeBadgeLabel.isHidden = true

        tagDotsView.dotDiameter = 6.0
        tagDotsView.dotSpacing = 3.0
        tagDotsView.frame = NSRect(x: 24.0, y: 110.0, width: 60.0, height: 8.0)

        renameEditor.alignment = .center
        renameEditor.frame = NSRect(x: 5.0, y: 77.0, width: 98.0, height: 22.0)
        renameEditor.isHidden = true

        tileView.addSubview(iconView)
        tileView.addSubview(gitDotView)
        tileView.addSubview(titleLabel)
        tileView.addSubview(sizeBadgeLabel)
        tileView.addSubview(tagDotsView)
        tileView.addSubview(renameEditor)

        self.view = tileView
    }

    override var isSelected: Bool {
        didSet {
            tileView.isTileSelected = isSelected
        }
    }

    override var highlightState: NSCollectionViewItem.HighlightState {
        didSet {
            tileView.isDropTargetHighlighted = (highlightState == .asDropTarget)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
        thumbnailToken = nil
        boundSignature = nil
        tileView.isHovered = false
        tileView.isDropTargetHighlighted = false
        if !renameEditor.isHidden {
            renameEditor.cancelEditing(notify: false)
        }
    }

    func configure(
        item: FileItem,
        folderSizeState: FolderSizeState?,
        isExcludedFromFolderSize: Bool,
        theme: ThemePalette,
        language: AppLanguage,
        isPaneActive: Bool,
        showExtensions: Bool,
        showGitBadges: Bool,
        isRenaming: Bool,
        onRenameCommit: @escaping (URL, String) -> Void,
        onRenameCancel: @escaping () -> Void
    ) {
        let nextSignature = ThumbnailBindingSignature(item: item, pointSize: Self.thumbnailPointSize)
        let signatureChanged = (boundSignature != nextSignature)
        boundSignature = nextSignature

        tileView.theme = theme
        tileView.isPaneActive = isPaneActive
        tileView.isTileSelected = isSelected
        tileView.needsDisplay = true
        tileView.alphaValue = item.isCutPending ? CGFloat(theme.cutPendingAlpha) : 1.0

        let font = NSFont.systemFont(ofSize: 12.0, weight: .regular)
        titleLabel.font = font
        titleLabel.textColor = theme.textPrimary.nsColor

        let displayTitle = (!showExtensions && !item.isDirectory && !item.ext.isEmpty) ? item.stem : item.name
        if titleLabel.stringValue != displayTitle {
            titleLabel.stringValue = displayTitle
        }

        iconView.showSymlinkBadge = item.isSymlink || item.isAlias

        // Git status colored dot
        if showGitBadges, let gitSpec = BrowserGitBadgeStyle.spec(for: item.gitStatus, theme: theme) {
            gitDotView.dotColor = gitSpec.foreground
        } else {
            gitDotView.dotColor = nil
        }

        // Finder color tag dots (`6pt`) & subtle folder size / excluded directory badge (`已跳过 / Skipped`)
        tagDotsView.tags = item.finderTags
        tagDotsView.isHidden = item.finderTags.isEmpty

        sizeBadgeLabel.textColor = theme.textTertiary.nsColor
        let badgeText: String? = {
            guard item.isDirectory && !item.isPackage else { return nil }
            let state = folderSizeState ?? .uncalculated
            if let readyBytes = state.logicalBytes, state.isReady {
                return ByteSizeFormatter.format(readyBytes)
            }
            if state == .uncalculated && isExcludedFromFolderSize {
                return L10n.tr(language, zh: "已跳过", en: "Skipped")
            }
            return nil
        }()

        if let badgeText, item.finderTags.isEmpty && !isRenaming {
            if sizeBadgeLabel.stringValue != badgeText {
                sizeBadgeLabel.stringValue = badgeText
            }
            sizeBadgeLabel.isHidden = false
        } else {
            sizeBadgeLabel.stringValue = ""
            sizeBadgeLabel.isHidden = true
        }

        if let badgeText {
            tileView.toolTip = "\(item.name)\n\(item.localizedKindDescription(language)) · \(badgeText)"
        } else {
            tileView.toolTip = "\(item.name)\n\(item.localizedKindDescription(language))"
        }

        if signatureChanged {
            ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
            thumbnailToken = nil

            let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let thumbSize = Self.thumbnailPointSize
            if let cached = ThumbnailCacheManager.shared.cachedThumbnail(
                for: item,
                pointSize: thumbSize,
                scale: scale
            ) {
                iconView.image = cached
            } else {
                iconView.image = ThumbnailCacheManager.shared.genericIcon(for: item)
                thumbnailToken = ThumbnailCacheManager.shared.requestThumbnail(
                    for: item,
                    pointSize: thumbSize,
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
            renameEditor.beginEditing(item: item, theme: theme, font: font)
        } else {
            if !renameEditor.isHidden {
                renameEditor.cancelEditing(notify: false)
            }
            titleLabel.isHidden = false
        }
    }
}

// MARK: - Custom `NSCollectionView` Subclass (Rubber-Band Marquee, Double-Click, 2D Arrows, QuickLook & Context Menu)

@MainActor
final class GridBrowserCollectionView: NSCollectionView {
    weak var ownerController: GridCollectionBrowserViewController?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        ownerController?.notifyPaneActivated()
        let local = convert(event.locationInWindow, from: nil)
        let hitPath = indexPathForItem(at: local)

        if event.clickCount == 2, let hitPath {
            ownerController?.handleOpenItem(at: hitPath, modifierFlags: event.modifierFlags)
            return
        }

        if hitPath == nil && !event.modifierFlags.contains(.shift) && !event.modifierFlags.contains(.command) {
            window?.makeFirstResponder(self)
        }

        super.mouseDown(with: event)

        if let ownerController,
           ownerController.configuration.settings.singleClickToOpen,
           event.clickCount == 1,
           let hitPath {
            ownerController.handleOpenItem(at: hitPath, modifierFlags: event.modifierFlags)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        ownerController?.notifyPaneActivated()
        window?.makeFirstResponder(self)
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        ownerController?.notifyPaneActivated()
        let local = convert(event.locationInWindow, from: nil)
        let hitPath = indexPathForItem(at: local)
        return ownerController?.buildContextMenu(forClickedIndexPath: hitPath)
    }

    override func keyDown(with event: NSEvent) {
        if let ownerController, ownerController.handleKeyDown(event) {
            return
        }
        // If no item is selected yet and an arrow key is pressed, select index 0 immediately.
        if (123...126).contains(event.keyCode),
           selectionIndexPaths.isEmpty,
           numberOfItems(inSection: 0) > 0 {
            let first = IndexPath(item: 0, section: 0)
            selectItems(at: [first], scrollPosition: .nearestHorizontalEdge)
            ownerController?.emitSelectionFromCollectionView()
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

// MARK: - 120Hz Virtualized Grid View Controller

@MainActor
final class GridCollectionBrowserViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private let scrollView = NSScrollView()
    private let collectionView = GridBrowserCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()

    private(set) var configuration = BrowserPaneConfiguration()
    private var services: FinderPlusServices = .mock()
    private var callbacks: BrowserPaneCallbacks = .noop
    private var onActivateFilter: (@MainActor (String) -> Void)?

    private var displayedItems: [FileItem] = []
    private var displayedURLs: [URL] = []
    private var currentDirectoryURL: URL?
    private var effectiveExcludedFolderSizeNames: Set<String> = []
    private var activeLanguage: AppLanguage = .chineseSimplified
    private var lastAppliedScrollToURL: URL?
    private var lastRenameTargetURL: URL?
    private var isProgrammaticSelectionSync = false

    override func loadView() {
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        rootView.wantsLayer = true

        flowLayout.itemSize = GridFileCollectionViewItem.tileSize
        flowLayout.minimumInteritemSpacing = 8.0
        flowLayout.minimumLineSpacing = 10.0
        flowLayout.sectionInset = NSEdgeInsets(top: 12.0, left: 12.0, bottom: 12.0, right: 12.0)

        collectionView.ownerController = self
        collectionView.collectionViewLayout = flowLayout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.register(
            GridFileCollectionViewItem.self,
            forItemWithIdentifier: GridFileCollectionViewItem.reuseID
        )
        collectionView.dataSource = self
        collectionView.delegate = self

        // Native Drag & Drop
        collectionView.registerForDraggedTypes([.fileURL])
        collectionView.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        collectionView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.documentView = collectionView

        rootView.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: rootView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])

        self.view = rootView
    }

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
        self.effectiveExcludedFolderSizeNames = nextConfig.settings.effectiveFolderSizeExcludedDirectories
        let lang = nextConfig.settings.language.resolved
        self.activeLanguage = lang
        BrowserUILanguageStore.shared.sync(lang)

        guard isViewLoaded else { return }

        collectionView.setAccessibilityLabel(nextConfig.viewMode.localizedName(lang))
        collectionView.setAccessibilityHelp(
            nextConfig.items.isEmpty
                ? L10n.tr(lang, zh: "此文件夹为空", en: "This folder is empty")
                : nil
        )

        let bgColor = (nextConfig.isActivePane ? nextConfig.theme.surfacePaneActive : nextConfig.theme.surfacePaneInactive).nsColor
        scrollView.backgroundColor = bgColor
        collectionView.backgroundColors = [bgColor]

        let nextURLs = nextConfig.items.map(\.url)
        let directoryChanged = (currentDirectoryURL != nextConfig.directoryURL)
        currentDirectoryURL = nextConfig.directoryURL

        if !isInitialMount && !directoryChanged && displayedURLs == nextURLs {
            displayedItems = nextConfig.items
            refreshVisibleItemsInPlace()
            syncSelectionIfNeeded(selectedURLs: nextConfig.selectedURLs)
        } else {
            let savedScrollOrigin = scrollView.contentView.bounds.origin
            displayedItems = nextConfig.items
            displayedURLs = nextURLs

            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0.0
            collectionView.reloadData()
            NSAnimationContext.endGrouping()

            syncSelectionIfNeeded(selectedURLs: nextConfig.selectedURLs)

            if directoryChanged || isInitialMount {
                if let target = nextConfig.scrollToURL ?? nextConfig.focusedURL ?? nextConfig.selectedURLs.first,
                   let idx = displayedURLs.firstIndex(of: target) {
                    collectionView.scrollToItems(at: [IndexPath(item: idx, section: 0)], scrollPosition: .nearestHorizontalEdge)
                } else {
                    scrollView.contentView.scroll(to: .zero)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            } else {
                scrollView.contentView.scroll(to: savedScrollOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        if let scrollToURL = nextConfig.scrollToURL,
           scrollToURL != lastAppliedScrollToURL,
           let idx = displayedURLs.firstIndex(of: scrollToURL) {
            lastAppliedScrollToURL = scrollToURL
            collectionView.scrollToItems(at: [IndexPath(item: idx, section: 0)], scrollPosition: .centeredVertically)
        } else if nextConfig.scrollToURL == nil {
            lastAppliedScrollToURL = nil
        }

        if let renameURL = nextConfig.inlineRenameTargetURL,
           renameURL != lastRenameTargetURL,
           let idx = displayedURLs.firstIndex(of: renameURL) {
            let path = IndexPath(item: idx, section: 0)
            collectionView.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
            collectionView.layoutSubtreeIfNeeded()
            if let tile = collectionView.item(at: path) as? GridFileCollectionViewItem {
                configureTile(tile, item: displayedItems[idx])
            }
        }
        lastRenameTargetURL = nextConfig.inlineRenameTargetURL

        if nextConfig.isActivePane && !prevConfig.isActivePane && nextConfig.inlineRenameTargetURL == nil && nextConfig.inlineFilterText.isEmpty {
            if let win = view.window, !(win.firstResponder is NSTextView) {
                win.makeFirstResponder(collectionView)
            }
        }
    }

    private func refreshVisibleItemsInPlace() {
        for visibleItem in collectionView.visibleItems() {
            guard let tile = visibleItem as? GridFileCollectionViewItem,
                  let indexPath = collectionView.indexPath(for: tile),
                  indexPath.item >= 0,
                  indexPath.item < displayedItems.count else {
                continue
            }
            configureTile(tile, item: displayedItems[indexPath.item])
        }
    }

    private func configureTile(_ tile: GridFileCollectionViewItem, item: FileItem) {
        let isRenaming = (configuration.inlineRenameTargetURL == item.url)
        let isExcluded = item.isDirectory && !item.isPackage && effectiveExcludedFolderSizeNames.contains(item.name)
        tile.configure(
            item: item,
            folderSizeState: configuration.folderSizes[item.url],
            isExcludedFromFolderSize: isExcluded,
            theme: configuration.theme,
            language: activeLanguage,
            isPaneActive: configuration.isActivePane,
            showExtensions: configuration.settings.showFileExtensions,
            showGitBadges: configuration.settings.showGitStatusBadges,
            isRenaming: isRenaming,
            onRenameCommit: { [weak self] url, newName in
                guard let self else { return }
                self.callbacks.onInlineRenameCommit(url, newName)
                self.view.window?.makeFirstResponder(self.collectionView)
            },
            onRenameCancel: { [weak self] in
                guard let self else { return }
                self.callbacks.onInlineRenameCancel()
                self.view.window?.makeFirstResponder(self.collectionView)
            }
        )
    }

    // MARK: - Selection, Keyboard & Context Menu

    func notifyPaneActivated() {
        if !configuration.isActivePane {
            callbacks.onActivatePane()
        }
    }

    private func syncSelectionIfNeeded(selectedURLs: Set<URL>) {
        var desired = Set<IndexPath>()
        if !selectedURLs.isEmpty {
            for (idx, url) in displayedURLs.enumerated() where selectedURLs.contains(url) {
                desired.insert(IndexPath(item: idx, section: 0))
            }
        }
        if collectionView.selectionIndexPaths != desired {
            isProgrammaticSelectionSync = true
            collectionView.selectionIndexPaths = desired
            isProgrammaticSelectionSync = false
        }
    }

    func selectedFileItems() -> [FileItem] {
        collectionView.selectionIndexPaths
            .sorted()
            .compactMap { path in
                (path.item >= 0 && path.item < displayedItems.count) ? displayedItems[path.item] : nil
            }
    }

    func emitSelectionFromCollectionView() {
        guard !isProgrammaticSelectionSync else { return }
        let items = selectedFileItems()
        let urlSet = Set(items.map(\.url))
        QuickLookPanelBridge.shared.update(urls: items.map(\.url))
        callbacks.onSelectionChange(urlSet, items.last?.url)
    }

    func handleOpenItem(at indexPath: IndexPath, modifierFlags: NSEvent.ModifierFlags) {
        guard indexPath.item >= 0, indexPath.item < displayedItems.count else { return }
        let targets: [FileItem]
        if collectionView.selectionIndexPaths.contains(indexPath) {
            let sel = selectedFileItems()
            targets = sel.isEmpty ? [displayedItems[indexPath.item]] : sel
        } else {
            targets = [displayedItems[indexPath.item]]
        }
        BrowserKeyRouter.triggerOpenOrEnter(
            items: targets,
            inNewTab: modifierFlags.contains(.command),
            callbacks: callbacks
        )
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        BrowserKeyRouter.handleKeyDown(
            event: event,
            configuration: configuration,
            selectedItems: selectedFileItems(),
            callbacks: callbacks,
            onSelectAll: { [weak self] in
                guard let self else { return }
                self.collectionView.selectAll(nil)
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
            return handleKeyDown(event)
        }
        return false
    }

    func buildContextMenu(forClickedIndexPath hitPath: IndexPath?) -> NSMenu {
        let targets: [FileItem]
        if let hitPath, hitPath.item >= 0, hitPath.item < displayedItems.count {
            if collectionView.selectionIndexPaths.contains(hitPath) {
                targets = selectedFileItems()
            } else {
                collectionView.selectionIndexPaths = [hitPath]
                emitSelectionFromCollectionView()
                targets = [displayedItems[hitPath.item]]
            }
        } else {
            targets = []
        }

        return BrowserContextMenuBuilder.buildMenu(
            targetItems: targets,
            configuration: configuration,
            services: services,
            callbacks: callbacks
        )
    }

    // MARK: - NSCollectionViewDataSource & Delegate

    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        displayedItems.count
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let raw = collectionView.makeItem(
            withIdentifier: GridFileCollectionViewItem.reuseID,
            for: indexPath
        )
        guard let tile = raw as? GridFileCollectionViewItem else {
            return raw
        }
        if indexPath.item >= 0 && indexPath.item < displayedItems.count {
            configureTile(tile, item: displayedItems[indexPath.item])
        }
        return tile
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        didSelectItemsAt indexPaths: Set<IndexPath>
    ) {
        emitSelectionFromCollectionView()
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        didDeselectItemsAt indexPaths: Set<IndexPath>
    ) {
        emitSelectionFromCollectionView()
    }

    // MARK: - Drag & Drop (`NSPasteboard` File URLs Out & Folder Tile / Grid Background Drop In)

    func collectionView(
        _ collectionView: NSCollectionView,
        pasteboardWriterForItemAt indexPath: IndexPath
    ) -> (any NSPasteboardWriting)? {
        guard indexPath.item >= 0, indexPath.item < displayedItems.count else { return nil }
        return BrowserDragDropHelper.pasteboardWriter(for: displayedItems[indexPath.item].url)
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        validateDrop draggingInfo: any NSDraggingInfo,
        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
    ) -> NSDragOperation {
        let idx = proposedDropIndexPath.pointee.item
        if proposedDropOperation.pointee == .on,
           idx >= 0,
           idx < displayedItems.count,
           displayedItems[idx].isDirectory,
           !displayedItems[idx].isPackage {
            guard let validated = BrowserDragDropHelper.validateDrop(
                draggingInfo: draggingInfo,
                targetDirectory: displayedItems[idx].url
            ) else {
                return []
            }
            return validated.operation
        }

        // Drop onto grid canvas -> current directory
        proposedDropOperation.pointee = .before
        guard let validated = BrowserDragDropHelper.validateDrop(
            draggingInfo: draggingInfo,
            targetDirectory: configuration.directoryURL
        ) else {
            return []
        }
        return validated.operation
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        acceptDrop draggingInfo: any NSDraggingInfo,
        indexPath: IndexPath,
        dropOperation: NSCollectionView.DropOperation
    ) -> Bool {
        notifyPaneActivated()
        let targetDir: URL
        if dropOperation == .on,
           indexPath.item >= 0,
           indexPath.item < displayedItems.count,
           displayedItems[indexPath.item].isDirectory,
           !displayedItems[indexPath.item].isPackage {
            targetDir = displayedItems[indexPath.item].url
        } else {
            targetDir = configuration.directoryURL
        }

        guard let validated = BrowserDragDropHelper.validateDrop(
            draggingInfo: draggingInfo,
            targetDirectory: targetDir
        ) else {
            return false
        }
        callbacks.onDropURLs(validated.urls, targetDir, validated.copyInsteadOfMove)
        return true
    }
}
