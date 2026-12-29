import SwiftUI
import AppKit
import FinderPlusCore

// MARK: - `0ms` Unified `Cmd+K` Command Palette & `Cmd+F` Everything Search Overlay

public struct CommandAndSearchPaletteView: View {
    @Bindable var viewModel: WorkspaceViewModel
    @ViewState private var selectedIndex: Int = 0
    @ViewState private var focusGeneration: UInt64 = 1

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    private struct CommandEntry: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let category: String
        let sfSymbol: String
        let shortcutLabel: String?
        let score: Int
        let perform: @MainActor () -> Void
    }

    public var body: some View {
        let theme = viewModel.theme
        let commandEntries = viewModel.commandPaletteTab == .commands
            ? buildFilteredCommands(query: viewModel.commandPaletteQuery)
            : []

        ZStack(alignment: .top) {
            // Scrim backdrop (`0ms` click-to-dismiss)
            Color.black.opacity(theme.isDark ? 0.48 : 0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    viewModel.dismissCommandPalette()
                }

            VStack(spacing: 0) {
                // Header: Mode Switcher + Instant Focused Input
                paletteHeader(
                    theme: theme,
                    commandEntries: commandEntries
                )

                if viewModel.commandPaletteTab == .search {
                    everythingSearchControlsBar(theme: theme)
                }

                Divider()
                    .overlay(theme.borderSubtle.swiftUIColor)

                // Body List
                if viewModel.commandPaletteTab == .commands {
                    commandsResultsList(entries: commandEntries, theme: theme)
                } else {
                    everythingSearchResultsList(theme: theme)
                }

                Divider()
                    .overlay(theme.borderSubtle.swiftUIColor)

                paletteFooter(theme: theme)
            }
            .frame(width: 680)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(theme.surfaceElevated.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
            )
            .shadow(color: .black.opacity(theme.isDark ? 0.55 : 0.20), radius: 28, y: 12)
            .padding(.top, 54)
        }
        .onAppear {
            selectedIndex = 0
            focusGeneration &+= 1
            if viewModel.commandPaletteTab == .search && !viewModel.commandPaletteQuery.isEmpty {
                viewModel.triggerLiveSearch()
            }
        }
        .onChange(of: viewModel.commandPaletteTab) { _, newTab in
            selectedIndex = 0
            focusGeneration &+= 1
            if newTab == .search {
                viewModel.triggerLiveSearch()
            }
        }
    }

    // MARK: - Header & Query Input

    @ViewBuilder
    private func paletteHeader(theme: ThemePalette, commandEntries: [CommandEntry]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: viewModel.commandPaletteTab == .commands ? "command" : "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.accentPrimary.swiftUIColor)

            PaletteQueryTextFieldRepresentable(
                text: $viewModel.commandPaletteQuery,
                placeholder: viewModel.commandPaletteTab == .commands
                    ? "Type a command, workspace, app, or path (~/projects)…"
                    : "Search files & contents (e.g. ext:swift size:>10kb dm:today /regex/)…",
                focusGeneration: focusGeneration,
                textColor: theme.textPrimary.nsColor,
                placeholderColor: theme.textTertiary.nsColor,
                onTextChanged: { _ in
                    selectedIndex = 0
                    if viewModel.commandPaletteTab == .search {
                        viewModel.triggerLiveSearch()
                    }
                },
                onMoveUp: {
                    let count = currentListCount(commandEntries: commandEntries)
                    guard count > 0 else { return }
                    selectedIndex = (selectedIndex - 1 + count) % count
                },
                onMoveDown: {
                    let count = currentListCount(commandEntries: commandEntries)
                    guard count > 0 else { return }
                    selectedIndex = (selectedIndex + 1) % count
                },
                onTabSwitch: {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        viewModel.commandPaletteTab = viewModel.commandPaletteTab == .commands ? .search : .commands
                    }
                },
                onReturn: { commandHeld in
                    handleReturnKey(commandHeld: commandHeld, commandEntries: commandEntries)
                },
                onOpenInEditor: {
                    handleOpenSearchResultInEditor()
                },
                onEscape: {
                    viewModel.dismissCommandPalette()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: 24)

            // Mode Tabs (`Cmd+K` Commands vs `Cmd+F` Everything Search)
            HStack(spacing: 3) {
                ForEach(CommandPaletteTab.allCases) { tab in
                    let active = viewModel.commandPaletteTab == tab
                    Button {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) {
                            viewModel.commandPaletteTab = tab
                        }
                    } label: {
                        Text(tab == .commands ? "Commands ⌘K" : "Search ⌘F")
                            .font(.system(size: 11, weight: active ? .medium : .regular))
                            .foregroundStyle(
                                active ? theme.textPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                            )
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(active ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(theme.surfacePaneInactive.swiftUIColor)
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - Everything Search Controls & Syntax Chips

    @ViewBuilder
    private func everythingSearchControlsBar(theme: ThemePalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                // Mode Selector (`Filename` / `Content (ripgrep)` / `Spotlight`)
                HStack(spacing: 3) {
                    searchModePill(.filename, title: "Filename", theme: theme)
                    searchModePill(.content, title: "Content (ripgrep)", theme: theme)
                    searchModePill(.spotlight, title: "Spotlight", theme: theme)
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.surfacePaneInactive.swiftUIColor)
                )

                // Scope Selector (`Current Folder` / `Home` / `All Volumes`)
                HStack(spacing: 3) {
                    ForEach(WorkspaceViewModel.SearchScopeChoice.allCases) { scope in
                        let active = viewModel.searchScopeSelection == scope
                        Button {
                            viewModel.searchScopeSelection = scope
                            selectedIndex = 0
                            viewModel.triggerLiveSearch()
                        } label: {
                            Text(scope.rawValue)
                                .font(.system(size: 11, weight: active ? .medium : .regular))
                                .foregroundStyle(
                                    active ? theme.textPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                )
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(active ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.surfacePaneInactive.swiftUIColor)
                )

                Spacer()

                // Live Result Counter
                HStack(spacing: 6) {
                    if viewModel.isSearching {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    }
                    Text("\(viewModel.searchResults.count) results")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
            }

            // Syntax Hint Chips (`ext:swift`, `size:>10mb`, `dm:today`, `/regex/`)
            HStack(spacing: 6) {
                Text("Syntax:")
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)

                ForEach(["ext:swift", "size:>10mb", "dm:today", "/^Package/"], id: \.self) { hint in
                    Button {
                        insertSyntaxToken(hint)
                    } label: {
                        Text(hint)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(theme.textSecondary.swiftUIColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(theme.surfacePaneInactive.swiftUIColor)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(theme.borderSubtle.swiftUIColor, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 9)
    }

    @ViewBuilder
    private func searchModePill(_ mode: SearchMode, title: String, theme: ThemePalette) -> some View {
        let active = viewModel.searchMode == mode
        Button {
            viewModel.searchMode = mode
            selectedIndex = 0
            viewModel.triggerLiveSearch()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: active ? .medium : .regular))
                .foregroundStyle(active ? theme.textPrimary.swiftUIColor : theme.textSecondary.swiftUIColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(active ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func insertSyntaxToken(_ token: String) {
        if token.hasPrefix("/") && token.hasSuffix("/") {
            viewModel.commandPaletteQuery = token
        } else if viewModel.commandPaletteQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            viewModel.commandPaletteQuery = token + " "
        } else if !viewModel.commandPaletteQuery.contains(token) {
            viewModel.commandPaletteQuery += " " + token
        }
        focusGeneration &+= 1
        viewModel.triggerLiveSearch()
    }

    // MARK: - Commands Results List (`Cmd+K`)

    @ViewBuilder
    private func commandsResultsList(entries: [CommandEntry], theme: ThemePalette) -> some View {
        if entries.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                Text("No matching commands, folders, or tools")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 180)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                            let selected = idx == min(selectedIndex, max(0, entries.count - 1))
                            Button {
                                selectedIndex = idx
                                entry.perform()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: entry.sfSymbol)
                                        .font(.system(size: 13))
                                        .foregroundStyle(
                                            selected ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                        )
                                        .frame(width: 20)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.title)
                                            .font(.system(size: 13, weight: selected ? .medium : .regular))
                                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                                            .lineLimit(1)
                                        if !entry.subtitle.isEmpty {
                                            Text(entry.subtitle)
                                                .font(.system(size: 11))
                                                .foregroundStyle(theme.textTertiary.swiftUIColor)
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer()

                                    Text(entry.category)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(theme.textTertiary.swiftUIColor)

                                    if let shortcutLabel = entry.shortcutLabel {
                                        Text(shortcutLabel)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(theme.textSecondary.swiftUIColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .fill(theme.surfacePaneInactive.swiftUIColor)
                                            )
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 370)
                .onChange(of: selectedIndex) { _, newIdx in
                    proxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }

    // MARK: - Everything Search Results List (`Cmd+F`)

    @ViewBuilder
    private func everythingSearchResultsList(theme: ThemePalette) -> some View {
        let results = viewModel.searchResults
        if viewModel.commandPaletteQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 22))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                Text("Everything-Grade Direct-Disk & Content Search")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Text("Instant parallel search across filenames, ripgrep content lines, sizes, dates, and regex.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 200)
        } else if results.isEmpty && !viewModel.isSearching {
            VStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 20))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                Text("No matching files found")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 180)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { idx, result in
                            let selected = idx == min(selectedIndex, max(0, results.count - 1))
                            Button {
                                selectedIndex = idx
                                activateSearchResult(result, revealInPane: NSEvent.modifierFlags.contains(.command))
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 9) {
                                        Image(systemName: result.item.isDirectory ? "folder.fill" : "doc.text")
                                            .font(.system(size: 13))
                                            .foregroundStyle(
                                                result.item.isDirectory
                                                    ? theme.accentPrimary.swiftUIColor
                                                    : theme.textSecondary.swiftUIColor
                                            )
                                            .frame(width: 18)

                                        Text(result.item.name)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                                            .lineLimit(1)

                                        Text(abbreviateHome(result.item.url.deletingLastPathComponent().path))
                                            .font(.system(size: 11))
                                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        Spacer()

                                        if !result.item.isDirectory {
                                            Text(ByteSizeFormatter.format(result.item.size))
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(theme.textSecondary.swiftUIColor)
                                        }
                                    }

                                    if let preview = result.matchedLinePreview {
                                        HStack(spacing: 6) {
                                            if let lineNum = result.matchedLineNumber {
                                                Text("L\(lineNum)")
                                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit())
                                                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                                            }
                                            Text(preview.trimmingCharacters(in: .whitespaces))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(theme.textSecondary.swiftUIColor)
                                                .lineLimit(1)
                                        }
                                        .padding(.leading, 27)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                            .contextMenu {
                                Button("Open") {
                                    activateSearchResult(result, revealInPane: false)
                                }
                                Button("Reveal in Active Pane (⌘↩)") {
                                    activateSearchResult(result, revealInPane: true)
                                }
                                Button("Open in Editor (⇧⌘E)") {
                                    viewModel.dismissCommandPalette()
                                    viewModel.openInEditor(
                                        targetURL: result.item.url,
                                        line: result.matchedLineNumber
                                    )
                                }
                                Button("Copy POSIX Path") {
                                    viewModel.copyPOSIXPaths([result.item.url])
                                }
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 370)
                .onChange(of: selectedIndex) { _, newIdx in
                    proxy.scrollTo(newIdx, anchor: .center)
                }
            }
        }
    }

    // MARK: - Footer Hints

    @ViewBuilder
    private func paletteFooter(theme: ThemePalette) -> some View {
        HStack(spacing: 14) {
            Text("↑↓ Navigate")
            if viewModel.commandPaletteTab == .commands {
                Text("↩ Run")
                Text("⇥ Switch to Search")
            } else {
                Text("↩ Open")
                Text("⌘↩ Reveal in Pane")
                Text("⇧⌘E Open Line in Editor")
                Text("⇥ Switch to Commands")
            }
            Spacer()
            Text("⎋ Close")
        }
        .font(.system(size: 11))
        .foregroundStyle(theme.textTertiary.swiftUIColor)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.surfacePaneInactive.swiftUIColor)
    }

    // MARK: - Fuzzy Command Indexing & Actions

    private func currentListCount(commandEntries: [CommandEntry]) -> Int {
        viewModel.commandPaletteTab == .commands ? commandEntries.count : viewModel.searchResults.count
    }

    private func handleReturnKey(commandHeld: Bool, commandEntries: [CommandEntry]) {
        if viewModel.commandPaletteTab == .commands {
            guard !commandEntries.isEmpty else { return }
            let idx = min(max(0, selectedIndex), commandEntries.count - 1)
            commandEntries[idx].perform()
        } else {
            guard !viewModel.searchResults.isEmpty else { return }
            let idx = min(max(0, selectedIndex), viewModel.searchResults.count - 1)
            activateSearchResult(viewModel.searchResults[idx], revealInPane: commandHeld)
        }
    }

    private func handleOpenSearchResultInEditor() {
        guard viewModel.commandPaletteTab == .search,
              !viewModel.searchResults.isEmpty else { return }
        let idx = min(max(0, selectedIndex), viewModel.searchResults.count - 1)
        let res = viewModel.searchResults[idx]
        viewModel.dismissCommandPalette()
        viewModel.openInEditor(targetURL: res.item.url, line: res.matchedLineNumber)
    }

    private func activateSearchResult(_ result: SearchResult, revealInPane: Bool) {
        viewModel.dismissCommandPalette()
        if revealInPane {
            viewModel.openOrRevealExternalURLs([result.item.url], forceReveal: true)
        } else if result.item.isDirectory && !result.item.isPackage {
            viewModel.navigate(to: result.item.url)
        } else if result.matchedLineNumber != nil {
            viewModel.openInEditor(targetURL: result.item.url, line: result.matchedLineNumber)
        } else {
            viewModel.openItems([result.item.url])
        }
    }

    private func buildFilteredCommands(query: String) -> [CommandEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var all: [CommandEntry] = []

        // 1. Direct Path Jump if input resolves to a path on disk
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("$") || trimmed.contains("/") || trimmed.contains("\\"),
           let resolved = PathUtilities.resolveAddressInput(trimmed, relativeTo: viewModel.currentDirectoryURL),
           FileManager.default.fileExists(atPath: resolved.path) {
            all.append(CommandEntry(
                id: "jump:path:\(resolved.path)",
                title: "Go to \(resolved.path)",
                subtitle: "Direct path navigation",
                category: "Path Jump",
                sfSymbol: "arrow.right.circle.fill",
                shortcutLabel: "↩",
                score: 10_000,
                perform: { [viewModel] in
                    viewModel.dismissCommandPalette()
                    viewModel.navigate(to: resolved)
                }
            ))
        }

        // 2. All 48 Built-in Keyboard Shortcut Commands
        for spec in KeyboardShortcuts.defaults {
            all.append(CommandEntry(
                id: "cmd:\(spec.action.rawValue)",
                title: spec.title,
                subtitle: "",
                category: spec.category,
                sfSymbol: symbolForAction(spec.action),
                shortcutLabel: spec.primary.displayLabel,
                score: 100,
                perform: { [viewModel] in
                    viewModel.dismissCommandPalette()
                    viewModel.executeShortcutAction(spec.action)
                }
            ))
        }

        // 3. Extra Workspace / Sync / Settings / Rollback Commands
        all.append(CommandEntry(
            id: "extra:sync-browsing",
            title: viewModel.syncBrowsingEnabled ? "Disable Dual-Pane Sync Browsing" : "Enable Dual-Pane Sync Browsing",
            subtitle: "Mirror relative subfolder navigation across open panes",
            category: "Workspace",
            sfSymbol: "link",
            shortcutLabel: nil,
            score: 95,
            perform: { [viewModel] in
                viewModel.dismissCommandPalette()
                viewModel.syncBrowsingEnabled.toggle()
            }
        ))
        all.append(CommandEntry(
            id: "extra:save-workspace",
            title: "Save Current Workspace Preset…",
            subtitle: "Save layout and open tabs",
            category: "Workspace",
            sfSymbol: "square.and.arrow.down",
            shortcutLabel: nil,
            score: 92,
            perform: { [viewModel] in
                viewModel.dismissCommandPalette()
                viewModel.isSaveWorkspacePresented = true
            }
        ))
        all.append(CommandEntry(
            id: "extra:settings",
            title: "Settings & macOS Finder Replacement Control Center…",
            subtitle: "Theme, density, default Terminal/Editor, NSFileViewer & rollback",
            category: "System",
            sfSymbol: "gearshape",
            shortcutLabel: "⌘,",
            score: 94,
            perform: { [viewModel] in
                viewModel.dismissCommandPalette()
                viewModel.refreshFinderReplacementStatus()
                viewModel.isSettingsPresented = true
            }
        ))
        all.append(CommandEntry(
            id: "extra:strip-dsstore",
            title: "Clean .DS_Store Files in Current Folder",
            subtitle: viewModel.currentDirectoryURL.path,
            category: "Tools",
            sfSymbol: "sparkles",
            shortcutLabel: nil,
            score: 88,
            perform: { [viewModel] in
                viewModel.dismissCommandPalette()
                viewModel.stripDSStoreInCurrentDirectory(recursive: true)
            }
        ))

        // 4. Saved Workspaces
        for ws in viewModel.savedWorkspaces {
            all.append(CommandEntry(
                id: "ws:\(ws.id.uuidString)",
                title: "Load Workspace: \(ws.name)",
                subtitle: ws.layout.displayName,
                category: "Saved Workspace",
                sfSymbol: ws.layout.sfSymbol,
                shortcutLabel: nil,
                score: 90,
                perform: { [viewModel] in
                    viewModel.dismissCommandPalette()
                    viewModel.activateSavedWorkspace(ws)
                }
            ))
        }

        // 5. Favorites & Volumes
        for fav in (SidebarItem.defaultFavorites() + viewModel.customFavorites) {
            guard let url = fav.url else { continue }
            all.append(CommandEntry(
                id: "fav:\(fav.id)",
                title: "Open Favorite: \(fav.title)",
                subtitle: abbreviateHome(url.path),
                category: "Favorites",
                sfSymbol: fav.sfSymbol,
                shortcutLabel: nil,
                score: 85,
                perform: { [viewModel] in
                    viewModel.dismissCommandPalette()
                    viewModel.navigate(to: url)
                }
            ))
        }

        for vol in viewModel.volumes {
            all.append(CommandEntry(
                id: "vol:\(vol.mountPoint.path)",
                title: "Open Volume: \(vol.name)",
                subtitle: "\(ByteSizeFormatter.format(vol.availableCapacityBytes)) free",
                category: "Volumes",
                sfSymbol: vol.isInternal ? "internaldrive" : "externaldrive",
                shortcutLabel: nil,
                score: 80,
                perform: { [viewModel] in
                    viewModel.dismissCommandPalette()
                    viewModel.navigate(to: vol.mountPoint)
                }
            ))
        }

        // 6. Detected Terminals & Code Editors
        for app in viewModel.detectedApps {
            switch app.category {
            case .terminal:
                all.append(CommandEntry(
                    id: "term:\(app.id)",
                    title: "Open Current Folder in \(app.name)",
                    subtitle: viewModel.currentDirectoryURL.path,
                    category: "Terminal",
                    sfSymbol: "apple.terminal",
                    shortcutLabel: nil,
                    score: 86,
                    perform: { [viewModel] in
                        viewModel.dismissCommandPalette()
                        viewModel.openInTerminal(appID: app.id)
                    }
                ))
            case .editor, .ide:
                all.append(CommandEntry(
                    id: "edit:\(app.id)",
                    title: "Open in \(app.name)",
                    subtitle: (viewModel.selectedItemsInActivePane.first?.url ?? viewModel.currentDirectoryURL).lastPathComponent,
                    category: "Editor",
                    sfSymbol: "curlybraces",
                    shortcutLabel: nil,
                    score: 86,
                    perform: { [viewModel] in
                        viewModel.dismissCommandPalette()
                        viewModel.openInEditor(appID: app.id)
                    }
                ))
            default:
                break
            }
        }

        guard !trimmed.isEmpty else {
            return all
        }

        let qLower = trimmed.lowercased()
        return all
            .compactMap { entry -> CommandEntry? in
                if entry.id.hasPrefix("jump:path:") { return entry }
                guard let matchScore = Self.fuzzyScore(
                    queryLower: qLower,
                    candidate: "\(entry.title) \(entry.category) \(entry.subtitle)"
                ) else {
                    return nil
                }
                return CommandEntry(
                    id: entry.id,
                    title: entry.title,
                    subtitle: entry.subtitle,
                    category: entry.category,
                    sfSymbol: entry.sfSymbol,
                    shortcutLabel: entry.shortcutLabel,
                    score: entry.score + matchScore,
                    perform: entry.perform
                )
            }
            .sorted { $0.score > $1.score }
    }

    private static func fuzzyScore(queryLower: String, candidate: String) -> Int? {
        let lower = candidate.lowercased()
        if lower == queryLower { return 1_000 }
        if lower.hasPrefix(queryLower) { return 700 }
        if let range = lower.range(of: queryLower) {
            let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
            return max(300, 550 - offset * 4)
        }
        // Subsequence match
        var qIdx = queryLower.startIndex
        var consecutive = 0
        var score = 100
        for ch in lower {
            if ch == queryLower[qIdx] {
                consecutive += 1
                score += consecutive * 12
                qIdx = queryLower.index(after: qIdx)
                if qIdx == queryLower.endIndex {
                    return score
                }
            } else {
                consecutive = 0
            }
        }
        return nil
    }

    private func symbolForAction(_ action: ShortcutActionID) -> String {
        switch action {
        case .openOrEnter: "arrow.up.forward.app"
        case .goToParentDirectory: "arrow.up"
        case .navigateBack: "chevron.left"
        case .navigateForward: "chevron.right"
        case .editAddressBar: "character.cursor.ibeam"
        case .jumpHome: "house"
        case .jumpDesktop: "menubar.dock.rectangle"
        case .jumpDownloads: "arrow.down.circle"
        case .jumpApplications: "app.badge"
        case .jumpRootVolumes: "internaldrive"
        case .focusInlineFilter: "line.3.horizontal.decrease.circle"
        case .fullSearch: "magnifyingglass"
        case .inlineRename: "pencil"
        case .batchRename: "pencil.and.list.clipboard"
        case .copyItems: "doc.on.doc"
        case .cutItems: "scissors"
        case .pasteItems: "doc.on.clipboard"
        case .moveCopiedItemsHere: "arrow.right.doc.on.clipboard"
        case .duplicateItems: "plus.square.on.square"
        case .newFolder: "folder.badge.plus"
        case .newFileFromTemplate: "doc.badge.plus"
        case .moveToTrash: "trash"
        case .permanentDelete: "trash.slash"
        case .undoOperation: "arrow.uturn.backward"
        case .toggleOperationHistory: "clock.arrow.circlepath"
        case .quickLookPreview: "eye"
        case .showFileInfo: "info.circle"
        case .toggleInspectorPane: "sidebar.right"
        case .switchActivePane: "arrow.left.arrow.right.square"
        case .layoutSingle: "rectangle"
        case .layoutDualHorizontal: "rectangle.split.2x1"
        case .layoutDualVertical: "rectangle.split.1x2"
        case .layoutQuad: "rectangle.split.2x2"
        case .newTab: "plus.rectangle"
        case .closeTab: "xmark.rectangle"
        case .nextTab: "arrow.right.to.line"
        case .toggleStashShelf, .stageSelectionToShelf: "tray.and.arrow.down"
        case .openInTerminal: "apple.terminal"
        case .openInEditor: "curlybraces"
        case .copyFullPOSIXPath: "link"
        case .viewModeDetails: "list.bullet"
        case .viewModeGrid: "square.grid.2x2"
        case .viewModeColumns: "rectangle.split.3x1"
        case .toggleHiddenFiles: "eye.slash"
        case .calculateAllFolderSizes: "chart.bar.xaxis"
        case .openCommandPalette: "command"
        case .globalSummon: "sparkles"
        }
    }

    private func abbreviateHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}

// MARK: - AppKit Search TextField Intercepting Up/Down/Tab/Return/Cmd+Return/Shift+Cmd+E/Esc

final class PaletteInterceptNSTextField: NSTextField {
    var onCommandReturn: (() -> Void)?
    var onShiftCommandE: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 36 && flags == .command {
            onCommandReturn?()
            return true
        }
        if flags == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "e" {
            onShiftCommandE?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

struct PaletteQueryTextFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusGeneration: UInt64
    let textColor: NSColor
    let placeholderColor: NSColor
    let onTextChanged: (String) -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onTabSwitch: () -> Void
    let onReturn: (_ commandHeld: Bool) -> Void
    let onOpenInEditor: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PaletteInterceptNSTextField {
        let field = PaletteInterceptNSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 14, weight: .regular)
        field.textColor = textColor
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.stringValue = text
        field.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onReturn(true)
        }
        field.onShiftCommandE = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onOpenInEditor()
        }
        return field
    }

    func updateNSView(_ nsView: PaletteInterceptNSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.textColor = textColor
        nsView.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: placeholderColor,
                .font: NSFont.systemFont(ofSize: 14, weight: .regular)
            ]
        )

        if nsView.stringValue != text {
            nsView.stringValue = text
        }

        if context.coordinator.lastFocusGen != focusGeneration {
            context.coordinator.lastFocusGen = focusGeneration
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
                if let editor = nsView.currentEditor() {
                    let len = (nsView.stringValue as NSString).length
                    editor.selectedRange = NSRange(location: len, length: 0)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteQueryTextFieldRepresentable
        var lastFocusGen: UInt64 = 0

        init(parent: PaletteQueryTextFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
            parent.onTextChanged(field.stringValue)
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTabSwitch()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                let cmdHeld = NSEvent.modifierFlags.contains(.command)
                parent.onReturn(cmdHeld)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}
