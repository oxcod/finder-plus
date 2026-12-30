import AppKit
import Darwin
import Foundation
import ObjectiveC
import UniformTypeIdentifiers
import FinderPlusCore

// MARK: - FinderTag Localized Display Helper

extension FinderTag {
    func localizedDisplayName(_ lang: AppLanguage) -> String {
        guard color != .none else { return name }
        if name.caseInsensitiveCompare(color.displayName) == .orderedSame
            || name == color.localizedName(.chineseSimplified) {
            return color.localizedName(lang)
        }
        return name
    }
}

// MARK: - 120Hz Cached Tabular Date Formatter

@MainActor
enum TabularDateFormatter {
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm"
        return df
    }()

    private static let sameYearEnFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "MMM dd, HH:mm"
        return df
    }()

    private static let sameYearZhFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "MM月dd日 HH:mm"
        return df
    }()

    private static let fullCompactFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    private static let inspectorFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    static func compactString(for date: Date, lang: AppLanguage = .chineseSimplified) -> String {
        if date == .distantPast || date == .distantFuture {
            return "—"
        }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            let t = timeFormatter.string(from: date)
            return L10n.tr(lang, zh: "今天 \(t)", en: "Today, \(t)")
        }
        if calendar.isDateInYesterday(date) {
            let t = timeFormatter.string(from: date)
            return L10n.tr(lang, zh: "昨天 \(t)", en: "Yesterday, \(t)")
        }
        let nowYear = calendar.component(.year, from: Date())
        let dateYear = calendar.component(.year, from: date)
        if nowYear == dateYear {
            return lang.isChinese
                ? sameYearZhFormatter.string(from: date)
                : sameYearEnFormatter.string(from: date)
        }
        return fullCompactFormatter.string(from: date)
    }

    static func inspectorString(for date: Date) -> String {
        if date == .distantPast || date == .distantFuture {
            return "—"
        }
        return inspectorFormatter.string(from: date)
    }
}

// MARK: - Git Status Display Styling

enum BrowserGitBadgeStyle {
    struct BadgeSpec {
        let text: String
        let foreground: NSColor
        let background: NSColor
    }

    static func spec(for status: GitFileStatus, theme: ThemePalette) -> BadgeSpec? {
        let fg: RGBAColor
        let label: String
        switch status {
        case .modified:
            label = "M"
            fg = theme.statusGitModified
        case .added:
            label = "A"
            fg = theme.statusGitAdded
        case .untracked:
            label = "?"
            fg = theme.statusGitAdded
        case .renamed:
            label = "R"
            fg = theme.accentPrimary
        case .staged:
            label = "•"
            fg = theme.statusGitAdded
        case .deleted:
            label = "D"
            fg = theme.statusDestructive
        case .conflicted:
            label = "!"
            fg = theme.statusDestructive
        case .ignored, .unmodified:
            return nil
        }
        let bg = RGBAColor(
            red: fg.red,
            green: fg.green,
            blue: fg.blue,
            alpha: theme.isDark ? 0.18 : 0.14
        )
        return BadgeSpec(text: label, foreground: fg.nsColor, background: bg.nsColor)
    }
}

// MARK: - Lightweight Custom AppKit Badge & Icon Views (Zero Subview Overhead)

/// Draws crisp `6pt` Finder color tag dots without allocating subviews per tag.
final class FinderTagDotsView: NSView {
    var tags: [FinderTag] = [] {
        didSet {
            if oldValue != tags {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }

    var dotDiameter: CGFloat = 6.0
    var dotSpacing: CGFloat = 3.0
    var maxVisibleDots: Int = 4

    override var intrinsicContentSize: NSSize {
        let count = min(tags.count, maxVisibleDots)
        guard count > 0 else { return .zero }
        let width = CGFloat(count) * dotDiameter + CGFloat(max(0, count - 1)) * dotSpacing
        return NSSize(width: width, height: dotDiameter + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        let visible = tags.prefix(maxVisibleDots)
        guard !visible.isEmpty else { return }

        let count = visible.count
        let totalW = CGFloat(count) * dotDiameter + CGFloat(max(0, count - 1)) * dotSpacing
        var x = max(0, (bounds.width - totalW) * 0.5)
        let y = (bounds.height - dotDiameter) * 0.5

        for tag in visible {
            let rect = NSRect(x: x, y: y, width: dotDiameter, height: dotDiameter)
            let path = NSBezierPath(ovalIn: rect)
            RGBAColor(hex: tag.color.dotHex).nsColor.setFill()
            path.fill()

            NSColor.black.withAlphaComponent(0.22).setStroke()
            path.lineWidth = 0.5
            path.stroke()
            x += dotDiameter + dotSpacing
        }
    }
}

/// Draws a colored Git status pill (`M` / `A` / `?` / `R` / `•` / `D` / `!`) with zero italic and zero negative tracking.
final class GitStatusPillView: NSView {
    private var badgeSpec: BrowserGitBadgeStyle.BadgeSpec?

    func configure(status: GitFileStatus, theme: ThemePalette, enabled: Bool = true) {
        let nextSpec = enabled ? BrowserGitBadgeStyle.spec(for: status, theme: theme) : nil
        badgeSpec = nextSpec
        isHidden = (nextSpec == nil)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        badgeSpec == nil ? .zero : NSSize(width: 20, height: 15)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let spec = badgeSpec else { return }
        let pillWidth: CGFloat = min(bounds.width, 20)
        let pillHeight: CGFloat = min(bounds.height, 15)
        let pillRect = NSRect(
            x: round((bounds.width - pillWidth) * 0.5),
            y: round((bounds.height - pillHeight) * 0.5),
            width: pillWidth,
            height: pillHeight
        )
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 4.0, yRadius: 4.0)
        spec.background.setFill()
        path.fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: spec.foreground,
            .kern: 0.0
        ]
        let str = spec.text as NSString
        let textSize = str.size(withAttributes: attrs)
        let textOrigin = NSPoint(
            x: pillRect.midX - textSize.width * 0.5,
            y: pillRect.midY - textSize.height * 0.5
        )
        str.draw(at: textOrigin, withAttributes: attrs)
    }
}

/// Crisp aspect-fitted file/folder icon view with automatic bottom-left symlink/alias badge.
final class FileIconImageView: NSView {
    var image: NSImage? {
        didSet { needsDisplay = true }
    }

