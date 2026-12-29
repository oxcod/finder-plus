import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FinderPlusCore

// MARK: - Windows-11-Grade Dual-Mode Breadcrumb & Raw Path Address Bar

public struct AddressBarView: View {
    @Bindable var viewModel: WorkspaceViewModel

    @ViewState private var chevronPopoverSegment: BreadcrumbSegment?
    @ViewState private var siblingSubfolders: [FileItem] = []
    @ViewState private var isLoadingSiblings: Bool = false

    @ViewState private var autocompleteSuggestions: [URL] = []
    @ViewState private var selectedSuggestionIndex: Int = 0
    @ViewState private var autocompleteTask: Task<Void, Never>?
    @ViewState private var hoveredSegmentURL: URL?

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme

        HStack(spacing: 4) {
            if viewModel.isEditingAddressBar {
                rawPathEditorContent(theme: theme)
            } else {
                breadcrumbContent(theme: theme)
            }

            Divider()
                .frame(height: 14)
                .overlay(theme.borderSubtle.swiftUIColor)

            trailingQuickActions(theme: theme)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfacePaneActive.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    viewModel.isEditingAddressBar
                        ? theme.accentPrimary.swiftUIColor
                        : theme.borderStrong.swiftUIColor,
                    lineWidth: 1
                )
        )
        .overlay(alignment: .topLeading) {
            if viewModel.isEditingAddressBar && !autocompleteSuggestions.isEmpty {
                autocompleteDropdown(theme: theme)
                    .offset(y: 31)
            }
        }
        .zIndex(20)
    }

    // MARK: - Breadcrumb Mode

    @ViewBuilder
    private func breadcrumbContent(theme: ThemePalette) -> some View {
        let segments = PathUtilities.breadcrumbs(for: viewModel.currentDirectoryURL)
        let lang = viewModel.language

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                    let isLeaf = index == segments.count - 1

                    Button {
                        viewModel.navigate(to: segment.url)
                    } label: {
                        HStack(spacing: 4) {
                            if let symbol = segment.sfSymbol {
                                Image(systemName: symbol)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(
                                        isLeaf ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                    )
                            }
                            Text(segment.title)
                                .font(.system(size: 12.5, weight: isLeaf ? .medium : .regular))
                                .foregroundStyle(
                                    isLeaf ? theme.textPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                )
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(
                                    hoveredSegmentURL == segment.url
                                        ? theme.surfaceRowHover.swiftUIColor
                                        : Color.clear
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredSegmentURL = hovering ? segment.url : nil
                    }
                    .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                        handleBreadcrumbDrop(providers: providers, into: segment.url)
                    }
                    .help(segment.url.path)

                    // `›` Chevron opening sibling/child subfolders popover for 1-click branch pivoting
                    Button {
                        openSiblingSubfoldersPopover(for: segment)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                            .frame(width: 16, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr(lang, zh: "浏览 \(segment.title) 的子文件夹", en: "Browse subfolders in \(segment.title)"))
                    .popover(
                        isPresented: Binding(
                            get: { chevronPopoverSegment?.id == segment.id },
                            set: { if !$0 { chevronPopoverSegment = nil } }
                        ),
                        arrowEdge: .bottom
                    ) {
                        siblingSubfoldersPopoverContent(for: segment, theme: theme)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            // Clicking empty trailing space in the bar switches in `0ms` to Raw Path Edit mode!
            viewModel.beginAddressBarEditing()
        }
    }

    @ViewBuilder
    private func siblingSubfoldersPopoverContent(for segment: BreadcrumbSegment, theme: ThemePalette) -> some View {
        let lang = viewModel.language

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(segment.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                Spacer()
                Text("\(siblingSubfolders.count)")
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            if isLoadingSiblings {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr(lang, zh: "正在扫描…", en: "Scanning…"))
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
                .padding(12)
            } else if siblingSubfolders.isEmpty {
                Text(L10n.tr(lang, zh: "无子文件夹", en: "No subfolders"))
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(siblingSubfolders) { folder in
                            let isCurrentBranch = viewModel.currentDirectoryURL.path == folder.url.path
                                || viewModel.currentDirectoryURL.path.hasPrefix(folder.url.path + "/")
                            Button {
                                chevronPopoverSegment = nil
                                viewModel.navigate(to: folder.url)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isCurrentBranch ? "folder.fill" : "folder")
                                        .font(.system(size: 12))
                                        .foregroundStyle(
                                            isCurrentBranch
                                                ? theme.accentPrimary.swiftUIColor
                                                : theme.textSecondary.swiftUIColor
                                        )
                                    Text(folder.name)
                                        .font(.system(size: 12.5, weight: isCurrentBranch ? .medium : .regular))
                                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                                        .lineLimit(1)
                                    Spacer()
                                    if isCurrentBranch {
                                        Circle()
                                            .fill(theme.accentPrimary.swiftUIColor)
                                            .frame(width: 5, height: 5)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(
                                            isCurrentBranch
                                                ? theme.selectionActivePaneBg.swiftUIColor
                                                : Color.clear
                                        )
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 230)
        .background(theme.surfaceElevated.swiftUIColor)
    }

    private func openSiblingSubfoldersPopover(for segment: BreadcrumbSegment) {
        chevronPopoverSegment = segment
        isLoadingSiblings = true
        siblingSubfolders = []

        Task {
            do {
                let snapshot = try await viewModel.services.scanner.scanDirectory(
                    at: segment.url,
                    includeHidden: viewModel.settings.showHiddenFiles
                )
                let folders = snapshot.items.filter { $0.isDirectory && !$0.isPackage }
                let sorted = FileSortDescriptor.default.sorted(folders)
                await MainActor.run {
                    self.siblingSubfolders = sorted
                    self.isLoadingSiblings = false
                }
            } catch {
                await MainActor.run {
                    self.siblingSubfolders = []
                    self.isLoadingSiblings = false
                }
            }
        }
    }

    private func handleBreadcrumbDrop(providers: [NSItemProvider], into targetDirectory: URL) -> Bool {
        let modifiers = NSEvent.modifierFlags
        Task {
            var dropped: [URL] = []
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
                   let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    dropped.append(url)
                } else if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? URL {
                    dropped.append(url)
                }
            }
            if !dropped.isEmpty {
                let copyInsteadOfMove = WorkspaceViewModel.shouldCopyForDrop(
                    urls: dropped,
                    into: targetDirectory,
                    modifierFlags: modifiers
                )
                await MainActor.run {
                    viewModel.handleDrop(urls: dropped, into: targetDirectory, copyInsteadOfMove: copyInsteadOfMove)
                }
            }
        }
        return true
    }

    // MARK: - Raw Path Edit Mode (`0ms` AppKit NSTextField with Autocomplete)

    @ViewBuilder
    private func rawPathEditorContent(theme: ThemePalette) -> some View {
        let lang = viewModel.language

        HStack(spacing: 6) {
            Image(systemName: "terminal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.accentPrimary.swiftUIColor)

            AddressPathTextFieldRepresentable(
                text: $viewModel.addressBarEditDraft,
                placeholder: L10n.tr(
                    lang,
                    zh: "输入或粘贴路径 (支持 ~ 与 $ENV)…",
                    en: "Enter or paste path (supports ~ & $ENV)…"
                ),
                focusGeneration: viewModel.addressBarFocusGeneration,
                textColor: theme.textPrimary.nsColor,
                placeholderColor: theme.textTertiary.nsColor,
                onTextChanged: { newValue in
                    updateAutocompleteSuggestions(for: newValue)
                },
                onTabComplete: {
                    applyTabCompletion()
                },
                onMoveUp: {
                    guard !autocompleteSuggestions.isEmpty else { return }
                    selectedSuggestionIndex = (selectedSuggestionIndex - 1 + autocompleteSuggestions.count)
                        % autocompleteSuggestions.count
                },
                onMoveDown: {
                    guard !autocompleteSuggestions.isEmpty else { return }
                    selectedSuggestionIndex = (selectedSuggestionIndex + 1) % autocompleteSuggestions.count
                },
                onCommit: {
                    commitRawPath()
                },
                onCancel: {
                    autocompleteTask?.cancel()
                    autocompleteSuggestions = []
                    viewModel.cancelAddressBarEditing()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: 22)
        }
        .onAppear {
            updateAutocompleteSuggestions(for: viewModel.addressBarEditDraft)
        }
    }

    @ViewBuilder
    private func autocompleteDropdown(theme: ThemePalette) -> some View {
        let lang = viewModel.language

        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(autocompleteSuggestions.enumerated()), id: \.element) { idx, suggestionURL in
                let isSelected = idx == selectedSuggestionIndex
                Button {
                    autocompleteSuggestions = []
                    viewModel.cancelAddressBarEditing()
                    viewModel.navigate(to: suggestionURL)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(
                                isSelected ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                            )
                        Text(suggestionURL.lastPathComponent)
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                        Spacer()
                        Text(abbreviateHome(in: suggestionURL.path))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isSelected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                Text(L10n.tr(lang, zh: "⇥ Tab 补全", en: "⇥ Tab complete"))
                Text(L10n.tr(lang, zh: "↑↓ 选择", en: "↑↓ Select"))
                Text(L10n.tr(lang, zh: "↩ 打开", en: "↩ Open"))
                Text(L10n.tr(lang, zh: "⎋ 取消", en: "⎋ Cancel"))
            }
            .font(.system(size: 10.5))
            .foregroundStyle(theme.textTertiary.swiftUIColor)
            .padding(.horizontal, 8)
            .padding(.top, 3)
            .padding(.bottom, 2)
        }
        .padding(6)
        .frame(minWidth: 340, maxWidth: 520)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.42 : 0.14), radius: 12, y: 6)
    }

    private func updateAutocompleteSuggestions(for rawText: String) {
        autocompleteTask?.cancel()
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            autocompleteSuggestions = []
            return
        }

        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        let endsWithSlash = normalized.hasSuffix("/") && normalized.count > 1

        guard let resolved = PathUtilities.resolveAddressInput(
            normalized,
            relativeTo: viewModel.currentDirectoryURL
        ) else {
            autocompleteSuggestions = []
            return
        }

        let parentDir: URL
        let prefixLower: String
        if endsWithSlash || normalized == "/" || normalized == "~/" {
            parentDir = resolved
            prefixLower = ""
        } else {
            parentDir = resolved.deletingLastPathComponent()
            prefixLower = resolved.lastPathComponent.lowercased()
        }

        let showHidden = viewModel.settings.showHiddenFiles || prefixLower.hasPrefix(".")

        autocompleteTask = Task {
            do {
                let snapshot = try await viewModel.services.scanner.scanDirectory(
                    at: parentDir,
                    includeHidden: showHidden
                )
                guard !Task.isCancelled else { return }
                let matches = FileSortDescriptor.default.sorted(
                    snapshot.items.filter { item in
                        guard item.isDirectory && !item.isPackage else { return false }
                        if prefixLower.isEmpty { return true }
                        return item.name.lowercased().hasPrefix(prefixLower)
                    }
                )
                .prefix(10)
                .map(\.url)

                await MainActor.run {
                    self.autocompleteSuggestions = Array(matches)
                    self.selectedSuggestionIndex = 0
                }
            } catch {
                await MainActor.run {
                    self.autocompleteSuggestions = []
                }
            }
        }
    }

    private func applyTabCompletion() {
        guard !autocompleteSuggestions.isEmpty else { return }
        let idx = min(max(0, selectedSuggestionIndex), autocompleteSuggestions.count - 1)
        let chosen = autocompleteSuggestions[idx]
        let pathWithTrailingSlash = chosen.path.hasSuffix("/") ? chosen.path : (chosen.path + "/")
        viewModel.addressBarEditDraft = pathWithTrailingSlash
        updateAutocompleteSuggestions(for: pathWithTrailingSlash)
    }

    private func commitRawPath() {
        let draft = viewModel.addressBarEditDraft
        autocompleteTask?.cancel()
        autocompleteSuggestions = []
        viewModel.commitAddressBarInput(draft)
    }

    private func abbreviateHome(in path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    // MARK: - Trailing Action Buttons

    @ViewBuilder
    private func trailingQuickActions(theme: ThemePalette) -> some View {
        let lang = viewModel.language

        HStack(spacing: 2) {
            addressIconButton(
                symbol: "doc.on.doc",
                tooltip: L10n.tr(lang, zh: "复制完整路径 (⌥⌘C)", en: "Copy POSIX Path (⌥⌘C)"),
                theme: theme
            ) {
                viewModel.copyPOSIXPaths([viewModel.currentDirectoryURL])
            }

            addressIconButton(
                symbol: "apple.terminal",
                tooltip: L10n.tr(lang, zh: "在终端中打开 (⇧⌘M)", en: "Open in Terminal (⇧⌘M)"),
                theme: theme
            ) {
                viewModel.openInTerminal(directoryURL: viewModel.currentDirectoryURL)
            }

            addressIconButton(
                symbol: "curlybraces.square",
                tooltip: L10n.tr(lang, zh: "在编辑器中打开 (⇧⌘E)", en: "Open in Code Editor (⇧⌘E)"),
                theme: theme
            ) {
                viewModel.openInEditor()
            }

            addressIconButton(
                symbol: "arrow.clockwise",
                tooltip: L10n.tr(lang, zh: "刷新 (⌘R)", en: "Refresh (⌘R)"),
                theme: theme
            ) {
                viewModel.reloadDirectory(preserveSelection: true)
            }
        }
    }

    @ViewBuilder
    private func addressIconButton(
        symbol: String,
        tooltip: String,
        theme: ThemePalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }
}

