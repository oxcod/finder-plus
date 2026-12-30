import AppKit
import Foundation
import ObjectiveC
import QuickLookUI
import SwiftUI
import FinderPlusCore

// MARK: - SwiftUI Representable Entry Point (`ViewMode.details`)

struct DetailsTableBrowserView: NSViewControllerRepresentable {
    let configuration: BrowserPaneConfiguration
    let services: FinderPlusServices
    let callbacks: BrowserPaneCallbacks
    let onActivateFilter: @MainActor (String) -> Void

    func makeNSViewController(context: Context) -> DetailsTableBrowserViewController {
        let controller = DetailsTableBrowserViewController()
        controller.apply(
            configuration: configuration,
            services: services,
            callbacks: callbacks,
            onActivateFilter: onActivateFilter,
            isInitialMount: true
        )
        return controller
    }

    func updateNSViewController(_ controller: DetailsTableBrowserViewController, context: Context) {
        controller.apply(
            configuration: configuration,
            services: services,
            callbacks: callbacks,
            onActivateFilter: onActivateFilter,
            isInitialMount: false
        )
    }
}

// MARK: - Custom Header Cell & Header View (No Italic, 0 Tracking, Sort Chevron, Divider Auto-Fit & Right-Click Menu)

final class DetailsTableHeaderCell: NSTableHeaderCell {
    var columnID: DetailColumnID = .name
    var theme: ThemePalette = ThemeTokens.dark
    var isPaneActive: Bool = true
    var sortDescriptor: FileSortDescriptor = .default

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let bg = (isPaneActive ? theme.surfacePaneActive : theme.surfacePaneInactive).nsColor
        bg.setFill()
        cellFrame.fill()

        // Bottom hairline border
        let bottomLine = NSRect(
            x: cellFrame.minX,
            y: controlView.isFlipped ? (cellFrame.maxY - 1.0) : cellFrame.minY,
            width: cellFrame.width,
            height: 1.0
        )
        theme.borderSubtle.nsColor.setFill()
        bottomLine.fill()

        // Subtle trailing column divider tick
        let dividerRect = NSRect(
            x: cellFrame.maxX - 1.0,
            y: cellFrame.minY + 5.0,
            width: 1.0,
            height: max(0, cellFrame.height - 10.0)
        )
        theme.borderSubtle.nsColor.setFill()
        dividerRect.fill()

        let isSorted = (columnID.sortField != nil && columnID.sortField == sortDescriptor.field)
        let font = NSFont.systemFont(ofSize: 11.5, weight: isSorted ? .medium : .regular)
        let fgColor = (isSorted ? theme.textPrimary : theme.textSecondary).nsColor

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        switch columnID {
        case .size:
            paragraph.alignment = .right
        case .gitStatus:
            paragraph.alignment = .center
        default:
            paragraph.alignment = .left
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor,
            .paragraphStyle: paragraph,
            .kern: 0.0
        ]

        var textRect = cellFrame.insetBy(dx: 8.0, dy: 0)
        let chevronWidth: CGFloat = isSorted ? 12.0 : 0.0

        if isSorted {
            let chevron = sortDescriptor.ascending ? "▲" : "▼"
            let chevronAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
                .foregroundColor: theme.accentPrimary.nsColor,
                .kern: 0.0
            ]
            let cSize = (chevron as NSString).size(withAttributes: chevronAttrs)
            if columnID == .size {
                let cPoint = NSPoint(
                    x: textRect.minX,
                    y: cellFrame.midY - cSize.height * 0.5
                )
                (chevron as NSString).draw(at: cPoint, withAttributes: chevronAttrs)
                textRect.origin.x += chevronWidth
                textRect.size.width = max(0, textRect.width - chevronWidth)
            } else {
                let cPoint = NSPoint(
                    x: textRect.maxX - cSize.width,
                    y: cellFrame.midY - cSize.height * 0.5
                )
                (chevron as NSString).draw(at: cPoint, withAttributes: chevronAttrs)
                textRect.size.width = max(0, textRect.width - chevronWidth)
            }
        }

        let titleStr = stringValue as NSString
        let tSize = titleStr.size(withAttributes: attrs)
        let drawRect = NSRect(
            x: textRect.minX,
            y: cellFrame.midY - tSize.height * 0.5,
            width: textRect.width,
            height: tSize.height + 2.0
        )
        titleStr.draw(in: drawRect, withAttributes: attrs)
    }
}

@MainActor
final class DetailsTableHeaderView: NSTableHeaderView {
    weak var ownerController: DetailsTableBrowserViewController?

    override func draw(_ dirtyRect: NSRect) {
        if let cfg = ownerController?.configuration {
            let bg = (cfg.isActivePane ? cfg.theme.surfacePaneActive : cfg.theme.surfacePaneInactive).nsColor
            bg.setFill()
            bounds.fill()

            let bottomLine = NSRect(
                x: bounds.minX,
                y: isFlipped ? (bounds.maxY - 1.0) : bounds.minY,
                width: bounds.width,
                height: 1.0
            )
            cfg.theme.borderSubtle.nsColor.setFill()
            bottomLine.fill()
        }
        super.draw(dirtyRect)
    }