    var showSymlinkBadge: Bool = false {
        didSet {
            if oldValue != showSymlinkBadge {
                needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        let imgSize = image.size
        var drawRect = bounds
        if imgSize.width > 0 && imgSize.height > 0 {
            let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
            let w = round(imgSize.width * scale)
            let h = round(imgSize.height * scale)
            drawRect = NSRect(
                x: round(bounds.minX + (bounds.width - w) * 0.5),
                y: round(bounds.minY + (bounds.height - h) * 0.5),
                width: w,
                height: h
            )
        }
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)

        if showSymlinkBadge {
            let badgeDim = max(8.0, min(14.0, round(bounds.width * 0.42)))
            let badgeRect = NSRect(
                x: bounds.minX,
                y: isFlipped ? (bounds.maxY - badgeDim) : bounds.minY,
                width: badgeDim,
                height: badgeDim
            )
            let bgPath = NSBezierPath(roundedRect: badgeRect, xRadius: 2.5, yRadius: 2.5)
            NSColor.black.withAlphaComponent(0.72).setFill()
            bgPath.fill()
            NSColor.white.withAlphaComponent(0.35).setStroke()
            bgPath.lineWidth = 0.5
            bgPath.stroke()

            if let arrow = NSImage(systemSymbolName: "arrow.up.forward", accessibilityDescription: "Symlink") {
                let config = NSImage.SymbolConfiguration(pointSize: max(6.5, badgeDim * 0.62), weight: .semibold)
                let tinted = arrow.withSymbolConfiguration(config) ?? arrow
                let inset = badgeRect.insetBy(dx: 1.5, dy: 1.5)
                tinted.isTemplate = false
                NSColor.white.set()
                tinted.draw(in: inset)
            }
        }
    }
}

// MARK: - Smart 4-Stage `F2` / `Cmd+Return` Inline Rename Editor

@MainActor
final class InlineRenameEditorView: NSTextField, NSTextFieldDelegate {
    private var targetItem: FileItem?
    private var nextSelectionStage: RenameSelectionStage = .primaryStem
    private var didFinishSession = false
    private var keyEventMonitor: Any?

    var onCommit: ((URL, String) -> Void)?
    var onCancel: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupAppearance() {
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = true
        focusRingType = .none
        usesSingleLineMode = true
        lineBreakMode = .byClipping
        wantsLayer = true
        layer?.cornerRadius = 4.0
        layer?.borderWidth = 1.0
        delegate = self
    }

    func applyTheme(_ theme: ThemePalette, font: NSFont) {
        self.font = font
        textColor = theme.textPrimary.nsColor
        backgroundColor = theme.surfaceElevated.nsColor
        layer?.borderColor = theme.accentPrimary.nsColor.cgColor
    }

    var activeItemURL: URL? {
        didFinishSession ? nil : targetItem?.url
    }

    func beginEditing(item: FileItem, theme: ThemePalette, font: NSFont) {
        // If already editing this exact URL and first responder is our field editor, preserve live edits!
        if !didFinishSession,
           targetItem?.url == item.url,
           let editor = currentEditor(),
           window?.firstResponder === editor {
            applyTheme(theme, font: font)
            return
        }

        removeMonitor()
        targetItem = item
        didFinishSession = false
        isHidden = false
        applyTheme(theme, font: font)
        stringValue = item.name

        guard let win = window else {
            // Defer activation onto next runloop tick once attached to window.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.didFinishSession, self.targetItem?.url == item.url else { return }
                self.activateFieldEditor(for: item)
            }
            return
        }
        _ = win
        activateFieldEditor(for: item)
    }

    private func activateFieldEditor(for item: FileItem) {
        guard let win = window else { return }
        win.makeFirstResponder(self)
        let selection = FileItem.renameSelection(
            for: stringValue,
            isDirectory: item.isDirectory,
            isPackage: item.isPackage,
            stage: .primaryStem
        )
        nextSelectionStage = selection.nextStage
        if let editor = currentEditor() {
            editor.selectedRange = selection.range
        }
        installMonitor()
    }

    /// Cycles selection through `primaryStem -> baseStem -> fullName -> extensionOnly` when `F2` or `Cmd+Return` is pressed.
    func cycleSelectionStage() {
        guard let item = targetItem, !didFinishSession else { return }
        let selection = FileItem.renameSelection(
            for: stringValue,
            isDirectory: item.isDirectory,
            isPackage: item.isPackage,
            stage: nextSelectionStage
        )
        nextSelectionStage = selection.nextStage
        if let editor = currentEditor() {
            editor.selectedRange = selection.range
        }
    }

    func commitEditing() {
        guard !didFinishSession, let item = targetItem else { return }
        didFinishSession = true
        removeMonitor()
        isHidden = true
        // Preserve legal POSIX/macOS leading and trailing spaces; only strip carriage-return / newline characters.
        let proposed = stringValue.components(separatedBy: .newlines).joined()
        targetItem = nil
        let isInvalidPOSIXEntry = proposed.isEmpty
            || proposed == "."
            || proposed == ".."
            || proposed.contains("/")
            || proposed.contains("\0")
        if isInvalidPOSIXEntry || proposed == item.name {
            onCancel?()
        } else {
            onCommit?(item.url, proposed)
        }
    }

    func cancelEditing(notify: Bool = true) {
        guard !didFinishSession else {
            removeMonitor()
            isHidden = true
            targetItem = nil
            return
        }
        didFinishSession = true
        removeMonitor()
        isHidden = true
        targetItem = nil
        if notify {
            onCancel?()
        }
    }

