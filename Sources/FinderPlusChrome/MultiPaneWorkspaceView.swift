import SwiftUI
import AppKit
import FinderPlusCore
import FinderPlusBrowserUI

// MARK: - Multi-Pane Split Workspace (`1` / `2H` / `2V` / `4` in `0ms`)

public struct MultiPaneWorkspaceView: View {
    @Bindable var viewModel: WorkspaceViewModel

    @ViewState private var horizontalSplit: CGFloat = 0.5
    @ViewState private var verticalSplit: CGFloat = 0.5
    @ViewState private var quadBottomHorizontalSplit: CGFloat = 0.5

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme

        GeometryReader { geo in
            switch viewModel.layout {
            case .single:
                BrowserPaneSlotContainerView(slot: .primary, viewModel: viewModel)
                    .frame(width: geo.size.width, height: geo.size.height)

            case .dualHorizontal:
                horizontalPair(
                    leftSlot: .primary,
                    rightSlot: .secondary,
                    ratio: $horizontalSplit,
                    totalWidth: geo.size.width,
                    totalHeight: geo.size.height,
                    theme: theme
                )

            case .dualVertical:
                let dividerHeight: CGFloat = 5
                let topHeight = max(120, (geo.size.height - dividerHeight) * verticalSplit)
                let bottomHeight = max(120, geo.size.height - dividerHeight - topHeight)

                VStack(spacing: 0) {
                    BrowserPaneSlotContainerView(slot: .primary, viewModel: viewModel)
                        .frame(width: geo.size.width, height: topHeight)

                    paneSplitter(isVerticalDivider: false, theme: theme)
                        .frame(width: geo.size.width, height: dividerHeight)
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { value in
                                    let newRatio = (topHeight + value.translation.height) / max(1, geo.size.height)
                                    verticalSplit = min(0.80, max(0.20, newRatio))
                                }
                        )
                        .onTapGesture(count: 2) {
                            verticalSplit = 0.5
                        }

                    BrowserPaneSlotContainerView(slot: .secondary, viewModel: viewModel)
                        .frame(width: geo.size.width, height: bottomHeight)
                }

            case .quad:
                let dividerHeight: CGFloat = 5
                let topHeight = max(110, (geo.size.height - dividerHeight) * verticalSplit)
                let bottomHeight = max(110, geo.size.height - dividerHeight - topHeight)

                VStack(spacing: 0) {
                    horizontalPair(
                        leftSlot: .primary,
                        rightSlot: .secondary,
                        ratio: $horizontalSplit,
                        totalWidth: geo.size.width,
                        totalHeight: topHeight,
                        theme: theme
                    )

                    paneSplitter(isVerticalDivider: false, theme: theme)
                        .frame(width: geo.size.width, height: dividerHeight)
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { value in
                                    let newRatio = (topHeight + value.translation.height) / max(1, geo.size.height)
                                    verticalSplit = min(0.80, max(0.20, newRatio))
                                }
                        )
                        .onTapGesture(count: 2) {
                            verticalSplit = 0.5
                        }

                    horizontalPair(
                        leftSlot: .tertiary,
                        rightSlot: .quaternary,
                        ratio: $quadBottomHorizontalSplit,
                        totalWidth: geo.size.width,
                        totalHeight: bottomHeight,
                        theme: theme
                    )
                }
            }
        }
        .background(theme.surfaceWindowBg.swiftUIColor)
    }

    @ViewBuilder
    private func horizontalPair(
        leftSlot: PaneSlot,
        rightSlot: PaneSlot,
        ratio: Binding<CGFloat>,
        totalWidth: CGFloat,
        totalHeight: CGFloat,
        theme: ThemePalette
    ) -> some View {
        let dividerWidth: CGFloat = 5
        let leftWidth = max(180, (totalWidth - dividerWidth) * ratio.wrappedValue)
        let rightWidth = max(180, totalWidth - dividerWidth - leftWidth)

        HStack(spacing: 0) {
            BrowserPaneSlotContainerView(slot: leftSlot, viewModel: viewModel)
                .frame(width: leftWidth, height: totalHeight)

            paneSplitter(isVerticalDivider: true, theme: theme)
                .frame(width: dividerWidth, height: totalHeight)
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            let newRatio = (leftWidth + value.translation.width) / max(1, totalWidth)
                            ratio.wrappedValue = min(0.80, max(0.20, newRatio))
                        }
                )
                .onTapGesture(count: 2) {
                    ratio.wrappedValue = 0.5
                }

            BrowserPaneSlotContainerView(slot: rightSlot, viewModel: viewModel)
                .frame(width: rightWidth, height: totalHeight)
        }
    }

    @ViewBuilder
    private func paneSplitter(isVerticalDivider: Bool, theme: ThemePalette) -> some View {
        ZStack {
            theme.surfaceWindowBg.swiftUIColor
            Rectangle()
                .fill(theme.borderSubtle.swiftUIColor)
                .frame(
                    width: isVerticalDivider ? 1 : nil,
                    height: isVerticalDivider ? nil : 1
                )
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                (isVerticalDivider ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else {
                NSCursor.pop()
            }
        }
    }
}

