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
        let lang = viewModel.settings.language

        HStack(spacing: 6) {
            if leadingTrafficLightInset > 0 {
                Spacer()
                    .frame(width: leadingTrafficLightInset)
            }

            // Sidebar Toggle (`Cmd+0`)
            toolbarIconButton(
                symbol: "sidebar.left",
                isActive: viewModel.settings.showNavigationSidebar,
                tooltip: L10n.tr(lang, zh: "切换侧边栏 (⌘0)", en: "Toggle Sidebar (⌘0)"),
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
                    tooltip: L10n.tr(lang, zh: "后退 (⌘[)", en: "Back (⌘[)"),
                    theme: theme
                ) {
                    viewModel.navigateBack()
                }

                toolbarIconButton(
                    symbol: "chevron.right",
                    isDisabled: tab.forwardHistory.isEmpty,
                    tooltip: L10n.tr(lang, zh: "前进 (⌘])", en: "Forward (⌘])"),
                    theme: theme
                ) {
                    viewModel.navigateForward()
                }

                toolbarIconButton(
                    symbol: "chevron.up",
                    isDisabled: tab.directoryURL.standardizedFileURL.path == "/",
                    tooltip: L10n.tr(lang, zh: "返回上一级目录 (⌫ / ⌘↑)", en: "Go to Enclosing Folder (⌫ / ⌘↑)"),
                    theme: theme
                ) {
                    viewModel.navigateUp()
                }
            }

            // Windows-11-Grade Dual-Mode Breadcrumb & Raw Path Address Bar
            AddressBarView(viewModel: viewModel)
                .frame(minWidth: 180, maxWidth: .infinity)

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
                    .help("\(mode.localizedName(lang)) (⌘\(mode.shortcutDigit))")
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
                    .help("\(paneLayout.localizedName(lang)) (⌃⌘\(paneLayout.shortcutIndex))")
                }

                if viewModel.layout.paneCount >= 2 {
                    Divider()
                        .frame(height: 14)
                        .overlay(theme.borderSubtle.swiftUIColor)

                    Button {
                        viewModel.syncBrowsingEnabled.toggle()
                        viewModel.showTransientStatus(
                            viewModel.syncBrowsingEnabled
                                ? L10n.tr(lang, zh: "已开启多窗格同步浏览", en: "Sync Browsing enabled across panes")
                                : L10n.tr(lang, zh: "已关闭多窗格同步浏览", en: "Sync Browsing disabled")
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
                    .help(L10n.tr(lang, zh: "切换双栏/多栏同步浏览", en: "Toggle Dual/Multi-Pane Sync Browsing"))
                }
            }

            // New Folder / New File Template Menu
            Menu {
                Button {
                    viewModel.requestNewFolder()
                } label: {
                    Label(
                        L10n.tr(lang, zh: "新建文件夹… (⇧⌘N)", en: "New Folder… (⇧⌘N)"),
                        systemImage: "folder.badge.plus"
                    )
                }

                Button {
                    viewModel.requestNewFile()
                } label: {
                    Label(
                        L10n.tr(lang, zh: "新建文件… (⌥⌘N)", en: "New File… (⌥⌘N)"),
                        systemImage: "doc.badge.plus"
                    )
                }

                Divider()

                ForEach(NewFileTemplate.builtInTemplates) { template in
                    Button {
                        viewModel.requestNewFile(template: template)
                    } label: {
                        Label(template.localizedName(lang), systemImage: template.sfSymbol)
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
            .help(L10n.tr(lang, zh: "新建文件夹 (⇧⌘N) / 从模板新建文件 (⌥⌘N)", en: "New Folder (⇧⌘N) / New File from Template (⌥⌘N)"))

            // Quick Terminal & Editor Launchers
            HStack(spacing: 2) {
                toolbarIconButton(
                    symbol: "apple.terminal",
                    tooltip: L10n.tr(lang, zh: "在终端中打开当前目录 (⇧⌘M)", en: "Open Current Folder in Terminal (⇧⌘M)"),
                    theme: theme
                ) {
                    viewModel.openInTerminal()
                }
                .contextMenu {
                    let terminals = viewModel.detectedApps.filter { $0.category == .terminal }
                    ForEach(terminals) { app in
                        Button(L10n.tr(lang, zh: "在 \(app.name) 中打开", en: "Open in \(app.name)")) {
                            viewModel.openInTerminal(appID: app.id)
                        }
                    }
                }

                toolbarIconButton(
                    symbol: "curlybraces",
                    tooltip: L10n.tr(lang, zh: "在代码编辑器中打开 (⇧⌘E)", en: "Open in Code Editor (⇧⌘E)"),
                    theme: theme
                ) {
                    viewModel.openInEditor()
                }
                .contextMenu {
                    let editors = viewModel.detectedApps.filter { $0.category == .editor || $0.category == .ide }
                    ForEach(editors) { app in
                        Button(L10n.tr(lang, zh: "使用 \(app.name) 打开", en: "Open in \(app.name)")) {
                            viewModel.openInEditor(appID: app.id)
                        }
                    }
                }
            }

            // 1) Primary Direct-Disk File Search Pill (`🔍 搜索 ⌘F` / `🔍 Search ⌘F`) -> opens `.search` directly!
            Button {
                viewModel.presentCommandPalette(tab: .search)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                    Text(L10n.tr(lang, zh: "搜索", en: "Search"))
                        .font(.system(size: 11, weight: .medium))
                    Text("⌘F")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                }
                .foregroundStyle(theme.textPrimary.swiftUIColor)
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
            .fixedSize()
            .help(L10n.tr(lang, zh: "搜索文件与内容 (⌘F)", en: "Direct-Disk File & Content Search (⌘F)"))

            // 2) Compact Command Palette Pill (`⌘K`) -> opens `.commands`!
            Button {
                viewModel.presentCommandPalette(tab: .commands)
            } label: {
                Text("⌘K")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(theme.surfacePaneInactive.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(theme.borderSubtle.swiftUIColor, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L10n.tr(lang, zh: "命令面板与快速跳转 (⌘K)", en: "Command Palette & Quick Jump (⌘K)"))

            // Footprints Undo History Popover (`Cmd+Y`)
            toolbarIconButton(
                symbol: "clock.arrow.circlepath",
                isActive: viewModel.isFootprintsPopoverPresented,
                tooltip: L10n.tr(lang, zh: "操作足迹历史 (⌘Y)", en: "Footprints Undo History (⌘Y)"),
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
            .help(L10n.tr(lang, zh: "切换暂存架 (⇧⌘S)", en: "Toggle Stash Shelf (⇧⌘S)"))

            // Right QuickLook & Metadata Inspector Toggle (`Option+Cmd+I`)
            toolbarIconButton(
                symbol: "sidebar.right",
                isActive: viewModel.settings.showInspectorSidebar,
                tooltip: L10n.tr(lang, zh: "切换右侧检查器 (⌥⌘I)", en: "Toggle Inspector Pane (⌥⌘I)"),
                theme: theme
            ) {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    viewModel.settings.showInspectorSidebar.toggle()
                }
            }

            // 3) 1-Click Language Toggle Pill (`中` / `EN`) in `0ms`!
            Button {
                viewModel.toggleLanguage()
            } label: {
                Text(lang.shortBadge)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                    .frame(minWidth: 24, minHeight: 22)
                    .padding(.horizontal, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(theme.surfacePaneInactive.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(theme.borderSubtle.swiftUIColor, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(lang.isChinese ? "切换为英文 (Switch to English)" : "Switch to 简体中文")

            // Settings & Finder Replacement Control Center (`Cmd+,`)
            toolbarIconButton(
                symbol: "gearshape",
                tooltip: L10n.tr(lang, zh: "设置与系统访达替换 (⌘,)", en: "Settings & Finder Replacement (⌘,)"),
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
        let lang = viewModel.settings.language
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
                Text(
                    L10n.tr(
                        lang,
                        zh: "\(state.displayedItems.count) 项",
                        en: "\(state.displayedItems.count) item\(state.displayedItems.count == 1 ? "" : "s")"
                    )
                )
                .font(.system(size: 11, weight: .regular).monospacedDigit())
                .foregroundStyle(theme.textSecondary.swiftUIColor)

                if state.hiddenCount > 0 {
                    Button {
                        viewModel.settings.showHiddenFiles.toggle()
                    } label: {
                        Text(
                            viewModel.settings.showHiddenFiles
                                ? L10n.tr(
                                    lang,
                                    zh: "(已显示 \(state.hiddenCount) 隐藏)",
                                    en: "(\(state.hiddenCount) hidden shown)"
                                )
                                : L10n.tr(
                                    lang,
                                    zh: "(+\(state.hiddenCount) 隐藏)",
                                    en: "(+\(state.hiddenCount) hidden)"
                                )
                        )
                        .font(.system(size: 11, weight: .regular).monospacedDigit())
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr(lang, zh: "显示 / 隐藏点文件 (⇧⌘.)", en: "Toggle Hidden Dotfiles (⇧⌘.)"))
                }
            }

            // 2. Selected Count & Byte Sum
            if !selectedItems.isEmpty {
                statusDivider(theme: theme)
                Text(
                    L10n.tr(
                        lang,
                        zh: "已选 \(selectedItems.count) 项 • \(ByteSizeFormatter.format(selectedBytes))",
                        en: "\(selectedItems.count) selected • \(ByteSizeFormatter.format(selectedBytes))"
                    )
                )
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(theme.textPrimary.swiftUIColor)
            }

            // 3. Cut Pending Indicator
            let cutCount = viewModel.activeAuthorizedCutCount
            if cutCount > 0 {
                statusDivider(theme: theme)
                Button {
                    viewModel.cancelCut()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "scissors")
                            .font(.system(size: 10))
                        Text(L10n.tr(lang, zh: "待剪切 \(cutCount) ×", en: "Cut \(cutCount) ×"))
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                    }
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                }
                .buttonStyle(.plain)
                .help(L10n.tr(lang, zh: "按 Esc 或点击取消剪切", en: "Press Esc or click to cancel Cut"))
            }

            // 4. Active Tag Filter Pill
            if let tagFilter = viewModel.activeTagFilter {
                let localizedTagName: String = {
                    if tagFilter.color != .none,
                       tagFilter.name.caseInsensitiveCompare(tagFilter.color.displayName) == .orderedSame {
                        return tagFilter.color.localizedName(lang)
                    }
                    return tagFilter.name
                }()
                statusDivider(theme: theme)
                Button {
                    viewModel.setTagFilter(nil)
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(RGBAColor(hex: tagFilter.color.dotHex).swiftUIColor)
                            .frame(width: 7, height: 7)
                        Text(L10n.tr(lang, zh: "标签: \(localizedTagName) ×", en: "Tag: \(localizedTagName) ×"))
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
                        ? L10n.tr(
                            lang,
                            zh: "Git: \(git.modifiedCount) 已修改, \(git.stagedCount) 已暂存, \(git.untrackedCount) 未跟踪",
                            en: "Git: \(git.modifiedCount) modified, \(git.stagedCount) staged, \(git.untrackedCount) untracked"
                        )
                        : L10n.tr(lang, zh: "Git 工作区干净", en: "Git working tree clean")
                )
                statusDivider(theme: theme)
            }

            // 7. Sort & Folders-First Indicator
            Menu {
                Toggle(
                    L10n.tr(lang, zh: "文件夹始终置顶", en: "Folders Always on Top"),
                    isOn: $viewModel.settings.foldersAlwaysOnTop
                )
                Divider()
                ForEach(SortField.allCases, id: \.self) { field in
                    Button {
                        let next = tab.sortDescriptor.toggled(for: field)
                        viewModel.setSortDescriptor(next)
                    } label: {
                        HStack {
                            Text(field.localizedTitle(lang))
                            if tab.sortDescriptor.field == field {
                                Text(tab.sortDescriptor.ascending ? "▲" : "▼")
                            }
                        }
                    }
                }
            } label: {
                let foldersFirstPrefix = viewModel.settings.foldersAlwaysOnTop
                    ? L10n.tr(lang, zh: "文件夹置顶 • ", en: "Folders First • ")
                    : ""
                Text(
                    "\(foldersFirstPrefix)\(tab.sortDescriptor.field.localizedTitle(lang)) \(tab.sortDescriptor.ascending ? "▲" : "▼")"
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
                Text(
                    L10n.tr(
                        lang,
                        zh: "\(ByteSizeFormatter.format(vol.availableCapacityBytes)) 可用",
                        en: "\(ByteSizeFormatter.format(vol.availableCapacityBytes)) free"
                    )
                )
                .font(.system(size: 11, weight: .regular).monospacedDigit())
                .foregroundStyle(theme.textSecondary.swiftUIColor)
            }

            // 9. Live Process Physical Memory Footprint Badge (`TASK_VM_INFO` `phys_footprint`)
            statusDivider(theme: theme)
            Text(ProcessMemorySampler.formattedFootprintBadge(bytes: viewModel.ramFootprintBytes, language: lang))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.surfacePaneInactive.swiftUIColor)
                )
                .help(
                    L10n.tr(
                        lang,
                        zh: "当前进程实时物理内存占用 (Darwin TASK_VM_INFO phys_footprint)",
                        en: "Live physical memory footprint sampled via Darwin TASK_VM_INFO phys_footprint"
                    )
                )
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