    private func installMonitor() {
        removeMonitor()
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  !self.didFinishSession,
                  let editor = self.currentEditor(),
                  self.window?.firstResponder === editor else {
                return event
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isF2 = (event.keyCode == 120)
                || (event.specialKey == .f2)
            let isReturn = (event.keyCode == 36 || event.keyCode == 76)

            if isF2 || (isReturn && flags == .command) {
                self.cycleSelectionStage()
                return nil
            }
            if isReturn && flags.intersection([.command, .option, .control]).isEmpty {
                self.commitEditing()
                return nil
            }
            if event.keyCode == 53 { // Escape
                self.cancelEditing(notify: true)
                return nil
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelEditing(notify: true)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !didFinishSession else { return }
        commitEditing()
    }
}

// MARK: - Native Drag & Drop (`NSURL` Pasteboard Interop)

@MainActor
enum BrowserDragDropHelper {
    private struct DragPasteboardSession {
        let pasteboardName: NSPasteboard.Name
        let changeCount: Int
        let urls: [URL]
        let sourceVolumeIDs: [NSObject?]
        var targetVolumeCache: [URL: NSObject?]
    }

    private static var cachedSession: DragPasteboardSession?

    static func pasteboardWriter(for url: URL) -> any NSPasteboardWriting {
        url.standardizedFileURL as NSURL
    }

    static func extractFileURLs(from draggingInfo: NSDraggingInfo) -> [URL] {
        session(for: draggingInfo).urls
    }

    private static func session(for draggingInfo: NSDraggingInfo) -> DragPasteboardSession {
        let pb = draggingInfo.draggingPasteboard
        if let existing = cachedSession,
           existing.pasteboardName == pb.name,
           existing.changeCount == pb.changeCount {
            return existing
        }

        let classes: [AnyClass] = [NSURL.self]
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let urls = ((pb.readObjects(forClasses: classes, options: options) as? [URL]) ?? [])
            .map(\.standardizedFileURL)
        let sourceVols = urls.map(readVolumeIdentifier)
        let fresh = DragPasteboardSession(
            pasteboardName: pb.name,
            changeCount: pb.changeCount,
            urls: urls,
            sourceVolumeIDs: sourceVols,
            targetVolumeCache: [:]
        )
        cachedSession = fresh
        return fresh
    }

    private static func targetVolumeIdentifier(for targetStd: URL, in session: inout DragPasteboardSession) -> NSObject? {
        if let cached = session.targetVolumeCache[targetStd] {
            return cached
        }
        let resolved = readVolumeIdentifier(for: targetStd)
        session.targetVolumeCache[targetStd] = resolved
        cachedSession = session
        return resolved
    }

    private static func readVolumeIdentifier(for url: URL) -> NSObject? {
        let raw = try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        return raw as? NSObject
    }

    /// Determines `.copy` vs `.move` operation (intersected with `draggingSourceOperationMask`),
    /// inspects volume IDs across *all* dragged URLs without repeated disk I/O during `draggingUpdated`,
    /// defaults mixed-volume or unknown-volume drops to `.copy`, and prevents circular / redundant same-folder moves.
    static func validateDrop(
        draggingInfo: NSDraggingInfo,
        targetDirectory: URL
    ) -> (urls: [URL], operation: NSDragOperation, copyInsteadOfMove: Bool)? {
        var dragSession = session(for: draggingInfo)
        let urls = dragSession.urls
        guard !urls.isEmpty else { return nil }

        let sourceMask = draggingInfo.draggingSourceOperationMask
        let allowsCopy = sourceMask.contains(.copy)
        let allowsMove = sourceMask.contains(.move)
        guard allowsCopy || allowsMove else { return nil }

        let targetStd = targetDirectory.standardizedFileURL
        let targetPath = targetStd.path

        // Reject dropping any directory onto itself or one of its own descendants.
        for src in urls {
            let srcPath = src.path
            if targetPath == srcPath || targetPath.hasPrefix(srcPath + "/") {
                return nil
            }
        }

        let targetVol = targetVolumeIdentifier(for: targetStd, in: &dragSession)
        let allOnSameKnownVolume: Bool = {
            guard let targetVol else { return false }
            return dragSession.sourceVolumeIDs.allSatisfy { srcVol in
                guard let srcVol else { return false }
                return srcVol.isEqual(targetVol)
            }
        }()

        let modifiers = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let optionHeld = modifiers.contains(.option)
        let commandHeld = modifiers.contains(.command)

        let prefersCopy: Bool
        if optionHeld {
            prefersCopy = true
        } else if commandHeld {
            prefersCopy = false
        } else {
            // Default macOS/Windows rule: Move only when EVERY dragged item is on the same known volume as target;
            // mixed-volume or unknown-volume drops safely default to Copy.
            prefersCopy = !allOnSameKnownVolume
        }

        // Intersect desired operation strictly with `draggingSourceOperationMask` (never moving a copy-only drag!).
        let copyInsteadOfMove: Bool
        if prefersCopy {
            copyInsteadOfMove = allowsCopy ? true : false
        } else {
            copyInsteadOfMove = allowsMove ? false : true
        }

        // Prevent accidental no-op move when dragging items and dropping back onto their own parent folder
        // (while allowing Option-drag Copy inside the same folder).
        if !copyInsteadOfMove {
            let allAlreadyInTarget = urls.allSatisfy {
                $0.deletingLastPathComponent().standardizedFileURL == targetStd
            }
            if allAlreadyInTarget {
                return nil
            }
        }

        let op: NSDragOperation = copyInsteadOfMove ? .copy : .move
        return (urls, op, copyInsteadOfMove)
    }
}

// MARK: - Unified Keyboard Shortcut Router Across All 3 View Modes

@MainActor
enum BrowserKeyRouter {
    /// Returns `true` when the key event was handled by FinderPlus browser ergonomics.
    static func handleKeyDown(
        event: NSEvent,
        configuration: BrowserPaneConfiguration,
        selectedItems: [FileItem],
        callbacks: BrowserPaneCallbacks,
        onSelectAll: () -> Void,
        onActivateFilter: (_ initialQuery: String) -> Void
    ) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let selectedURLs = selectedItems.map(\.url)
        let keyCode = event.keyCode
        let charsIgnoringMods = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // 1. Escape: Cancel Rename -> Clear Inline Filter -> Cancel Cut
        if keyCode == 53 {
            if configuration.inlineRenameTargetURL != nil {
                callbacks.onInlineRenameCancel()
                return true
            }
            if !configuration.inlineFilterText.isEmpty {
                callbacks.onInlineFilterChange("")
                return true
            }
            callbacks.onCancelCut()
            return true
        }

        // 2. F2 or Cmd+Return -> Start Inline Rename (4-stage smart stem cycle)
        let isF2 = (keyCode == 120) || (event.specialKey == .f2)
        let isReturn = (keyCode == 36 || keyCode == 76)
        if isF2 || (isReturn && flags == [.command]) {
            if let target = configuration.focusedURL ?? selectedItems.first?.url {
                callbacks.onRequestStartInlineRename(target)
                return true
            }
            return false
        }

        // 3. Return / Enter (or Cmd+Down / Cmd+O) -> Open File(s) or Enter Folder (NEVER Rename!)
        if (isReturn && !flags.contains(.command))
            || (isReturn && flags == [.command, .shift])
            || (keyCode == 125 && flags.contains(.command)) // Cmd+Down
            || (charsIgnoringMods == "o" && flags == [.command]) {
            guard !selectedItems.isEmpty else { return true }
            let openInNewTab = flags.contains(.command) && (flags.contains(.shift) || isReturn)
            triggerOpenOrEnter(items: selectedItems, inNewTab: openInNewTab, callbacks: callbacks)
            return true
        }

        // 4. Backspace (unmodified) or Cmd+Up -> Go to Parent Directory
        if (keyCode == 51 && flags.isEmpty)
            || (keyCode == 126 && flags == [.command]) {
            callbacks.onNavigateUp()
            return true
        }

        // 5. Cmd+Option+Backspace or Shift+ForwardDelete -> Permanent Delete
        let isForwardDelete = (keyCode == 117) || (event.specialKey == .deleteForward)
        if (keyCode == 51 && flags == [.command, .option])
            || (isForwardDelete && flags == [.shift]) {
            if !selectedURLs.isEmpty {
                callbacks.onRequestPermanentDelete(selectedURLs)
            }
            return true
        }

        // 6. Cmd+Backspace or ForwardDelete -> Move to Trash
        if (keyCode == 51 && flags == [.command])
            || (isForwardDelete && flags.isEmpty) {
            if !selectedURLs.isEmpty {
                callbacks.onRequestTrash(selectedURLs)
            }
            return true
        }

        // 7. Space -> Toggle QuickLook Preview
        if keyCode == 49 && flags.isEmpty {
            callbacks.onRequestToggleQuickLook()
            return true
        }

        // 8. Command-modified Clipboard & Developer Operations
        if flags.contains(.command) {
            switch charsIgnoringMods {
            case "c" where flags == [.command]:
                if !selectedURLs.isEmpty {
                    callbacks.onClipboardAction(.copy, selectedURLs)
                }
                return true

            case "c" where flags == [.command, .option]:
                let targets = selectedURLs.isEmpty ? [configuration.directoryURL] : selectedURLs
                callbacks.onRequestCopyPath(targets)
                return true

            case "x" where flags == [.command]:
                if !selectedURLs.isEmpty {
                    callbacks.onClipboardAction(.cut, selectedURLs)
                }
                return true

            case "v" where flags == [.command]:
                callbacks.onPasteRequest(configuration.directoryURL, false)
                return true

            case "v" where flags == [.command, .option]:
                callbacks.onPasteRequest(configuration.directoryURL, true)
                return true

            case "d" where flags == [.command]:
                if !selectedURLs.isEmpty {
                    callbacks.onRequestDuplicate(selectedURLs)
                }
                return true

            case "a" where flags == [.command]:
                onSelectAll()
                return true

            case "n" where flags == [.command, .shift]:
                callbacks.onRequestNewFolder(configuration.directoryURL)
                return true

            case "n" where flags == [.command, .option]:
                callbacks.onRequestNewFile(configuration.directoryURL, NewFileTemplate.builtInTemplates.first)
                return true

            case "r" where flags == [.command, .shift]:
                if !selectedItems.isEmpty {
                    callbacks.onRequestBatchRename(selectedItems)
                }
                return true

            case "b" where flags == [.command, .shift]:
                if !selectedURLs.isEmpty {
                    callbacks.onStageToShelf(selectedURLs)
                }
                return true

            case "m" where flags == [.command, .shift]:
                let termDir: URL = {
                    if selectedItems.count == 1, let first = selectedItems.first, first.isDirectory && !first.isPackage {
                        return first.url
                    }
                    return configuration.directoryURL
                }()
                callbacks.onRequestOpenInTerminal(termDir, nil)
                return true

            case "e" where flags == [.command, .shift]:
                let target = selectedItems.first?.url ?? configuration.directoryURL
                callbacks.onRequestOpenInEditor(target, nil)
                return true

            case "i" where flags == [.command]:
                let infoTargets = selectedItems.isEmpty
                    ? [FileItem(url: configuration.directoryURL, isDirectory: true)]
                    : selectedItems
                callbacks.onRequestShowInfo(infoTargets)
                return true

            default:
                return false
            }
        }

        // 9. `/` or Printable Filter Characters -> Sleek 26pt Inline Filter Bar
        if flags.intersection([.command, .control, .option]).isEmpty,
           event.specialKey == nil,
           let chars = event.characters,
           chars.count == 1,
           let scalar = chars.unicodeScalars.first {
            if chars == "/" {
                onActivateFilter(configuration.inlineFilterText)
                return true
            }
            if isPrintableFilterScalar(scalar) {
                let updated = configuration.inlineFilterText + chars
                callbacks.onInlineFilterChange(updated)
                onActivateFilter(updated)
                return true
            }
        }

        return false
    }

    static func triggerOpenOrEnter(
        items: [FileItem],
        inNewTab: Bool,
        callbacks: BrowserPaneCallbacks
    ) {
        guard !items.isEmpty else { return }
        if items.count == 1, let single = items.first, single.isDirectory && !single.isPackage {
            callbacks.onNavigateToDirectory(single.url, inNewTab)
        } else {
            let navigableDirs = items.filter { $0.isDirectory && !$0.isPackage }
            let filesAndPackages = items.filter { !$0.isDirectory || $0.isPackage }
            if !filesAndPackages.isEmpty {
                callbacks.onOpenItems(filesAndPackages.map(\.url))
            }
            if let firstDir = navigableDirs.first {
                callbacks.onNavigateToDirectory(firstDir.url, inNewTab || !filesAndPackages.isEmpty)
                for extraDir in navigableDirs.dropFirst() {
                    callbacks.onNavigateToDirectory(extraDir.url, true)
                }
            }
        }
    }

    private static func isPrintableFilterScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 0x21 || scalar.value == 0x7F {
            return false
        }
        // Exclude private-use AppKit function keys (0xF700...0xF8FF).
        if (0xF700...0xF8FF).contains(scalar.value) {
            return false
        }
        return CharacterSet.alphanumerics.contains(scalar)
            || scalar == "."
            || scalar == "_"
            || scalar == "-"
            || scalar.value >= 0x80
    }
}

// MARK: - Rich Native Right-Click Context `NSMenu` Builder

@MainActor
enum BrowserContextMenuBuilder {
    private static nonisolated(unsafe) var actionBagKey: UInt8 = 0

