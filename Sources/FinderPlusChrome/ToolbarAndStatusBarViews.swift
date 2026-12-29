import SwiftUI
import AppKit
import FinderPlusCore

// MARK: - Precision `38pt` Unified Toolbar

public struct FinderPlusToolbarView: View {
    @Bindable var viewModel: WorkspaceViewModel
    let leadingTrafficLightInset: CGFloat

    public init(viewModel: WorkspaceViewModel, leadingTrafficLightInset: CGFloat = 0) {
        self.viewModel = viewModel
        self.leadingTrafficLightInset = leadingTrafficLightInset
    }

    public var body: some View {
        let theme = viewModel.theme
        let tab = viewModel.currentTab

        HStack(spacing: 6) {
            if leadingTrafficLightInset > 0 {
                Spacer()
                    .frame(width: leadingTrafficLightInset)
            }

            // Sidebar Toggle (`Cmd+0`)
            toolbarIconButton(
                symbol: "sidebar.left",
                isActive: viewModel.settings.showNavigationSidebar,
                tooltip: "Toggle Sidebar (⌘0)",
                theme: theme
            ) {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    viewModel.settings.showNavigationSidebar.toggle()
                }
            }

            // Back / Forward / Up Navigation (`Cmd+[`, `Cmd+]`, `Cmd+Up`)
            HStack(spacing: 2) {
                toolbarIconButton(
                    symbol: "chevron.left",
                    isDisabled: tab.backHistory.isEmpty,
                    tooltip: "Back (⌘[)",
                    theme: theme
                ) {
                    viewModel.navigateBack()
                }

                toolbarIconButton(
                    symbol: "chevron.right",
                    isDisabled: tab.forwardHistory.isEmpty,
                    tooltip: "Forward (⌘])",
                    theme: theme
                ) {
                    viewModel.navigateForward()
                }

                toolbarIconButton(
                    symbol: "chevron.up",
                    isDisabled: tab.directoryURL.standardizedFileURL.path == "/",
                    tooltip: "Go to Enclosing Folder (⌫ / ⌘↑)",
                    theme: theme
                ) {
                    viewModel.navigateUp()
                }
            }

            // Windows-11-Grade Dual-Mode Breadcrumb & Raw Path Address Bar
            AddressBarView(viewModel: viewModel)
                .frame(minWidth: 220, maxWidth: .infinity)

            // View Mode Segmented Strip (`Details` / `Grid` / `Columns`)
            segmentedIconGroup(theme: theme) {
                ForEach(ViewMode.allCases) { mode in
                    let selected = tab.viewMode == mode
                    Button {
                        viewModel.setViewMode(mode)
                    } label: {
                        Image(systemName: mode.sfSymbol)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                            .foregroundStyle(
                                selected ? theme.textPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                            )
                            .frame(width: 24, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(selected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(mode.displayName) (⌘\(mode.shortcutDigit))")
                }
            }

            // Multi-Pane Layout Strip (`1` / `2H` / `2V` / `4`) + Sync Browsing Lock
            segmentedIconGroup(theme: theme) {
                ForEach(PaneLayout.allCases) { paneLayout in
                    let selected = viewModel.layout == paneLayout
                    Button {
                        viewModel.setLayout(paneLayout)
                    } label: {
                        Image(systemName: paneLayout.sfSymbol)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                            .foregroundStyle(
                                selected ? theme.textPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                            )
                            .frame(width: 24, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(selected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("\(paneLayout.displayName) (⌃⌘\(paneLayout.shortcutIndex))")
                }

                if viewModel.layout.paneCount >= 2 {
                    Divider()
                        .frame(height: 14)
                        .overlay(theme.borderSubtle.swiftUIColor)

                    Button {
                        viewModel.syncBrowsingEnabled.toggle()
                        viewModel.showTransientStatus(
                            viewModel.syncBrowsingEnabled
                                ? "Sync Browsing enabled across panes"
                                : "Sync Browsing disabled"
                        )
                    } label: {
                        Image(systemName: viewModel.syncBrowsingEnabled ? "link.circle.fill" : "link")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                viewModel.syncBrowsingEnabled
                                    ? theme.accentPrimary.swiftUIColor
                                    : theme.textSecondary.swiftUIColor
                            )
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Dual/Multi-Pane Sync Browsing")
                }
            }

            // New Folder / New File Template Menu
            Menu {
                Button {
                    viewModel.requestNewFolder()
                } label: {
                    Label("New Folder… (⇧⌘N)", systemImage: "folder.badge.plus")
                }

                Button {
                    viewModel.requestNewFile()
                } label: {
                    Label("New File Dialog… (⌥⌘N)", systemImage: "doc.badge.plus")
                }

                Divider()

                ForEach(NewFileTemplate.builtInTemplates) { template in
                    Button {
                        viewModel.requestNewFile(template: template)
                    } label: {
                        Label(template.displayName, systemImage: template.sfSymbol)
                    }
                }
            } label: {
                Image(systemName: "plus.square")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                    .frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .help("New Folder (⇧⌘N) / New File from Template (⌥⌘N)")

            // Quick Terminal & Editor Launchers
            HStack(spacing: 2) {
                toolbarIconButton(
                    symbol: "apple.terminal",
                    tooltip: "Open Current Folder in Terminal (⇧⌘M)",
                    theme: theme
                ) {
                    viewModel.openInTerminal()
                }
                .contextMenu {
                    let terminals = viewModel.detectedApps.filter { $0.category == .terminal }
                    ForEach(terminals) { app in
                        Button("Open in \(app.name)") {
                            viewModel.openInTerminal(appID: app.id)
                        }
                    }
                }

                toolbarIconButton(
                    symbol: "curlybraces",
                    tooltip: "Open in Code Editor (⇧⌘E)",
                    theme: theme
                ) {
                    viewModel.openInEditor()
                }
                .contextMenu {
                    let editors = viewModel.detectedApps.filter { $0.category == .editor || $0.category == .ide }
                    ForEach(editors) { app in
                        Button("Open in \(app.name)") {
                            viewModel.openInEditor(appID: app.id)
                        }
                    }
                }
            }

            // `0ms` `Cmd+K` Search / Command Palette Pill
            Button {
                viewModel.presentCommandPalette(tab: .commands)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                    Text("⌘K")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(theme.surfacePaneInactive.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Command Palette (⌘K) • Direct-Disk Everything Search (⌘F)")
            .contextMenu {
                Button("Command Palette (⌘K)") {
                    viewModel.presentCommandPalette(tab: .commands)
                }
                Button("Everything Search (⌘F)") {
                    viewModel.presentCommandPalette(tab: .search)
                }
            }

            // Footprints Undo History Popover (`Cmd+Y`)
            toolbarIconButton(
                symbol: "clock.arrow.circlepath",
                isActive: viewModel.isFootprintsPopoverPresented,
                tooltip: "Footprints Undo History (⌘Y)",
                theme: theme
            ) {
                viewModel.isFootprintsPopoverPresented.toggle()
            }
            .popover(isPresented: $viewModel.isFootprintsPopoverPresented, arrowEdge: .bottom) {
                FootprintsHistoryPopoverView(viewModel: viewModel)
            }

            // Stash Shelf Toggle (`Shift+Cmd+S`)
            Button {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    viewModel.settings.showStashShelf.toggle()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 12, weight: .regular))
                    if !viewModel.shelfItems.isEmpty {
                        Text("\(viewModel.shelfItems.count)")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(theme.accentPrimary.swiftUIColor.opacity(0.22)))
                    }
                }
                .foregroundStyle(
                    viewModel.settings.showStashShelf
                        ? theme.accentPrimary.swiftUIColor
                        : theme.textSecondary.swiftUIColor
                )
                .padding(.horizontal, 5)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            viewModel.settings.showStashShelf
                                ? theme.selectionActivePaneBg.swiftUIColor
                                : Color.clear
                        )
                )
            }
            .buttonStyle(.plain)
            .help("Toggle Stash Shelf (⇧⌘S)")

            // Right QuickLook & Metadata Inspector Toggle (`Option+Cmd+I`)
            toolbarIconButton(
                symbol: "sidebar.right",
                isActive: viewModel.settings.showInspectorSidebar,
                tooltip: "Toggle Inspector Pane (⌥⌘I)",
                theme: theme
            ) {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    viewModel.settings.showInspectorSidebar.toggle()
                }
            }

            // Settings & Finder Replacement Control Center (`Cmd+,`)
            toolbarIconButton(
                symbol: "gearshape",
                tooltip: "Settings & Finder Replacement (⌘,)",
                theme: theme
            ) {
                viewModel.refreshFinderReplacementStatus()
                viewModel.isSettingsPresented = true
            }
        }
        .padding(.horizontal, 10)
        .frame(height: ThemeTokens.unifiedToolbarHeight)
        .background(theme.surfaceWindowBg.swiftUIColor)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.borderSubtle.swiftUIColor)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func segmentedIconGroup<Content: View>(
        theme: ThemePalette,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 2) {
            content()
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfacePaneInactive.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.borderSubtle.swiftUIColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func toolbarIconButton(
        symbol: String,
        isActive: Bool = false,
        isDisabled: Bool = false,
        tooltip: String,
        theme: ThemePalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                .foregroundStyle(
                    isDisabled
                        ? theme.textDisabled.swiftUIColor
                        : (isActive ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor)
                )
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActive ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(tooltip)
    }
}

// MARK: - `24pt` Tabular-Nums Precision Status Bar

public struct FinderPlusStatusBarView: View {
    @Bindable var viewModel: WorkspaceViewModel

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let state = viewModel.currentPaneState
        let tab = viewModel.currentTab
        let selectedItems = viewModel.selectedItemsInActivePane
        let selectedBytes = selectedItems.reduce(Int64(0)) { sum, item in
            if item.isDirectory, let known = state.folderSizes[item.url]?.logicalBytes {
                return sum + known
            }
            return sum + item.size
        }

        HStack(spacing: 10) {
            // 1. Item Count + Hidden Count (`tabular-nums`)
            HStack(spacing: 5) {
                Text("\(state.displayedItems.count) item\(state.displayedItems.count == 1 ? "" : "s")")
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(theme.textSecondary.swiftUIColor)

                if state.hiddenCount > 0 {
                    Button {
                        viewModel.settings.showHiddenFiles.toggle()
                    } label: {
                        Text(
                            viewModel.settings.showHiddenFiles
                                ? "(\(state.hiddenCount) hidden shown)"
                                : "(+\(state.hiddenCount) hidden)"
                        )
                        .font(.system(size: 11, weight: .regular).monospacedDigit())
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Hidden Dotfiles (⇧⌘.)")
                }
            }

            // 2. Selected Count & Byte Sum
            if !selectedItems.isEmpty {
                statusDivider(theme: theme)
                Text("\(selectedItems.count) selected • \(ByteSizeFormatter.format(selectedBytes))")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
            }

            // 3. Cut Pending Indicator
            if let clip = viewModel.clipboardOperation, clip.isCut, !clip.sourceURLs.isEmpty {
                statusDivider(theme: theme)
                Button {
                    viewModel.cancelCut()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "scissors")
                            .font(.system(size: 10))
                        Text("\(clip.sourceURLs.count) cut pending ×")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                    }
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                }
                .buttonStyle(.plain)
                .help("Press Esc or click to cancel Cut")
            }

            // 4. Active Tag Filter Pill
            if let tagFilter = viewModel.activeTagFilter {
                statusDivider(theme: theme)
                Button {
                    viewModel.setTagFilter(nil)
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(RGBAColor(hex: tagFilter.color.dotHex).swiftUIColor)
                            .frame(width: 7, height: 7)
                        Text("Tag: \(tagFilter.name) ×")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                    }
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 8)

            // 5. Transient Status Message
            if let statusMsg = viewModel.transientStatusMessage {
                Text(statusMsg)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                statusDivider(theme: theme)
            }

            // 6. Git Branch & Dirty Indicator
            if let git = state.gitStatus {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                    Text(git.branchName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Circle()
                        .fill(
                            git.isDirty
                                ? theme.statusGitModified.swiftUIColor
                                : theme.statusGitAdded.swiftUIColor
                        )
                        .frame(width: 6, height: 6)
                    if git.modifiedCount + git.stagedCount + git.untrackedCount > 0 {
                        Text("\(git.modifiedCount + git.stagedCount + git.untrackedCount)Δ")
                            .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                            .foregroundStyle(theme.textSecondary.swiftUIColor)
                    }
                }
                .help(
                    git.isDirty
                        ? "Git: \(git.modifiedCount) modified, \(git.stagedCount) staged, \(git.untrackedCount) untracked"
                        : "Git working tree clean"
                )
                statusDivider(theme: theme)
            }

            // 7. Sort & Folders-First Indicator
            Menu {
                Toggle("Folders Always on Top", isOn: $viewModel.settings.foldersAlwaysOnTop)
                Divider()
                ForEach(SortField.allCases, id: \.self) { field in
                    Button {
                        let next = tab.sortDescriptor.toggled(for: field)
                        viewModel.setSortDescriptor(next)
                    } label: {
                        HStack {
                            Text(field.displayTitle)
                            if tab.sortDescriptor.field == field {
                                Text(tab.sortDescriptor.ascending ? "▲" : "▼")
                            }
                        }
                    }
                }
            } label: {
                Text(
                    "\(viewModel.settings.foldersAlwaysOnTop ? "Folders First • " : "")\(tab.sortDescriptor.field.displayTitle) \(tab.sortDescriptor.ascending ? "▲" : "▼")"
                )
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(theme.textSecondary.swiftUIColor)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            // 8. Volume Free Space
            if let vol = viewModel.activeVolumeInfo {
                statusDivider(theme: theme)
                Text("\(ByteSizeFormatter.format(vol.availableCapacityBytes)) free")
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
            }

            // 9. Live Process Physical Memory Footprint Badge (`TASK_VM_INFO` `phys_footprint`)
            statusDivider(theme: theme)
            Text(ProcessMemorySampler.formattedFootprintBadge(bytes: viewModel.ramFootprintBytes))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.surfacePaneInactive.swiftUIColor)
                )
                .help("Live physical memory footprint sampled via Darwin TASK_VM_INFO phys_footprint")
        }
        .padding(.horizontal, 10)
        .frame(height: ThemeTokens.statusBarHeight)
        .background(theme.surfaceWindowBg.swiftUIColor)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.borderSubtle.swiftUIColor)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private func statusDivider(theme: ThemePalette) -> some View {
        Rectangle()
            .fill(theme.borderSubtle.swiftUIColor)
            .frame(width: 1, height: 11)
    }
}