    override func mouseDown(with event: NSEvent) {
        ownerController?.notifyPaneActivated()
        if event.clickCount == 2, let tableView {
            let localPoint = convert(event.locationInWindow, from: nil)
            // Detect double-click within ±5pt of any column right divider for instant auto-fit!
            for colIdx in 0..<tableView.tableColumns.count {
                let rect = headerRect(ofColumn: colIdx)
                if abs(localPoint.x - rect.maxX) <= 5.0 {
                    ownerController?.autoFitColumn(at: colIdx)
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        ownerController?.notifyPaneActivated()
        return ownerController?.buildHeaderContextMenu()
    }
}

// MARK: - Custom 120Hz Row View (Strictly NO Left-Vertical-Bar Stripe, NO System Blue Override)

final class DetailsTableRowView: NSTableRowView {
    var theme: ThemePalette = ThemeTokens.dark
    var isPaneActive: Bool = true
    var showAlternateStripe: Bool = false
    var rowIndex: Int = 0
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    override var isEmphasized: Bool {
        get { isPaneActive }
        set { _ = newValue }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        .normal
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if !isSelected {
            if isHovered {
                let hoverRect = bounds.insetBy(dx: 3.0, dy: 0.5)
                let path = NSBezierPath(roundedRect: hoverRect, xRadius: 4.0, yRadius: 4.0)
                theme.surfaceRowHover.nsColor.setFill()
                path.fill()
            } else if showAlternateStripe && (rowIndex % 2 == 1) {
                theme.surfaceRowAlternate.nsColor.setFill()
                bounds.fill()
            }
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let fillColor = (isPaneActive ? theme.selectionActivePaneBg : theme.selectionInactivePaneBg).nsColor
        let selectionRect = bounds.insetBy(dx: 3.0, dy: 0.5)
        let path = NSBezierPath(roundedRect: selectionRect, xRadius: 4.0, yRadius: 4.0)
        fillColor.setFill()
        path.fill()
    }
}

// MARK: - Recycled `NSTableCellView` Subclasses

/// 1. Name Cell: Crisp Icon + `.byTruncatingMiddle` Name + Symlink Badge + `6pt` Tag Dots + Inline `F2` Rename Editor
@MainActor
final class NameTableCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("FPDetailsCell.Name")

    let iconView = FileIconImageView()
    let nameLabel = NSTextField(labelWithString: "")
    let tagDotsView = FinderTagDotsView()
    let renameEditor = InlineRenameEditorView(frame: .zero)

    private var thumbnailToken: ThumbnailRequestToken?
    private var boundSignature: ThumbnailBindingSignature?
    private var currentIconSize: CGFloat = 16.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.usesSingleLineMode = true
        nameLabel.maximumNumberOfLines = 1
        nameLabel.drawsBackground = false
        nameLabel.isBordered = false
        nameLabel.isEditable = false
        nameLabel.isSelectable = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        tagDotsView.dotDiameter = 6.0
        tagDotsView.dotSpacing = 3.0
        tagDotsView.setContentCompressionResistancePriority(.required, for: .horizontal)
        tagDotsView.setContentHuggingPriority(.required, for: .horizontal)

        renameEditor.isHidden = true

        addSubview(nameLabel)
        addSubview(tagDotsView)
        addSubview(renameEditor)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let iconDim = currentIconSize
        let padX: CGFloat = 6.0
        iconView.frame = NSRect(
            x: padX,
            y: round((h - iconDim) * 0.5),
            width: iconDim,
            height: iconDim
        )

        let tagsSize = tagDotsView.intrinsicContentSize
        let hasTags = tagsSize.width > 0
        let trailingPad: CGFloat = 6.0
        let tagsX = bounds.width - trailingPad - tagsSize.width
        if hasTags {
            tagDotsView.isHidden = false
            tagDotsView.frame = NSRect(
                x: max(iconView.frame.maxX + 8.0, tagsX),
                y: round((h - tagsSize.height) * 0.5),
                width: tagsSize.width,
                height: tagsSize.height
            )
        } else {
            tagDotsView.isHidden = true
        }

        let textX = iconView.frame.maxX + 7.0
        let maxTextRight = hasTags ? (tagDotsView.frame.minX - 6.0) : (bounds.width - trailingPad)
        let textWidth = max(24.0, maxTextRight - textX)
        let fontHeight = (nameLabel.font?.ascender ?? 12.0) - (nameLabel.font?.descender ?? -3.0) + 3.0
        nameLabel.frame = NSRect(
            x: textX,
            y: round((h - fontHeight) * 0.5),
            width: textWidth,
            height: fontHeight
        )

        let editorHeight = min(h - 2.0, max(19.0, fontHeight + 3.0))
        renameEditor.frame = NSRect(
            x: textX - 2.0,
            y: round((h - editorHeight) * 0.5),
            width: max(48.0, bounds.width - textX - 2.0),
            height: editorHeight
        )
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
        thumbnailToken = nil
        boundSignature = nil
        if !renameEditor.isHidden {
            renameEditor.cancelEditing(notify: false)
        }
    }

    func configure(
        item: FileItem,
        density: RowDensity,
        theme: ThemePalette,
        showExtension: Bool,
        isRenaming: Bool,
        onRenameCommit: @escaping (URL, String) -> Void,
        onRenameCancel: @escaping () -> Void
    ) {
        let nextSignature = ThumbnailBindingSignature(item: item, pointSize: density.iconSize)
        let iconChanged = (boundSignature != nextSignature)
        boundSignature = nextSignature
        if currentIconSize != density.iconSize {
            currentIconSize = density.iconSize
            needsLayout = true
        }

        let font = ThemeTokens.primaryFont(density: density, medium: false)
        nameLabel.font = font
        nameLabel.textColor = theme.textPrimary.nsColor

        let displayTitle: String = {
            if !showExtension && !item.isDirectory && !item.ext.isEmpty {
                return item.stem
            }
            return item.name
        }()
        if nameLabel.stringValue != displayTitle {
            nameLabel.stringValue = displayTitle
        }

        iconView.showSymlinkBadge = item.isSymlink || item.isAlias

        if tagDotsView.tags != item.finderTags {
            tagDotsView.tags = item.finderTags
            needsLayout = true
        }

        if iconChanged {
            ThumbnailCacheManager.shared.cancelRequest(thumbnailToken)
            thumbnailToken = nil

            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            if let cached = ThumbnailCacheManager.shared.cachedThumbnail(
                for: item,
                pointSize: density.iconSize,
                scale: scale
            ) {
                iconView.image = cached
            } else {
                // Layer-0 synchronous generic icon (zero disk I/O)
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
            nameLabel.isHidden = true
            tagDotsView.isHidden = true
            needsLayout = true
            layoutSubtreeIfNeeded()
            renameEditor.beginEditing(item: item, theme: theme, font: font)
        } else {
            if !renameEditor.isHidden {
                renameEditor.cancelEditing(notify: false)
            }
            nameLabel.isHidden = false
            tagDotsView.isHidden = item.finderTags.isEmpty
        }
    }
}

/// 2. Size Cell: Inline Proportional Horizontal Bar (`3pt` corner radius, `theme.fillFolderSizeBar`) + Right-Aligned `tabular-nums` + Subtle Skipped Badge
@MainActor
final class SizeTableCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("FPDetailsCell.Size")

    private let sizeLabel = NSTextField(labelWithString: "")
    private var barProportion: Double = 0.0
    private var barColor: NSColor = .clear
    private var showBar: Bool = true
    private var isSkippedBadge: Bool = false
    private var badgeFillColor: NSColor = .clear
    private var badgeBorderColor: NSColor = .clear

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        sizeLabel.alignment = .right
        sizeLabel.lineBreakMode = .byTruncatingHead
        sizeLabel.usesSingleLineMode = true
        sizeLabel.drawsBackground = false
        sizeLabel.isBordered = false
        sizeLabel.isEditable = false
        sizeLabel.isSelectable = false
        addSubview(sizeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let fontHeight = (sizeLabel.font?.ascender ?? 11.5) - (sizeLabel.font?.descender ?? -3.0) + 2.0
        let rightPad: CGFloat = isSkippedBadge ? 10.0 : 6.0
        sizeLabel.frame = NSRect(
            x: 6.0,
            y: round((bounds.height - fontHeight) * 0.5),
            width: max(0, bounds.width - 6.0 - rightPad),
            height: fontHeight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSkippedBadge {
            let font = sizeLabel.font ?? NSFont.systemFont(ofSize: 10.5, weight: .medium)
            let textSize = (sizeLabel.stringValue as NSString).size(withAttributes: [.font: font])
            let maxPillW = max(0, bounds.width - 8.0)
            if maxPillW >= 16.0 {
                let pillW = min(maxPillW, ceil(textSize.width) + 10.0)
                let pillH = min(max(12.0, bounds.height - 5.0), max(15.0, ceil(textSize.height) + 2.0))
                let pillRect = NSRect(
                    x: bounds.maxX - 5.0 - pillW,
                    y: round((bounds.height - pillH) * 0.5),
                    width: pillW,
                    height: pillH
                )
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 3.5, yRadius: 3.5)
                badgeFillColor.setFill()
                path.fill()
                badgeBorderColor.setStroke()
                path.lineWidth = 0.75
                path.stroke()
            }
        } else if showBar && barProportion > 0.0 {
            let maxBarWidth = max(0, bounds.width - 8.0)
            if maxBarWidth >= 4.0 {
                let rawW = CGFloat(min(1.0, max(0.0, barProportion))) * maxBarWidth
                let clampedW = min(maxBarWidth, max(4.0, round(rawW)))
                let barHeight = max(12.0, bounds.height - 6.0)
                let barRect = NSRect(
                    x: bounds.maxX - 4.0 - clampedW,
                    y: round((bounds.height - barHeight) * 0.5),
                    width: clampedW,
                    height: barHeight
                )
                let path = NSBezierPath(
                    roundedRect: barRect,
                    xRadius: ThemeTokens.folderSizeBarCornerRadius,
                    yRadius: ThemeTokens.folderSizeBarCornerRadius
                )
                barColor.setFill()
                path.fill()
            }
        }
        super.draw(dirtyRect)
    }

    func configure(
        item: FileItem,
        folderSizeState: FolderSizeState?,
        isExcludedFromFolderSize: Bool,
        lang: AppLanguage,
        effectiveMaxSiblingBytes: Int64,
        showInlineBars: Bool,
        logarithmicBars: Bool,
        density: RowDensity,
        theme: ThemePalette
    ) {
        let prevBar = showBar
        barColor = theme.fillFolderSizeBar.nsColor
        showBar = showInlineBars
        badgeFillColor = theme.surfaceElevated.nsColor.withAlphaComponent(theme.isDark ? 0.85 : 0.92)
        badgeBorderColor = theme.borderSubtle.nsColor

        let nextText: String
        let nextColor: NSColor
        let nextProp: Double
        var nextIsSkipped = false

        if item.isDirectory && !item.isPackage {
            switch folderSizeState ?? .uncalculated {
            case .ready(let logical, _, _, _, let precomputedProp):
                nextText = ByteSizeFormatter.format(logical)
                nextColor = theme.textSecondary.nsColor
                if effectiveMaxSiblingBytes > 0 {
                    nextProp = FolderSizeState.computeProportion(
                        bytes: logical,
                        maxBytes: effectiveMaxSiblingBytes,
                        logarithmic: logarithmicBars
                    )
                } else {
                    nextProp = precomputedProp
                }

            case .calculating(let partial, _):
                nextText = partial > 0 ? "⋯ \(ByteSizeFormatter.format(partial))" : "⋯"
                nextColor = theme.textTertiary.nsColor
                nextProp = (partial > 0 && effectiveMaxSiblingBytes > 0)
                    ? FolderSizeState.computeProportion(
                        bytes: partial,
                        maxBytes: effectiveMaxSiblingBytes,
                        logarithmic: logarithmicBars
                    ) * 0.65
                    : 0.0

            case .uncalculated:
                if isExcludedFromFolderSize {
                    nextText = L10n.tr(lang, zh: "已跳过", en: "Skipped")
                    nextColor = theme.textTertiary.nsColor
                    nextProp = 0.0
                    nextIsSkipped = true
                } else {
                    nextText = "—"
                    nextColor = theme.textTertiary.nsColor
                    nextProp = 0.0
                }

            case .failed:
                nextText = "—"
                nextColor = theme.textTertiary.nsColor
                nextProp = 0.0
            }
        } else {
            let bytes = item.logicalSize
            nextText = ByteSizeFormatter.format(bytes)
            nextColor = theme.textSecondary.nsColor
            nextProp = FolderSizeState.computeProportion(
                bytes: bytes,
                maxBytes: effectiveMaxSiblingBytes,
                logarithmic: logarithmicBars
            )
        }

        let targetFont = nextIsSkipped
            ? NSFont.systemFont(ofSize: max(10.0, density.metadataFontSize - 1.0), weight: .medium)
            : ThemeTokens.tabularMetadataFont(density: density, medium: false)
        if sizeLabel.font != targetFont {
            sizeLabel.font = targetFont
            needsLayout = true
        }

        let textChanged = (sizeLabel.stringValue != nextText)
        if textChanged {
            sizeLabel.stringValue = nextText
        }
        sizeLabel.textColor = nextColor

        let skippedChanged = (isSkippedBadge != nextIsSkipped)
        if skippedChanged {
            isSkippedBadge = nextIsSkipped
            needsLayout = true
        }

        if abs(barProportion - nextProp) > 0.001 || prevBar != showInlineBars || skippedChanged || (nextIsSkipped && textChanged) {
            barProportion = nextProp
            needsDisplay = true
        }
    }
}

/// 3. Metadata Text Cell (`Date Modified`, `Date Created`, `Kind`, `Permissions`)
@MainActor
final class MetadataTextTableCellView: NSTableCellView {
    static func reuseID(for column: DetailColumnID) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("FPDetailsCell.\(column.rawValue)")
    }

    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.drawsBackground = false
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let fontHeight = (label.font?.ascender ?? 11.5) - (label.font?.descender ?? -3.0) + 2.0
        label.frame = NSRect(
            x: 6.0,
            y: round((bounds.height - fontHeight) * 0.5),
            width: max(0, bounds.width - 12.0),
            height: fontHeight
        )
    }