    @MainActor
    private final class ClosureMenuTarget: NSObject {
        private var actions: [Int: @MainActor () -> Void] = [:]
        private var nextTag = 1

        func bind(_ item: NSMenuItem, action closure: @escaping @MainActor () -> Void) {
            let tag = nextTag
            nextTag += 1
            actions[tag] = closure
            item.tag = tag
            item.target = self
            item.action = #selector(invokeMenuItem(_:))
        }

        @objc private func invokeMenuItem(_ sender: NSMenuItem) {
            actions[sender.tag]?()
        }
    }

    static func buildMenu(
        targetItems: [FileItem],
        configuration: BrowserPaneConfiguration,
        services: FinderPlusServices,
        callbacks: BrowserPaneCallbacks
    ) -> NSMenu {
        let lang = configuration.settings.language.resolved
        let menu = NSMenu(title: L10n.tr(lang, zh: "操作菜单", en: "FinderPlus Context"))
        menu.autoenablesItems = false
        let targetBag = ClosureMenuTarget()
        objc_setAssociatedObject(menu, &actionBagKey, targetBag, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let detectedApps = configuration.detectedApps.isEmpty
            ? KnownExternalAppCatalog.probeCurrentHost()
            : configuration.detectedApps
        let terminals = detectedApps.filter { $0.category == .terminal }
        let editors = detectedApps.filter { $0.category == .editor || $0.category == .ide }

        let targetURLs = targetItems.map(\.url)
        let isBackgroundMenu = targetItems.isEmpty
        let singleItem = targetItems.count == 1 ? targetItems.first : nil

        let terminalDirectory: URL = {
            if let singleItem, singleItem.isDirectory && !singleItem.isPackage {
                return singleItem.url
            }
            return configuration.directoryURL
        }()

        let editorTargetURL = singleItem?.url ?? configuration.directoryURL
        let pasteDirectory = terminalDirectory

        @discardableResult
        func addItem(
            _ title: String,
            symbol: String? = nil,
            keyEquivalent: String = "",
            modifiers: NSEvent.ModifierFlags = [.command],
            enabled: Bool = true,
            action: @escaping @MainActor () -> Void
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: keyEquivalent)
            if !keyEquivalent.isEmpty {
                item.keyEquivalentModifierMask = modifiers
            }
            if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                img.isTemplate = true
                item.image = img
            }
            item.isEnabled = enabled
            targetBag.bind(item, action: action)
            menu.addItem(item)
            return item
        }