// MARK: - `0ms` Focused Auto-Selecting AppKit NSTextField for Raw Path Bar

struct AddressPathTextFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusGeneration: UInt64
    let textColor: NSColor
    let placeholderColor: NSColor
    let onTextChanged: (String) -> Void
    let onTabComplete: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onCommit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = ThemeTokens.monoCodeFont(size: 12.0)
        field.textColor = textColor
        field.lineBreakMode = .byTruncatingHead
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.textColor = textColor
        nsView.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: placeholderColor,
                .font: ThemeTokens.monoCodeFont(size: 12.0)
            ]
        )

        if nsView.stringValue != text {
            nsView.stringValue = text
            if let editor = nsView.currentEditor() {
                let end = (text as NSString).length
                editor.selectedRange = NSRange(location: end, length: 0)
            }
        }

        if context.coordinator.lastFocusedGeneration != focusGeneration {
            context.coordinator.lastFocusedGeneration = focusGeneration
            DispatchQueue.main.async {
                guard let window = nsView.window else { return }
                window.makeFirstResponder(nsView)
                nsView.currentEditor()?.selectAll(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressPathTextFieldRepresentable
        var lastFocusedGeneration: UInt64 = 0
        private var isCommittingOrCancelling = false

        init(parent: AddressPathTextFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let val = field.stringValue
            parent.text = val
            parent.onTextChanged(val)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !isCommittingOrCancelling else { return }
            // Clicked outside address bar -> restore breadcrumbs cleanly
            parent.onCancel()
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertTab(_:)):
                parent.onTabComplete()
                return true
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                isCommittingOrCancelling = true
                parent.onCommit()
                isCommittingOrCancelling = false
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                isCommittingOrCancelling = true
                parent.onCancel()
                isCommittingOrCancelling = false
                return true
            default:
                return false
            }
        }
    }
}