// MARK: - Individual Pane Container (`28pt` Tab Bar + Active Focus Ring + Browser Pane)

struct BrowserPaneSlotContainerView: View {
    let slot: PaneSlot
    @Bindable var viewModel: WorkspaceViewModel

    var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language
        let isActive = viewModel.activeSlot == slot
        let isMultiPane = viewModel.layout != .single
        let config = viewModel.makePaneConfiguration(for: slot)
        let callbacks = viewModel.makePaneCallbacks(for: slot)
        let paneTabs = viewModel.tabs(for: slot)
        let activeTab = viewModel.activeTab(for: slot)

        VStack(spacing: 0) {
            // Per-Pane Multi-Tab Bar (`28pt`) + Inline Filter Chip
            paneTabHeaderBar(
                paneTabs: paneTabs,
                activeTab: activeTab,
                isActivePane: isActive,
                isMultiPane: isMultiPane,
                theme: theme,
                lang: lang
            )

            // 120Hz Virtualized File Browser Engine (`FinderPlusBrowserUI`) + Inline Error Guard
            ZStack {
                FileBrowserPaneView(
                    configuration: config,
                    services: viewModel.services,
                    callbacks: callbacks
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let errorMsg = viewModel.paneStates[slot]?.errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(theme.statusDestructive.swiftUIColor)
                        Text(L10n.tr(lang, zh: "无法打开文件夹", en: "Cannot Open Folder"))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                        Text(errorMsg)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textSecondary.swiftUIColor)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                        HStack(spacing: 8) {
                            if activeTab.directoryURL.standardizedFileURL.path != "/" {
                                Button(L10n.tr(lang, zh: "返回上一级目录", en: "Go to Enclosing Folder")) {
                                    viewModel.navigateUp(in: slot)
                                }
                            }
                            Button(L10n.tr(lang, zh: "重试", en: "Retry")) {
                                viewModel.reloadDirectory(in: slot, preserveSelection: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.accentPrimary.swiftUIColor)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        (isActive ? theme.surfacePaneActive : theme.surfacePaneInactive).swiftUIColor
                    )
                }
            }
        }
        .background(
            (isActive ? theme.surfacePaneActive : theme.surfacePaneInactive).swiftUIColor
        )
        .overlay {
            if isMultiPane {
                RoundedRectangle(cornerRadius: 0)
                    .strokeBorder(
                        isActive ? theme.borderPaneFocus.swiftUIColor : theme.borderSubtle.swiftUIColor,
                        lineWidth: ThemeTokens.activePaneFocusRingWidth
                    )
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            TapGesture().onEnded {
                if !isActive {
                    viewModel.activatePane(slot)
                }
            }
        )
    }