        if !isBackgroundMenu {
            // Open & Quick Look
            addItem(
                L10n.tr(lang, zh: "打开", en: "Open"),
                symbol: "arrow.up.forward.app",
                keyEquivalent: "\r",
                modifiers: []
            ) {
                BrowserKeyRouter.triggerOpenOrEnter(items: targetItems, inNewTab: false, callbacks: callbacks)
            }

            if let singleItem, singleItem.isDirectory && !singleItem.isPackage {
                addItem(
                    L10n.tr(lang, zh: "在新标签页中打开", en: "Open in New Tab"),
                    symbol: "plus.square.on.square",
                    keyEquivalent: "\r",
                    modifiers: [.command, .shift]
                ) {
                    callbacks.onNavigateToDirectory(singleItem.url, true)
                }
            }

            addItem(
                L10n.tr(lang, zh: "快速预览", en: "Quick Look"),
                symbol: "eye",
                keyEquivalent: " ",
                modifiers: []
            ) {
                callbacks.onRequestToggleQuickLook()
            }

            menu.addItem(.separator())
        }

        // Open in Terminal (1-click default + submenu of all detected terminals)
        let defaultTerminal = terminals.first(where: { $0.id == configuration.settings.preferredTerminalAppID }) ?? terminals.first
        let openInTerminalGeneric = L10n.tr(lang, zh: "在终端中打开", en: "Open in Terminal")
        let terminalLabel = defaultTerminal.map {
            L10n.tr(lang, zh: "在 \($0.name) 中打开", en: "Open in \($0.name)")
        } ?? openInTerminalGeneric
        addItem(
            terminalLabel,
            symbol: "terminal",
            keyEquivalent: "m",
            modifiers: [.command, .shift]
        ) {
            callbacks.onRequestOpenInTerminal(terminalDirectory, defaultTerminal?.id)
        }