    func configure(text: String, font: NSFont, color: NSColor) {
        label.font = font
        label.textColor = color
        if label.stringValue != text {
            label.stringValue = text
        }
    }
}

/// 4. Git Status Pill Cell (`M` / `A` / `?` / `R` / `•`)
@MainActor
final class GitStatusTableCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("FPDetailsCell.Git")

    private let pillView = GitStatusPillView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(pillView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        pillView.frame = bounds.insetBy(dx: 4.0, dy: 2.0)
    }

    func configure(status: GitFileStatus, theme: ThemePalette, showGitBadges: Bool) {
        pillView.configure(status: status, theme: theme, enabled: showGitBadges)
    }
}

/// 5. Finder Tags Cell (`6pt` Color Dots + Tag Names)
@MainActor
final class TagsTableCellView: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("FPDetailsCell.Tags")

    private let dotsView = FinderTagDotsView()
    private let namesLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dotsView.dotDiameter = 6.0
        dotsView.dotSpacing = 3.0
        namesLabel.lineBreakMode = .byTruncatingTail
        namesLabel.usesSingleLineMode = true
        namesLabel.drawsBackground = false
        namesLabel.isBordered = false
        namesLabel.isEditable = false
        namesLabel.isSelectable = false
        addSubview(dotsView)
        addSubview(namesLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let dotsSize = dotsView.intrinsicContentSize
        if dotsSize.width > 0 {
            dotsView.isHidden = false
            dotsView.frame = NSRect(
                x: 6.0,
                y: round((bounds.height - dotsSize.height) * 0.5),
                width: dotsSize.width,
                height: dotsSize.height
            )
        } else {
            dotsView.isHidden = true
        }
        let textX = dotsSize.width > 0 ? (dotsView.frame.maxX + 6.0) : 6.0
        let fontHeight = (namesLabel.font?.ascender ?? 11.5) - (namesLabel.font?.descender ?? -3.0) + 2.0
        namesLabel.frame = NSRect(
            x: textX,
            y: round((bounds.height - fontHeight) * 0.5),
            width: max(0, bounds.width - textX - 6.0),
            height: fontHeight
        )
    }

    func configure(tags: [FinderTag], lang: AppLanguage, density: RowDensity, theme: ThemePalette) {
        if dotsView.tags != tags {
            dotsView.tags = tags
            needsLayout = true
        }
        namesLabel.font = NSFont.systemFont(ofSize: density.metadataFontSize, weight: .regular)
        namesLabel.textColor = (tags.isEmpty ? theme.textTertiary : theme.textSecondary).nsColor
        let joined = tags.isEmpty ? "—" : tags.map { $0.localizedDisplayName(lang) }.joined(separator: ", ")
        if namesLabel.stringValue != joined {
            namesLabel.stringValue = joined
        }
    }
}

// MARK: - Custom `NSTableView` Subclass (Keyboard Ergonomics, Hover, Context Menu & QuickLook Panel Responder)