    @ViewBuilder
    private func paneTabHeaderBar(
        paneTabs: [PaneTabModel],
        activeTab: PaneTabModel,
        isActivePane: Bool,
        isMultiPane: Bool,
        theme: ThemePalette,
        lang: AppLanguage
    ) -> some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(paneTabs) { tab in
                        let isSelectedTab = tab.id == activeTab.id

                        HStack(spacing: 5) {
                            Button {
                                viewModel.selectTab(id: tab.id, in: slot)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: tab.isPinned ? "pin.fill" : "folder.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(
                                            isSelectedTab && isActivePane
                                                ? theme.accentPrimary.swiftUIColor
                                                : theme.textTertiary.swiftUIColor
                                        )
                                    Text(tab.displayTitle)
                                        .font(.system(size: 12, weight: isSelectedTab ? .medium : .regular))
                                        .foregroundStyle(
                                            isSelectedTab
                                                ? theme.textPrimary.swiftUIColor
                                                : theme.textSecondary.swiftUIColor
                                        )
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)

                            if paneTabs.count > 1 && !tab.isPinned {
                                Button {
                                    viewModel.closeTab(id: tab.id, in: slot)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                                        .frame(width: 14, height: 14)
                                }
                                .buttonStyle(.plain)
                                .help(L10n.tr(lang, zh: "关闭标签页 ⌘W", en: "Close Tab ⌘W"))
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(
                                    isSelectedTab
                                        ? (isActivePane
                                            ? theme.selectionActivePaneBg.swiftUIColor
                                            : theme.surfacePaneActive.swiftUIColor)
                                        : Color.clear
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    isSelectedTab ? theme.borderStrong.swiftUIColor : Color.clear,
                                    lineWidth: 1
                                )
                        )
                        .contextMenu {
                            Button(L10n.tr(lang, zh: "新建标签页", en: "New Tab")) {
                                viewModel.createNewTab(in: slot)
                            }
                            Button(L10n.tr(lang, zh: "复制标签页", en: "Duplicate Tab")) {
                                viewModel.createNewTab(in: slot, directoryURL: tab.directoryURL)
                            }
                            Button(
                                tab.isPinned
                                    ? L10n.tr(lang, zh: "取消固定标签页", en: "Unpin Tab")
                                    : L10n.tr(lang, zh: "固定标签页", en: "Pin Tab")
                            ) {
                                viewModel.togglePinTab(id: tab.id, in: slot)
                            }
                            Divider()
                            Button(L10n.tr(lang, zh: "复制文件夹路径", en: "Copy Folder Path")) {
                                viewModel.copyPOSIXPaths([tab.directoryURL])
                            }
                            if paneTabs.count > 1 {
                                Divider()
                                Button(L10n.tr(lang, zh: "关闭标签页", en: "Close Tab")) {
                                    viewModel.closeTab(id: tab.id, in: slot)
                                }
                                Button(L10n.tr(lang, zh: "关闭其他标签页", en: "Close Other Tabs")) {
                                    viewModel.closeOtherTabs(keeping: tab.id, in: slot)
                                }
                            }
                        }
                    }

                    // `+` New Tab Button (`Cmd+T`)
                    Button {
                        viewModel.createNewTab(in: slot)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.textSecondary.swiftUIColor)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr(lang, zh: "新建标签页 ⌘T", en: "New Tab ⌘T"))
                }
            }

            Spacer(minLength: 4)

            // Instant Inline Filter Input (`/`)
            if !activeTab.inlineFilterText.isEmpty || (isActivePane && viewModel.isEditingInlineFilter) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.accentPrimary.swiftUIColor)

                    TextField(
                        L10n.tr(lang, zh: "筛选当前目录…", en: "Filter…"),
                        text: Binding(
                            get: { activeTab.inlineFilterText },
                            set: { viewModel.setInlineFilter($0, in: slot) }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    .frame(width: 115)

                    Button {
                        viewModel.setInlineFilter("", in: slot)
                        viewModel.isEditingInlineFilter = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr(lang, zh: "清除筛选 (Esc)", en: "Clear Filter (Esc)"))
                }
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.surfaceElevated.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(theme.accentPrimary.swiftUIColor.opacity(0.6), lineWidth: 1)
                )
            } else if isMultiPane {
                Text(abbreviatePath(activeTab.directoryURL.path))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 190, alignment: .trailing)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: ThemeTokens.paneHeaderBarHeight)
        .background(
            (isActivePane ? theme.surfacePaneActive : theme.surfacePaneInactive).swiftUIColor
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.borderSubtle.swiftUIColor)
                .frame(height: 1)
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}