        if terminals.count > 1 {
            let termSub = NSMenu(title: openInTerminalGeneric)
            termSub.autoenablesItems = false
            for app in terminals {
                let subItem = NSMenuItem(
                    title: L10n.tr(lang, zh: "在 \(app.name) 中打开", en: "Open in \(app.name)"),
                    action: nil,
                    keyEquivalent: ""
                )
                if let bundleURL = app.appBundleURL {
                    let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
                    icon.size = NSSize(width: 16, height: 16)
                    subItem.image = icon
                }
                targetBag.bind(subItem) {
                    callbacks.onRequestOpenInTerminal(terminalDirectory, app.id)
                }
                termSub.addItem(subItem)
            }
            let holder = NSMenuItem(title: openInTerminalGeneric, action: nil, keyEquivalent: "")
            holder.image = NSImage(systemSymbolName: "chevron.right.square", accessibilityDescription: nil)
            holder.submenu = termSub
            menu.addItem(holder)
        }

        // Open in Editor (1-click default + submenu of all detected editors & IDEs)
        let defaultEditor = editors.first(where: { $0.id == configuration.settings.preferredEditorAppID }) ?? editors.first
        let openInEditorGeneric = L10n.tr(lang, zh: "在编辑器中打开", en: "Open in Editor")
        let editorLabel = defaultEditor.map {
            L10n.tr(lang, zh: "在 \($0.name) 中打开", en: "Open in \($0.name)")
        } ?? openInEditorGeneric
        addItem(
            editorLabel,
            symbol: "curlybraces.square",
            keyEquivalent: "e",
            modifiers: [.command, .shift]
        ) {
            callbacks.onRequestOpenInEditor(editorTargetURL, defaultEditor?.id)
        }

        if editors.count > 1 {
            let editorSub = NSMenu(title: openInEditorGeneric)
            editorSub.autoenablesItems = false
            for app in editors {
                let subItem = NSMenuItem(
                    title: L10n.tr(lang, zh: "在 \(app.name) 中打开", en: "Open in \(app.name)"),
                    action: nil,
                    keyEquivalent: ""
                )
                if let bundleURL = app.appBundleURL {
                    let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
                    icon.size = NSSize(width: 16, height: 16)
                    subItem.image = icon
                }
                targetBag.bind(subItem) {
                    callbacks.onRequestOpenInEditor(editorTargetURL, app.id)
                }
                editorSub.addItem(subItem)
            }
            let holder = NSMenuItem(title: openInEditorGeneric, action: nil, keyEquivalent: "")
            holder.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: nil)
            holder.submenu = editorSub
            menu.addItem(holder)
        }

        menu.addItem(.separator())

        // New Folder & New File from Template
        addItem(
            L10n.tr(lang, zh: "新建文件夹…", en: "New Folder…"),
            symbol: "folder.badge.plus",
            keyEquivalent: "n",
            modifiers: [.command, .shift]
        ) {
            callbacks.onRequestNewFolder(configuration.directoryURL)
        }