@MainActor
final class DetailsBrowserTableView: NSTableView {
    weak var ownerController: DetailsTableBrowserViewController?
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hoveredRow: Int = -1

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let nextRow = row(at: local)
        updateHoveredRow(nextRow)
    }

    override func mouseExited(with event: NSEvent) {
        updateHoveredRow(-1)
    }

    func updateHoveredRow(_ nextRow: Int) {
        guard nextRow != hoveredRow else { return }
        let old = hoveredRow
        hoveredRow = nextRow
        if old >= 0 && old < numberOfRows, let oldView = rowView(atRow: old, makeIfNecessary: false) as? DetailsTableRowView {
            oldView.isHovered = false
        }
        if nextRow >= 0 && nextRow < numberOfRows, let newView = rowView(atRow: nextRow, makeIfNecessary: false) as? DetailsTableRowView {
            newView.isHovered = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        ownerController?.notifyPaneActivated()
        let local = convert(event.locationInWindow, from: nil)
        let hitRow = row(at: local)
        if hitRow < 0 {
            // Clicking empty canvas below rows makes this table first responder and clears selection cleanly.
            window?.makeFirstResponder(self)
            deselectAll(nil)
            return
        }
        super.mouseDown(with: event)
        if let ownerController,
           ownerController.configuration.settings.singleClickToOpen,
           event.clickCount == 1 {
            ownerController.handleOpenClickedRow(hitRow, modifierFlags: event.modifierFlags)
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
        let hitRow = row(at: local)
        return ownerController?.buildContextMenu(forClickedRow: hitRow)
    }

    override func keyDown(with event: NSEvent) {
        if let ownerController, ownerController.handleKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only intercept shortcuts when this table is first responder in the key window.
        if window?.firstResponder === self,
           let ownerController,
           ownerController.handleKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // QuickLook Floating Panel Responder Chain Integration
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

// MARK: - 120Hz Virtualized Details View Controller

@MainActor
final class DetailsTableBrowserViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static nonisolated(unsafe) var headerMenuTargetKey: UInt8 = 0

    private let scrollView = NSScrollView()
    private let tableView = DetailsBrowserTableView()
    private let headerView = DetailsTableHeaderView(frame: NSRect(x: 0, y: 0, width: 800, height: 26))

    private(set) var configuration = BrowserPaneConfiguration()
    private var services: FinderPlusServices = .mock()
    private var callbacks: BrowserPaneCallbacks = .noop
    private var onActivateFilter: (@MainActor (String) -> Void)?

    private var displayedItems: [FileItem] = []
    private var displayedURLs: [URL] = []
    private var currentDirectoryURL: URL?
    private var effectiveMaxSiblingBytes: Int64 = 0
    private var lastAppliedScrollToURL: URL?
    private var lastRenameTargetURL: URL?
    private var lastAppliedLanguage: AppLanguage?
    private var excludedFolderSizeNames: Set<String> = []

    private var isProgrammaticSelectionSync = false
    private var isProgrammaticColumnSync = false
    private var lastFittedViewportWidth: CGFloat = 0.0
    private var userManuallyResizedNameInCurrentViewport = false

    override func loadView() {
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        rootView.wantsLayer = true

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.borderType = .noBorder

        headerView.ownerController = self
        tableView.ownerController = self
        tableView.headerView = headerView
        tableView.style = .plain
        tableView.usesStaticContents = false
        tableView.floatsGroupRows = false
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.focusRingType = .none
        tableView.gridStyleMask = []
        tableView.target = self
        tableView.doubleAction = #selector(handleTableDoubleClick(_:))
        tableView.dataSource = self
        tableView.delegate = self

        // Native Drag & Drop registration
        tableView.registerForDraggedTypes([.fileURL])
        tableView.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        tableView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        scrollView.documentView = tableView
        rootView.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: rootView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleColumnDidResize(_:)),
            name: NSTableView.columnDidResizeNotification,
            object: tableView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleColumnDidMove(_:)),
            name: NSTableView.columnDidMoveNotification,
            object: tableView
        )

        self.view = rootView
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let viewportWidth = scrollView.contentView.bounds.width
        if abs(viewportWidth - lastFittedViewportWidth) > 1.0 {
            lastFittedViewportWidth = viewportWidth
            userManuallyResizedNameInCurrentViewport = false
        }
        fitNameColumnToViewport()
    }

    private func topHeaderScrollOriginY() -> CGFloat {
        let insetTop = scrollView.contentInsets.top
        if insetTop > 0.0 {
            return -insetTop
        }
        let headerH = tableView.headerView?.frame.height ?? headerView.frame.height
        return -headerH
    }

    // MARK: - Differential State Application (Preserving Scroll Offset & Active Inline Rename)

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

        // 1. Compute effective max sibling logical bytes across files & ready folders for proportional bars.
        var maxBytes = nextConfig.maxSiblingLogicalBytes
        for state in nextConfig.folderSizes.values {
            if let folderBytes = state.logicalBytes, folderBytes > maxBytes {
                maxBytes = folderBytes
            }
        }
        for item in nextConfig.items where item.logicalSize > maxBytes {
            maxBytes = item.logicalSize
        }
        self.effectiveMaxSiblingBytes = maxBytes

        // 2. Apply surface colors & row density metrics.
        let bgColor = (nextConfig.isActivePane ? nextConfig.theme.surfacePaneActive : nextConfig.theme.surfacePaneInactive).nsColor
        scrollView.backgroundColor = bgColor
        tableView.backgroundColor = bgColor

        let targetRowHeight = nextConfig.rowDensity.rowHeight
        let targetSpacing = NSSize(width: nextConfig.rowDensity.horizontalCellGap, height: 0.0)
        var metricsChanged = false
        if tableView.rowHeight != targetRowHeight {
            tableView.rowHeight = targetRowHeight
            metricsChanged = true
        }
        if tableView.intercellSpacing != targetSpacing {
            tableView.intercellSpacing = targetSpacing
            metricsChanged = true
        }

        let nextLang = nextConfig.settings.language.resolved
        let languageChanged = (lastAppliedLanguage != nextLang)
        lastAppliedLanguage = nextLang
        BrowserUILanguageStore.shared.sync(nextLang)

        let nextExcludedSet = nextConfig.settings.excludeDirectoriesInFolderSizes
            ? nextConfig.settings.effectiveFolderSizeExcludedDirectories
            : []
        let excludedSetChanged = (excludedFolderSizeNames != nextExcludedSet)
        excludedFolderSizeNames = nextExcludedSet

        // 3. Sync visible columns & header styling without resetting table scroll position, then fit `.name` to viewport.
        syncColumnsIfNeeded(
            columns: nextConfig.columns,
            lang: nextLang,
            languageChanged: languageChanged,
            theme: nextConfig.theme,
            isPaneActive: nextConfig.isActivePane,
            sortDescriptor: nextConfig.sortDescriptor,
            force: isInitialMount
        )
        fitNameColumnToViewport()

        // 4. Differential Row & Cell Update
        let nextURLs = nextConfig.items.map(\.url)
        let directoryChanged = (currentDirectoryURL != nextConfig.directoryURL)
        currentDirectoryURL = nextConfig.directoryURL

        let themeChanged = (prevConfig.theme != nextConfig.theme)
        if !isInitialMount && !directoryChanged && !metricsChanged && displayedURLs == nextURLs {
            // Fast 120Hz Path: Same ordered rows (e.g. async `folderSizes` streamed in, `gitStatus` arrived,
            // `cutState` toggled, `isActivePane` changed, `language` toggled, `theme` switched, or `inlineRenameTargetURL` changed).
            // Update ONLY visible / materialized rows in-place — zero scroll reset, zero selection flicker, active rename preserved!
            displayedItems = nextConfig.items
            if languageChanged || excludedSetChanged || themeChanged {
                refreshAllMaterializedRows()
            } else {
                refreshVisibleRowsInPlace(
                    previousRenameURL: lastRenameTargetURL,
                    nextRenameURL: nextConfig.inlineRenameTargetURL
                )
            }
            syncSelectionIfNeeded(selectedURLs: nextConfig.selectedURLs)
        } else {
            let wasPreviouslyEmpty = displayedURLs.isEmpty
            let savedScrollOrigin = scrollView.contentView.bounds.origin
            displayedItems = nextConfig.items
            displayedURLs = nextURLs

            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0.0
            tableView.reloadData()
            NSAnimationContext.endGrouping()

            syncSelectionIfNeeded(selectedURLs: nextConfig.selectedURLs)

            let minScrollY = topHeaderScrollOriginY()
            if directoryChanged || isInitialMount || (wasPreviouslyEmpty && !nextURLs.isEmpty) {
                // Anchor scrollView at `-topInset` (`-26pt`) so Row 0 is completely visible below `NSTableHeaderView`!
                scrollView.contentView.scroll(to: NSPoint(x: 0.0, y: minScrollY))
                scrollView.reflectScrolledClipView(scrollView.contentView)

                if let scrollTarget = nextConfig.scrollToURL ?? nextConfig.focusedURL ?? nextConfig.selectedURLs.first,
                   let idx = displayedURLs.firstIndex(of: scrollTarget),
                   idx > 0 {
                    tableView.scrollRowToVisible(idx)
                }
            } else {
                // Preserve exact scroll offset across sort/filter/FSEvents reloads (clamping down to `minScrollY = -topInset`).
                let maxScrollY = max(minScrollY, tableView.bounds.height - scrollView.contentView.bounds.height)
                let clampedOrigin = NSPoint(
                    x: savedScrollOrigin.x,
                    y: min(maxScrollY, max(minScrollY, savedScrollOrigin.y))
                )
                scrollView.contentView.scroll(to: clampedOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        // 5. Honor explicit `configuration.scrollToURL` requests (`Backspace` parent auto-scroll, Reveal in Finder, etc.).
        if let scrollToURL = nextConfig.scrollToURL,
           scrollToURL != lastAppliedScrollToURL,
           let rowIdx = displayedURLs.firstIndex(of: scrollToURL) {
            lastAppliedScrollToURL = scrollToURL
            if rowIdx == 0 {
                scrollView.contentView.scroll(to: NSPoint(x: 0.0, y: topHeaderScrollOriginY()))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else {
                tableView.scrollRowToVisible(rowIdx)
            }
        } else if nextConfig.scrollToURL == nil {
            lastAppliedScrollToURL = nil
        }

        // 6. Scroll to newly requested inline rename target & begin stem editing if just triggered.
        if let renameURL = nextConfig.inlineRenameTargetURL,
           renameURL != lastRenameTargetURL,
           let rowIdx = displayedURLs.firstIndex(of: renameURL) {
            tableView.scrollRowToVisible(rowIdx)
            refreshSingleRow(at: rowIdx)
        }
        lastRenameTargetURL = nextConfig.inlineRenameTargetURL

        // 7. Reclaim keyboard focus when pane transitions to active and no text field is editing.
        if nextConfig.isActivePane && !prevConfig.isActivePane && nextConfig.inlineRenameTargetURL == nil && nextConfig.inlineFilterText.isEmpty {
            if let win = view.window, !(win.firstResponder is NSTextView) {
                win.makeFirstResponder(tableView)
            }
        }
    }

    private func refreshVisibleRowsInPlace(previousRenameURL: URL?, nextRenameURL: URL?) {
        guard tableView.numberOfRows > 0 else { return }
        var indicesToRefresh = IndexSet()
        let visRange = tableView.rows(in: tableView.visibleRect)
        if visRange.length > 0 {
            let lower = max(0, visRange.location)
            let upper = min(displayedItems.count, visRange.location + visRange.length)
            if lower < upper {
                indicesToRefresh.insert(integersIn: lower..<upper)
            }
        }
        if let previousRenameURL, let prevIdx = displayedURLs.firstIndex(of: previousRenameURL) {
            indicesToRefresh.insert(prevIdx)
        }
        if let nextRenameURL, let nextIdx = displayedURLs.firstIndex(of: nextRenameURL) {
            indicesToRefresh.insert(nextIdx)
        }

        for rowIdx in indicesToRefresh {
            refreshSingleRow(at: rowIdx)
        }
    }

    private func refreshAllMaterializedRows() {
        guard tableView.numberOfRows > 0 else { return }
        var refreshed = IndexSet()
        tableView.enumerateAvailableRowViews { [weak self] _, rowIdx in
            guard let self else { return }
            refreshed.insert(rowIdx)
            self.refreshSingleRow(at: rowIdx)
        }
        let visRange = tableView.rows(in: tableView.visibleRect)
        if visRange.length > 0 {
            let lower = max(0, visRange.location)
            let upper = min(displayedItems.count, visRange.location + visRange.length)
            if lower < upper {
                for rowIdx in lower..<upper where !refreshed.contains(rowIdx) {
                    refreshSingleRow(at: rowIdx)
                }
            }
        }
    }

    private func refreshSingleRow(at rowIdx: Int) {
        guard rowIdx >= 0, rowIdx < displayedItems.count else { return }
        let item = displayedItems[rowIdx]
        guard let rowView = tableView.rowView(atRow: rowIdx, makeIfNecessary: false) as? DetailsTableRowView else {
            return
        }
        configureRowView(rowView, item: item, rowIndex: rowIdx)
        for (colIdx, tableColumn) in tableView.tableColumns.enumerated() {
            guard let colID = DetailColumnID(rawValue: tableColumn.identifier.rawValue),
                  let cellView = tableView.view(atColumn: colIdx, row: rowIdx, makeIfNecessary: false) else {
                continue
            }
            configureExistingCell(cellView, for: colID, item: item)
        }
    }

    // MARK: - Column Configuration, Reordering, Resizing & Auto-Fit

    private func syncColumnsIfNeeded(
        columns: [DetailColumnConfig],
        lang: AppLanguage,
        languageChanged: Bool,
        theme: ThemePalette,
        isPaneActive: Bool,
        sortDescriptor: FileSortDescriptor,
        force: Bool
    ) {
        let visibleConfigs = columns.filter(\.isVisible)
        let currentIDs = tableView.tableColumns.compactMap { DetailColumnID(rawValue: $0.identifier.rawValue) }
        let desiredIDs = visibleConfigs.map(\.id)

        isProgrammaticColumnSync = true
        defer { isProgrammaticColumnSync = false }

        if force || currentIDs != desiredIDs {
            for existing in Array(tableView.tableColumns) {
                tableView.removeTableColumn(existing)
            }
            for colConfig in visibleConfigs {
                let localizedTitle = colConfig.id.localizedTitle(lang)
                let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(colConfig.id.rawValue))
                tc.title = localizedTitle
                tc.width = colConfig.width
                tc.minWidth = colConfig.minWidth
                tc.maxWidth = colConfig.maxWidth
                tc.resizingMask = (colConfig.id == .name) ? [.userResizingMask, .autoresizingMask] : .userResizingMask

                let headerCell = DetailsTableHeaderCell(textCell: localizedTitle)
                headerCell.columnID = colConfig.id
                headerCell.theme = theme
                headerCell.isPaneActive = isPaneActive
                headerCell.sortDescriptor = sortDescriptor
                tc.headerCell = headerCell

                if let sortField = colConfig.id.sortField {
                    tc.sortDescriptorPrototype = NSSortDescriptor(key: sortField.rawValue, ascending: true)
                }
                tableView.addTableColumn(tc)
            }
        } else {
            for (idx, colConfig) in visibleConfigs.enumerated() where idx < tableView.tableColumns.count {
                let tc = tableView.tableColumns[idx]
                let localizedTitle = colConfig.id.localizedTitle(lang)
                if languageChanged || tc.title != localizedTitle || tc.headerCell.stringValue != localizedTitle {
                    tc.title = localizedTitle
                    tc.headerCell.stringValue = localizedTitle
                }
                let skipAutoFittedName = (colConfig.id == .name
                    && !userManuallyResizedNameInCurrentViewport
                    && scrollView.contentView.bounds.width > 60.0)
                if !skipAutoFittedName && abs(tc.width - colConfig.width) > 1.0 {
                    tc.width = colConfig.width
                }
                tc.minWidth = colConfig.minWidth
                tc.maxWidth = colConfig.maxWidth
                if let headerCell = tc.headerCell as? DetailsTableHeaderCell {
                    headerCell.theme = theme
                    headerCell.isPaneActive = isPaneActive
                    headerCell.sortDescriptor = sortDescriptor
                }
            }
        }
        tableView.headerView?.needsDisplay = true
        headerView.needsDisplay = true
    }

    private func fitNameColumnToViewport() {
        guard !userManuallyResizedNameInCurrentViewport else { return }
        let viewportWidth = scrollView.contentView.bounds.width
        guard viewportWidth > 60.0 else { return }
        guard let nameColumn = tableView.tableColumns.first(where: {
            $0.identifier.rawValue == DetailColumnID.name.rawValue
        }) else {
            return
        }

        let spacing = tableView.intercellSpacing.width
        var otherVisibleColumnsWidth: CGFloat = 0.0
        for col in tableView.tableColumns where col !== nameColumn {
            otherVisibleColumnsWidth += col.width + spacing
        }

        let targetNameWidth = min(
            nameColumn.maxWidth,
            max(165.0, floor(viewportWidth - otherVisibleColumnsWidth - spacing))
        )
        guard abs(nameColumn.width - targetNameWidth) > 0.5 else { return }

        isProgrammaticColumnSync = true
        nameColumn.width = targetNameWidth
        isProgrammaticColumnSync = false
        headerView.needsDisplay = true
    }

    @objc private func handleColumnDidResize(_ notification: Notification) {
        guard !isProgrammaticColumnSync else { return }
        if let resizedCol = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
           resizedCol.identifier.rawValue == DetailColumnID.name.rawValue {
            userManuallyResizedNameInCurrentViewport = true
        }
        emitColumnsChangeFromTable()
    }

    @objc private func handleColumnDidMove(_ notification: Notification) {
        guard !isProgrammaticColumnSync else { return }
        emitColumnsChangeFromTable()
    }

    private func emitColumnsChangeFromTable() {
        var byID = Dictionary(uniqueKeysWithValues: configuration.columns.map { ($0.id, $0) })
        let savedNameWidth = byID[.name]?.width
        var ordered: [DetailColumnConfig] = []

        for tc in tableView.tableColumns {
            guard let id = DetailColumnID(rawValue: tc.identifier.rawValue),
                  var cfg = byID.removeValue(forKey: id) else { continue }
            if id == .name && !userManuallyResizedNameInCurrentViewport, let savedNameWidth {
                cfg.width = savedNameWidth
            } else {
                cfg.width = round(tc.width)
            }
            cfg.isVisible = true
            ordered.append(cfg)
        }
        // Preserve hidden columns in their existing relative order.
        for cfg in configuration.columns where byID[cfg.id] != nil {
            ordered.append(cfg)
        }

        if ordered != configuration.columns {
            callbacks.onColumnsChange(ordered)
        }
    }

    func autoFitColumn(at columnIndex: Int) {
        guard columnIndex >= 0, columnIndex < tableView.tableColumns.count else { return }
        let tc = tableView.tableColumns[columnIndex]
        guard let colID = DetailColumnID(rawValue: tc.identifier.rawValue) else { return }
        if colID == .name {
            userManuallyResizedNameInCurrentViewport = true
        }

        let lang = configuration.settings.language.resolved
        let sampleItems = Array(displayedItems.prefix(250))
        var widest: CGFloat = (colID.localizedTitle(lang) as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium)]
        ).width + 28.0

        for item in sampleItems {
            let w = measuredWidth(for: item, columnID: colID)
            if w > widest { widest = w }
        }

        let clamped = min(tc.maxWidth, max(tc.minWidth, ceil(widest)))
        isProgrammaticColumnSync = true
        tc.width = clamped
        isProgrammaticColumnSync = false
        emitColumnsChangeFromTable()
    }

    private func measuredWidth(for item: FileItem, columnID: DetailColumnID) -> CGFloat {
        let density = configuration.rowDensity
        let lang = configuration.settings.language.resolved
        switch columnID {
        case .name:
            let textW = (item.name as NSString).size(
                withAttributes: [.font: ThemeTokens.primaryFont(density: density)]
            ).width
            let tagsW = item.finderTags.isEmpty ? 0.0 : CGFloat(min(4, item.finderTags.count) * 9 + 8)
            return density.iconSize + textW + tagsW + 30.0
        case .size:
            let text: String
            if item.isDirectory && !item.isPackage {
                if let logical = configuration.folderSizes[item.url]?.logicalBytes {
                    text = ByteSizeFormatter.format(logical)
                } else if excludedFolderSizeNames.contains(item.name) {
                    text = L10n.tr(lang, zh: "已跳过", en: "Skipped")
                } else {
                    text = "—"
                }
            } else {
                text = ByteSizeFormatter.format(item.logicalSize)
            }
            return (text as NSString).size(
                withAttributes: [.font: ThemeTokens.tabularMetadataFont(density: density)]
            ).width + 26.0
        case .dateModified:
            let text = TabularDateFormatter.compactString(for: item.modificationDate, lang: lang)
            return (text as NSString).size(
                withAttributes: [.font: ThemeTokens.tabularMetadataFont(density: density)]
            ).width + 20.0
        case .dateCreated:
            let text = TabularDateFormatter.compactString(for: item.creationDate, lang: lang)
            return (text as NSString).size(
                withAttributes: [.font: ThemeTokens.tabularMetadataFont(density: density)]
            ).width + 20.0
        case .kind:
            return (item.localizedKindDescription(lang) as NSString).size(
                withAttributes: [.font: NSFont.systemFont(ofSize: density.metadataFontSize)]
            ).width + 20.0
        case .permissions:
            let text = "\(item.permissions.symbolicString(isDirectory: item.isDirectory, isSymlink: item.isSymlink)) \(item.permissions.octalString)"
            return (text as NSString).size(
                withAttributes: [.font: ThemeTokens.monoCodeFont(size: density.metadataFontSize - 0.5)]
            ).width + 20.0
        case .gitStatus:
            return 52.0
        case .tags:
            let text = item.finderTags.map { $0.localizedDisplayName(lang) }.joined(separator: ", ")
            return (text as NSString).size(
                withAttributes: [.font: NSFont.systemFont(ofSize: density.metadataFontSize)]
            ).width + 40.0
        }
    }

    // MARK: - Table Header Context `NSMenu` (Optional Columns Toggle & `Folders Always on Top`)

    @MainActor
    private final class HeaderMenuClosureTarget: NSObject {
        private var handlers: [Int: @MainActor () -> Void] = [:]
        private var nextTag = 1

        func bind(_ item: NSMenuItem, handler: @escaping @MainActor () -> Void) {
            let tag = nextTag
            nextTag += 1
            handlers[tag] = handler
            item.tag = tag
            item.target = self
            item.action = #selector(invoke(_:))
        }

        @objc private func invoke(_ sender: NSMenuItem) {
            handlers[sender.tag]?()
        }
    }

    func buildHeaderContextMenu() -> NSMenu {
        let lang = configuration.settings.language.resolved
        let menu = NSMenu(title: L10n.tr(lang, zh: "显示列", en: "Columns"))
        menu.autoenablesItems = false
        let target = HeaderMenuClosureTarget()
        objc_setAssociatedObject(menu, &Self.headerMenuTargetKey, target, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let byID = Dictionary(uniqueKeysWithValues: configuration.columns.map { ($0.id, $0) })
        for colID in DetailColumnID.allCases {
            let isVisible = byID[colID]?.isVisible ?? (colID == .name)
            let item = NSMenuItem(title: colID.localizedTitle(lang), action: nil, keyEquivalent: "")
            item.state = isVisible ? .on : .off
            item.isEnabled = (colID != .name)
            target.bind(item) { [weak self] in
                guard let self else { return }
                var updated = self.configuration.columns
                if let idx = updated.firstIndex(where: { $0.id == colID }) {
                    updated[idx].isVisible.toggle()
                } else {
                    let defWidth = DetailColumnConfig.defaultColumns.first(where: { $0.id == colID })?.width ?? 110
                    updated.append(DetailColumnConfig(id: colID, width: defWidth, isVisible: true))
                }
                self.callbacks.onColumnsChange(updated)
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let foldersFirstItem = NSMenuItem(
            title: L10n.tr(lang, zh: "文件夹始终置顶", en: "Folders Always on Top"),
            action: nil,
            keyEquivalent: ""
        )
        foldersFirstItem.state = configuration.sortDescriptor.foldersFirst ? .on : .off
        target.bind(foldersFirstItem) { [weak self] in
            guard let self else { return }
            var desc = self.configuration.sortDescriptor
            desc.foldersFirst.toggle()
            self.callbacks.onSortChange(desc)
        }
        menu.addItem(foldersFirstItem)

        let autoFitAllItem = NSMenuItem(
            title: L10n.tr(lang, zh: "自动适配列宽", en: "Auto-Fit Columns"),
            action: nil,
            keyEquivalent: ""
        )
        target.bind(autoFitAllItem) { [weak self] in
            guard let self else { return }
            for idx in 0..<self.tableView.tableColumns.count {
                self.autoFitColumn(at: idx)
            }
        }
        menu.addItem(autoFitAllItem)

        return menu
    }

    // MARK: - Selection Sync & Pane Activation

    func notifyPaneActivated() {
        if !configuration.isActivePane {
            callbacks.onActivatePane()
        }
    }

    private func syncSelectionIfNeeded(selectedURLs: Set<URL>) {
        var desiredIndices = IndexSet()
        if !selectedURLs.isEmpty {
            for (idx, url) in displayedURLs.enumerated() where selectedURLs.contains(url) {
                desiredIndices.insert(idx)
            }
        }
        if tableView.selectedRowIndexes != desiredIndices {
            isProgrammaticSelectionSync = true
            tableView.selectRowIndexes(desiredIndices, byExtendingSelection: false)
            isProgrammaticSelectionSync = false
        }
    }

    func selectedFileItems() -> [FileItem] {
        tableView.selectedRowIndexes.compactMap { idx in
            (idx >= 0 && idx < displayedItems.count) ? displayedItems[idx] : nil
        }
    }

    // MARK: - Keyboard, Double-Click & Right-Click Context Menu

    func handleKeyDown(_ event: NSEvent) -> Bool {
        BrowserKeyRouter.handleKeyDown(
            event: event,
            configuration: configuration,
            selectedItems: selectedFileItems(),
            callbacks: callbacks,
            onSelectAll: { [weak self] in
                guard let self else { return }
                self.tableView.selectAll(nil)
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

        // Intercept browser-scoped Cmd chords before main menu swallows or beeps on them.
        if flags.contains(.command) && (isReturn || isBackspace || isUpOrDown) {
            return handleKeyDown(event)
        }
        return false
    }

    @objc private func handleTableDoubleClick(_ sender: Any?) {
        notifyPaneActivated()
        let clicked = tableView.clickedRow
        guard clicked >= 0, clicked < displayedItems.count else { return }
        handleOpenClickedRow(clicked, modifierFlags: NSApp.currentEvent?.modifierFlags ?? [])
    }

    func handleOpenClickedRow(_ clickedRow: Int, modifierFlags: NSEvent.ModifierFlags) {
        guard clickedRow >= 0, clickedRow < displayedItems.count else { return }
        let itemsToOpen: [FileItem]
        if tableView.selectedRowIndexes.contains(clickedRow) {
            let sel = selectedFileItems()
            itemsToOpen = sel.isEmpty ? [displayedItems[clickedRow]] : sel
        } else {
            itemsToOpen = [displayedItems[clickedRow]]
        }
        let openInNewTab = modifierFlags.contains(.command)
        BrowserKeyRouter.triggerOpenOrEnter(items: itemsToOpen, inNewTab: openInNewTab, callbacks: callbacks)
    }

    func buildContextMenu(forClickedRow clickedRow: Int) -> NSMenu {
        let targets: [FileItem]
        if clickedRow >= 0 && clickedRow < displayedItems.count {
            if tableView.selectedRowIndexes.contains(clickedRow) {
                targets = selectedFileItems()
            } else {
                tableView.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
                targets = [displayedItems[clickedRow]]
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

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedItems.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowID = NSUserInterfaceItemIdentifier("FPDetailsRowView")
        let rowView = (tableView.makeView(withIdentifier: rowID, owner: nil) as? DetailsTableRowView)
            ?? {
                let rv = DetailsTableRowView()
                rv.identifier = rowID
                return rv
            }()

        if row >= 0 && row < displayedItems.count {
            configureRowView(rowView, item: displayedItems[row], rowIndex: row)
        }
        return rowView
    }

    private func configureRowView(_ rowView: DetailsTableRowView, item: FileItem, rowIndex: Int) {
        rowView.theme = configuration.theme
        rowView.isPaneActive = configuration.isActivePane
        rowView.showAlternateStripe = configuration.settings.showAlternatingRowStripes
        rowView.rowIndex = rowIndex
        rowView.isHovered = (tableView.hoveredRow == rowIndex)
        rowView.alphaValue = item.isCutPending ? CGFloat(configuration.theme.cutPendingAlpha) : 1.0
        rowView.needsDisplay = true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn,
              row >= 0,
              row < displayedItems.count,
              let colID = DetailColumnID(rawValue: tableColumn.identifier.rawValue) else {
            return nil
        }

        let item = displayedItems[row]
        switch colID {
        case .name:
            let cell = (tableView.makeView(withIdentifier: NameTableCellView.reuseID, owner: nil) as? NameTableCellView)
                ?? {
                    let c = NameTableCellView(frame: .zero)
                    c.identifier = NameTableCellView.reuseID
                    return c
                }()
            configureExistingCell(cell, for: .name, item: item)
            return cell

        case .size:
            let cell = (tableView.makeView(withIdentifier: SizeTableCellView.reuseID, owner: nil) as? SizeTableCellView)
                ?? {
                    let c = SizeTableCellView(frame: .zero)
                    c.identifier = SizeTableCellView.reuseID
                    return c
                }()
            configureExistingCell(cell, for: .size, item: item)
            return cell

        case .gitStatus:
            let cell = (tableView.makeView(withIdentifier: GitStatusTableCellView.reuseID, owner: nil) as? GitStatusTableCellView)
                ?? {
                    let c = GitStatusTableCellView(frame: .zero)
                    c.identifier = GitStatusTableCellView.reuseID
                    return c
                }()
            configureExistingCell(cell, for: .gitStatus, item: item)
            return cell

        case .tags:
            let cell = (tableView.makeView(withIdentifier: TagsTableCellView.reuseID, owner: nil) as? TagsTableCellView)
                ?? {
                    let c = TagsTableCellView(frame: .zero)
                    c.identifier = TagsTableCellView.reuseID
                    return c
                }()
            configureExistingCell(cell, for: .tags, item: item)
            return cell

        case .dateModified, .dateCreated, .kind, .permissions:
            let reuse = MetadataTextTableCellView.reuseID(for: colID)
            let cell = (tableView.makeView(withIdentifier: reuse, owner: nil) as? MetadataTextTableCellView)
                ?? {
                    let c = MetadataTextTableCellView(frame: .zero)
                    c.identifier = reuse
                    return c
                }()
            configureExistingCell(cell, for: colID, item: item)
            return cell
        }
    }

    private func configureExistingCell(_ view: NSView, for colID: DetailColumnID, item: FileItem) {
        let density = configuration.rowDensity
        let theme = configuration.theme
        let lang = configuration.settings.language.resolved

        switch colID {
        case .name:
            guard let cell = view as? NameTableCellView else { return }
            let isRenaming = (configuration.inlineRenameTargetURL == item.url)
            cell.configure(
                item: item,
                density: density,
                theme: theme,
                showExtension: configuration.settings.showFileExtensions,
                isRenaming: isRenaming,
                onRenameCommit: { [weak self] url, newName in
                    guard let self else { return }
                    self.callbacks.onInlineRenameCommit(url, newName)
                    self.view.window?.makeFirstResponder(self.tableView)
                },
                onRenameCancel: { [weak self] in
                    guard let self else { return }
                    self.callbacks.onInlineRenameCancel()
                    self.view.window?.makeFirstResponder(self.tableView)
                }
            )

        case .size:
            guard let cell = view as? SizeTableCellView else { return }
            let isExcludedFolder = (item.isDirectory && !item.isPackage && excludedFolderSizeNames.contains(item.name))
            cell.configure(
                item: item,
                folderSizeState: configuration.folderSizes[item.url],
                isExcludedFromFolderSize: isExcludedFolder,
                lang: lang,
                effectiveMaxSiblingBytes: effectiveMaxSiblingBytes,
                showInlineBars: configuration.settings.showInlineFolderSizeBars,
                logarithmicBars: configuration.settings.logarithmicFolderSizeBars,
                density: density,
                theme: theme
            )

        case .dateModified:
            guard let cell = view as? MetadataTextTableCellView else { return }
            cell.configure(
                text: TabularDateFormatter.compactString(for: item.modificationDate, lang: lang),
                font: ThemeTokens.tabularMetadataFont(density: density),
                color: theme.textSecondary.nsColor
            )

        case .dateCreated:
            guard let cell = view as? MetadataTextTableCellView else { return }
            cell.configure(
                text: TabularDateFormatter.compactString(for: item.creationDate, lang: lang),
                font: ThemeTokens.tabularMetadataFont(density: density),
                color: theme.textSecondary.nsColor
            )

        case .kind:
            guard let cell = view as? MetadataTextTableCellView else { return }
            cell.configure(
                text: item.localizedKindDescription(lang),
                font: NSFont.systemFont(ofSize: density.metadataFontSize, weight: .regular),
                color: theme.textSecondary.nsColor
            )

        case .permissions:
            guard let cell = view as? MetadataTextTableCellView else { return }
            let permText = "\(item.permissions.symbolicString(isDirectory: item.isDirectory, isSymlink: item.isSymlink)) \(item.permissions.octalString)"
            cell.configure(
                text: permText,
                font: ThemeTokens.monoCodeFont(size: density.metadataFontSize - 0.5),
                color: theme.textSecondary.nsColor
            )

        case .gitStatus:
            guard let cell = view as? GitStatusTableCellView else { return }
            cell.configure(
                status: item.gitStatus,
                theme: theme,
                showGitBadges: configuration.settings.showGitStatusBadges
            )

        case .tags:
            guard let cell = view as? TagsTableCellView else { return }
            cell.configure(tags: item.finderTags, lang: lang, density: density, theme: theme)
        }
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        notifyPaneActivated()
        guard let colID = DetailColumnID(rawValue: tableColumn.identifier.rawValue),
              let sortField = colID.sortField else {
            return
        }
        let nextSort = configuration.sortDescriptor.toggled(for: sortField)
        callbacks.onSortChange(nextSort)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelectionSync else { return }
        let selectedItems = selectedFileItems()
        let selectedSet = Set(selectedItems.map(\.url))
        let focused: URL? = {
            let lastRow = tableView.selectedRow
            if lastRow >= 0 && lastRow < displayedItems.count {
                return displayedItems[lastRow].url
            }
            return selectedItems.first?.url
        }()
        QuickLookPanelBridge.shared.update(urls: selectedItems.map(\.url))
        callbacks.onSelectionChange(selectedSet, focused)
    }

    // MARK: - Drag & Drop (`NSPasteboard` File URLs Out & Folder/Pane Drop In)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row >= 0, row < displayedItems.count else { return nil }
        return BrowserDragDropHelper.pasteboardWriter(for: displayedItems[row].url)
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        if dropOperation == .on,
           row >= 0,
           row < displayedItems.count,
           displayedItems[row].isDirectory,
           !displayedItems[row].isPackage {
            guard let validated = BrowserDragDropHelper.validateDrop(
                draggingInfo: info,
                targetDirectory: displayedItems[row].url
            ) else {
                return []
            }
            return validated.operation
        }

        // Redirect drops between rows or onto file rows / background canvas to `configuration.directoryURL`.
        tableView.setDropRow(-1, dropOperation: .on)
        guard let validated = BrowserDragDropHelper.validateDrop(
            draggingInfo: info,
            targetDirectory: configuration.directoryURL
        ) else {
            return []
        }
        return validated.operation
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        notifyPaneActivated()
        let targetDir: URL
        if dropOperation == .on,
           row >= 0,
           row < displayedItems.count,
           displayedItems[row].isDirectory,
           !displayedItems[row].isPackage {
            targetDir = displayedItems[row].url
        } else {
            targetDir = configuration.directoryURL
        }

        guard let validated = BrowserDragDropHelper.validateDrop(
            draggingInfo: info,
            targetDirectory: targetDir
        ) else {
            return false
        }

        callbacks.onDropURLs(validated.urls, targetDir, validated.copyInsteadOfMove)
        return true
    }
}