        let newFileMenuTitle = L10n.tr(lang, zh: "从模板新建文件", en: "New File")
        let newFileSub = NSMenu(title: newFileMenuTitle)
        newFileSub.autoenablesItems = false
        for template in NewFileTemplate.builtInTemplates {
            let templateTitle = template.localizedName(lang)
            let tItem = NSMenuItem(title: templateTitle, action: nil, keyEquivalent: "")
            tItem.image = NSImage(systemSymbolName: template.sfSymbol, accessibilityDescription: templateTitle)
            targetBag.bind(tItem) {
                callbacks.onRequestNewFile(configuration.directoryURL, template)
            }
            newFileSub.addItem(tItem)
        }
        let newFileHolder = NSMenuItem(title: newFileMenuTitle, action: nil, keyEquivalent: "")
        newFileHolder.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: newFileMenuTitle)
        newFileHolder.submenu = newFileSub
        menu.addItem(newFileHolder)

        menu.addItem(.separator())

        // Clipboard: Cut, Copy, Paste, Move Items Here, Duplicate
        if !isBackgroundMenu {
            addItem(
                L10n.tr(lang, zh: "剪切", en: "Cut"),
                symbol: "scissors",
                keyEquivalent: "x",
                modifiers: [.command]
            ) {
                callbacks.onClipboardAction(.cut, targetURLs)
            }
            addItem(
                L10n.tr(lang, zh: "复制", en: "Copy"),
                symbol: "doc.on.doc",
                keyEquivalent: "c",
                modifiers: [.command]
            ) {
                callbacks.onClipboardAction(.copy, targetURLs)
            }
        }

        addItem(
            L10n.tr(lang, zh: "粘贴", en: "Paste"),
            symbol: "doc.on.clipboard",
            keyEquivalent: "v",
            modifiers: [.command]
        ) {
            callbacks.onPasteRequest(pasteDirectory, false)
        }
        addItem(
            L10n.tr(lang, zh: "移动到此处", en: "Move Items Here"),
            symbol: "arrow.right.doc.on.clipboard",
            keyEquivalent: "v",
            modifiers: [.command, .option]
        ) {
            callbacks.onPasteRequest(pasteDirectory, true)
        }

        if !isBackgroundMenu {
            addItem(
                L10n.tr(lang, zh: "创建副本", en: "Duplicate"),
                symbol: "plus.square.on.square",
                keyEquivalent: "d",
                modifiers: [.command]
            ) {
                callbacks.onRequestDuplicate(targetURLs)
            }

            menu.addItem(.separator())

            // Rename, Batch Rename, Add to Stash Shelf
            let f2Char = String(UnicodeScalar(NSF2FunctionKey)!)
            addItem(
                L10n.tr(lang, zh: "重命名", en: "Rename"),
                symbol: "character.cursor.ibeam",
                keyEquivalent: f2Char,
                modifiers: [],
                enabled: singleItem != nil
            ) {
                if let url = singleItem?.url {
                    callbacks.onRequestStartInlineRename(url)
                }
            }

            addItem(
                L10n.tr(lang, zh: "批量重命名…", en: "Batch Rename…"),
                symbol: "text.badge.checkmark",
                keyEquivalent: "r",
                modifiers: [.command, .shift]
            ) {
                callbacks.onRequestBatchRename(targetItems)
            }

            addItem(
                L10n.tr(lang, zh: "加入暂存架", en: "Add to Stash Shelf"),
                symbol: "tray.and.arrow.down",
                keyEquivalent: "s",
                modifiers: [.command, .shift]
            ) {
                callbacks.onStageToShelf(targetURLs)
            }

            menu.addItem(.separator())

            // Compress > (.zip, .tar.gz, .7z) & Extract Here
            let compressMenuTitle = L10n.tr(lang, zh: "压缩为", en: "Compress")
            let compressSub = NSMenu(title: compressMenuTitle)
            compressSub.autoenablesItems = false
            for format in [ArchiveFormat.zip, .tarGz, .sevenZip] {
                let formatTitle = format.localizedName(lang)
                let cItem = NSMenuItem(title: formatTitle, action: nil, keyEquivalent: "")
                cItem.image = NSImage(systemSymbolName: "doc.zipper", accessibilityDescription: formatTitle)
                targetBag.bind(cItem) {
                    callbacks.onRequestArchiveCreate(targetURLs, format)
                }
                compressSub.addItem(cItem)
            }
            let compressHolder = NSMenuItem(title: compressMenuTitle, action: nil, keyEquivalent: "")
            compressHolder.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: compressMenuTitle)
            compressHolder.submenu = compressSub
            menu.addItem(compressHolder)

            if let singleItem, !singleItem.isDirectory, services.archive.isSupportedArchive(singleItem.url) {
                addItem(
                    L10n.tr(lang, zh: "解压到此处", en: "Extract Here"),
                    symbol: "archivebox.circle",
                    keyEquivalent: "",
                    modifiers: []
                ) {
                    callbacks.onRequestArchiveExtract(singleItem.url)
                }
            }

            menu.addItem(.separator())
        }

        // Copy POSIX Path
        let copyTargets = isBackgroundMenu ? [configuration.directoryURL] : targetURLs
        addItem(
            L10n.tr(lang, zh: "复制路径", en: "Copy POSIX Path"),
            symbol: "link",
            keyEquivalent: "c",
            modifiers: [.command, .option]
        ) {
            callbacks.onRequestCopyPath(copyTargets)
        }

        if !isBackgroundMenu {
            // Checksums > (SHA-256, SHA-512, MD5, CRC32) for single non-directory regular file
            if let singleItem, !singleItem.isDirectory {
                let checksumMenuTitle = L10n.tr(lang, zh: "计算校验和", en: "Checksums")
                let checksumSub = NSMenu(title: checksumMenuTitle)
                checksumSub.autoenablesItems = false
                for algorithm in [ChecksumAlgorithm.sha256, .sha512, .md5, .crc32] {
                    let alg = algorithm.rawValue
                    let csTitle = L10n.tr(lang, zh: "复制 \(alg)", en: "Copy \(alg)")
                    let csItem = NSMenuItem(title: csTitle, action: nil, keyEquivalent: "")
                    csItem.image = NSImage(systemSymbolName: "number.square", accessibilityDescription: alg)
                    let fileURL = singleItem.url.standardizedFileURL
                    targetBag.bind(csItem) {
                        BrowserContextMenuChecksumManager.shared.startChecksum(
                            for: fileURL,
                            algorithm: algorithm,
                            services: services,
                            language: lang,
                            onStatusMessage: callbacks.onStatusMessage
                        )
                    }
                    checksumSub.addItem(csItem)
                }
                if BrowserContextMenuChecksumManager.shared.isRunning {
                    checksumSub.addItem(.separator())
                    let cancelItem = NSMenuItem(
                        title: L10n.tr(lang, zh: "取消正在进行的校验和计算", en: "Cancel Active Checksum"),
                        action: nil,
                        keyEquivalent: ""
                    )
                    cancelItem.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Cancel")
                    targetBag.bind(cancelItem) {
                        BrowserContextMenuChecksumManager.shared.cancelActiveChecksum()
                        callbacks.onStatusMessage(
                            L10n.tr(lang, zh: "已取消校验和计算", en: "Cancelled checksum calculation")
                        )
                    }
                    checksumSub.addItem(cancelItem)
                }
                let checksumHolder = NSMenuItem(title: checksumMenuTitle, action: nil, keyEquivalent: "")
                checksumHolder.image = NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: checksumMenuTitle)
                checksumHolder.submenu = checksumSub
                menu.addItem(checksumHolder)
            }

            // Tags > (toggle FinderTagColor + Clear Tags)
            let tagsMenuTitle = L10n.tr(lang, zh: "标签", en: "Tags")
            let tagsSub = NSMenu(title: tagsMenuTitle)
            tagsSub.autoenablesItems = false
            let colorOrder: [FinderTagColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]
            for color in colorOrder {
                let shouldRemove = targetItems.allSatisfy { item in
                    item.finderTags.contains { $0.color == color }
                }
                let hasColorSome = targetItems.contains { item in
                    item.finderTags.contains { $0.color == color }
                }
                let localizedColorTitle = color.localizedName(lang)
                let tagItem = NSMenuItem(title: localizedColorTitle, action: nil, keyEquivalent: "")
                tagItem.state = shouldRemove ? .on : (hasColorSome ? .mixed : .off)
                tagItem.image = makeTagSwatchImage(color: color)
                targetBag.bind(tagItem) {
                    // Preserve each selected item's own existing/custom tags instead of overwriting with `targetItems.first`!
                    for item in targetItems {
                        var perItemTags = item.finderTags
                        if shouldRemove {
                            perItemTags.removeAll { $0.color == color }
                        } else if !perItemTags.contains(where: { $0.color == color }) {
                            // Store canonical `color.displayName` in xattr metadata; presentation localizes dynamically!
                            perItemTags.append(FinderTag(name: color.displayName, color: color))
                        }
                        callbacks.onRequestSetTags([item.url], perItemTags)
                    }
                }
                tagsSub.addItem(tagItem)
            }
            tagsSub.addItem(.separator())
            let clearItem = NSMenuItem(
                title: L10n.tr(lang, zh: "清除标签", en: "Clear Tags"),
                action: nil,
                keyEquivalent: ""
            )
            clearItem.isEnabled = targetItems.contains { !$0.finderTags.isEmpty }
            targetBag.bind(clearItem) {
                callbacks.onRequestSetTags(targetURLs, [])
            }
            tagsSub.addItem(clearItem)

            let tagsHolder = NSMenuItem(title: tagsMenuTitle, action: nil, keyEquivalent: "")
            tagsHolder.image = NSImage(systemSymbolName: "tag", accessibilityDescription: tagsMenuTitle)
            tagsHolder.submenu = tagsSub
            menu.addItem(tagsHolder)
        }

        menu.addItem(.separator())

        // Reveal in Apple Finder & Get Info
        let revealTargets = isBackgroundMenu ? [configuration.directoryURL] : targetURLs
        addItem(
            L10n.tr(lang, zh: "在原生访达中显示", en: "Reveal in Apple Finder"),
            symbol: "macwindow",
            keyEquivalent: "",
            modifiers: []
        ) {
            Task {
                await services.externalApps.revealInAppleFinder(urls: revealTargets)
            }
        }

        let infoItems = isBackgroundMenu
            ? [FileItem(url: configuration.directoryURL, isDirectory: true)]
            : targetItems
        addItem(
            L10n.tr(lang, zh: "显示简介", en: "Get Info"),
            symbol: "info.circle",
            keyEquivalent: "i",
            modifiers: [.command]
        ) {
            callbacks.onRequestShowInfo(infoItems)
        }

        if !isBackgroundMenu {
            menu.addItem(.separator())

            let backspaceChar = String(UnicodeScalar(NSBackspaceCharacter)!)
            addItem(
                L10n.tr(lang, zh: "移到废纸篓", en: "Move to Trash"),
                symbol: "trash",
                keyEquivalent: backspaceChar,
                modifiers: [.command]
            ) {
                callbacks.onRequestTrash(targetURLs)
            }

            addItem(
                L10n.tr(lang, zh: "彻底删除…", en: "Delete Permanently…"),
                symbol: "trash.slash",
                keyEquivalent: backspaceChar,
                modifiers: [.command, .option]
            ) {
                callbacks.onRequestPermanentDelete(targetURLs)
            }
        }

        return menu
    }

    private static func makeTagSwatchImage(color: FinderTagColor) -> NSImage {
        let size = NSSize(width: 10, height: 10)
        return NSImage(size: size, flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            RGBAColor(hex: color.dotHex).nsColor.setFill()
            circle.fill()
            NSColor.black.withAlphaComponent(0.25).setStroke()
            circle.lineWidth = 0.5
            circle.stroke()
            return true
        }
    }
}

// MARK: - Cancellable Context-Menu Checksum Coordinator

/// Tracks and cancels context-menu checksum computations and rejects non-regular files
/// (such as FIFOs, character/block devices, and sockets) before starting I/O.
@MainActor
public final class BrowserContextMenuChecksumManager {
    public static let shared = BrowserContextMenuChecksumManager()

    private var activeTask: Task<Void, Never>?
    private var activeGeneration: UInt64 = 0

    public var isRunning: Bool {
        activeTask != nil
    }

    private init() {}

    public func cancelActiveChecksum() {
        activeGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
    }

    /// Checks via non-blocking `lstat`/`stat` that the target (if present on disk) is a regular file (`S_IFREG`).
    private static func isRegularFileOrMockTarget(at url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        var lst = stat()
        if Darwin.lstat(path, &lst) != 0 {
            // Non-existent path (e.g. mock test URL or vanished file); let the underlying service report itemNotFound.
            return Darwin.errno == ENOENT
        }
        let ltype = UInt16(lst.st_mode) & UInt16(S_IFMT)
        if ltype == UInt16(S_IFREG) {
            return true
        }
        if ltype == UInt16(S_IFLNK) {
            // Resolve symlink target metadata without opening (never blocks on FIFO).
            var st = stat()
            guard Darwin.fstatat(AT_FDCWD, path, &st, 0) == 0 else {
                return false
            }
            return (UInt16(st.st_mode) & UInt16(S_IFMT)) == UInt16(S_IFREG)
        }
        return false
    }

    public func startChecksum(
        for fileURL: URL,
        algorithm: ChecksumAlgorithm,
        services: FinderPlusServices,
        language: AppLanguage,
        onStatusMessage: @escaping @MainActor (String) -> Void
    ) {
        let standardized = fileURL.standardizedFileURL
        guard Self.isRegularFileOrMockTarget(at: standardized) else {
            onStatusMessage(
                L10n.tr(
                    language,
                    zh: "无法计算校验和：「\(standardized.lastPathComponent)」不是普通文件",
                    en: "Cannot compute checksum: “\(standardized.lastPathComponent)” is not a regular file"
                )
            )
            return
        }

        // Cancel any previous context-menu checksum task so tasks never pile up uncancellably.
        cancelActiveChecksum()
        let generation = activeGeneration
        let alg = algorithm.rawValue

        onStatusMessage(
            L10n.tr(
                language,
                zh: "正在计算 \(standardized.lastPathComponent) 的 \(alg)…",
                en: "Calculating \(alg) for \(standardized.lastPathComponent)…"
            )
        )

        activeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.activeGeneration == generation {
                    self.activeTask = nil
                }
            }
            do {
                let result = try await services.fileOperations.computeChecksum(
                    for: standardized,
                    algorithm: algorithm
                )
                guard let self,
                      !Task.isCancelled,
                      self.activeGeneration == generation else {
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.hexDigest, forType: .string)
                onStatusMessage(
                    L10n.tr(
                        language,
                        zh: "已复制 \(alg) 校验和: \(result.hexDigest.prefix(16))…",
                        en: "Copied \(alg): \(result.hexDigest.prefix(16))…"
                    )
                )
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.activeGeneration == generation,
                      !(error is CancellationError),
                      (error as? FinderPlusError) != .operationCancelled else {
                    return
                }
                onStatusMessage(
                    L10n.tr(
                        language,
                        zh: "校验和计算失败: \(error.localizedDescription)",
                        en: "Checksum failed: \(error.localizedDescription)"
                    )
                )
            }
        }
    }
}
