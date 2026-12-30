import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FinderPlusCore

// MARK: - Vibrant Left Sidebar (`200pt` NSVisualEffectView `.sidebar`)

public struct FinderPlusSidebarView: View {
    private struct DiscoveredCloudFolder: Identifiable, Equatable, Sendable {
        let id: String
        let url: URL
        let folderName: String
        let isICloud: Bool
    }

    @Bindable var viewModel: WorkspaceViewModel
    @ViewState private var isPinDropTargeted: Bool = false
    @ViewState private var dropTargetItemID: String?
    @ViewState private var discoveredCloudFolders: [DiscoveredCloudFolder] = []
    @ViewState private var cloudDiscoveryTask: Task<Void, Never>?

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        ZStack {
            SidebarVisualEffectBackground(
                fallbackColor: theme.surfaceSidebarFallback.nsColor,
                isDark: theme.isDark
            )

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    favoritesSection(theme: theme, lang: lang)
                    volumesSection(theme: theme, lang: lang)
                    cloudSection(theme: theme, lang: lang)
                    workspacesSection(theme: theme, lang: lang)
                    tagsSection(theme: theme, lang: lang)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.borderSubtle.swiftUIColor)
                .frame(width: 1)
        }
        .task {
            refreshCloudFoldersInBackground()
        }
        .onChange(of: viewModel.volumes) { _, _ in
            refreshCloudFoldersInBackground()
        }
        .onDisappear {
            cloudDiscoveryTask?.cancel()
            cloudDiscoveryTask = nil
        }
    }

    // MARK: - 1. Favorites (Drag-to-Pin Folders & Drop-to-Move/Copy Files)

    @ViewBuilder
    private func favoritesSection(theme: ThemePalette, lang: AppLanguage) -> some View {
        let favorites = SidebarItem.defaultFavorites() + viewModel.customFavorites

        VStack(alignment: .leading, spacing: 2) {
            HStack {
                sectionHeader(L10n.tr(lang, zh: "个人收藏", en: "FAVORITES"), theme: theme)
                Spacer()
                Button {
                    viewModel.pinFavoriteFolder(viewModel.currentDirectoryURL)
                } label: {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                }
                .buttonStyle(.plain)
                .help(L10n.tr(lang, zh: "将当前文件夹固定到个人收藏", en: "Pin Current Folder to Favorites"))
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 2)

            ForEach(favorites) { item in
                let isSelected = item.url?.standardizedFileURL == viewModel.currentDirectoryURL.standardizedFileURL
                    && viewModel.activeTagFilter == nil
                let isDropHover = dropTargetItemID == item.id

                Button {
                    if let url = item.url {
                        viewModel.activeTagFilter = nil
                        viewModel.navigate(to: url)
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.sfSymbol)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(
                                isSelected ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                            )
                            .frame(width: 16)
                        Text(item.localizedTitle(lang))
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isDropHover
                                    ? theme.accentPrimary.swiftUIColor.opacity(0.25)
                                    : (isSelected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                isDropHover ? theme.accentPrimary.swiftUIColor : Color.clear,
                                lineWidth: 1
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onDrop(
                    of: [UTType.fileURL],
                    isTargeted: Binding(
                        get: { dropTargetItemID == item.id },
                        set: { targeted in dropTargetItemID = targeted ? item.id : nil }
                    )
                ) { providers in
                    guard let destination = item.url else { return false }
                    return handleFileDropOntoFolder(providers: providers, destination: destination)
                }
                .contextMenu {
                    if let url = item.url {
                        Button(L10n.tr(lang, zh: "打开", en: "Open")) {
                            viewModel.navigate(to: url)
                        }
                        Button(L10n.tr(lang, zh: "在新标签页中打开", en: "Open in New Tab")) {
                            viewModel.navigate(to: url, inNewTab: true)
                        }
                        Button(L10n.tr(lang, zh: "在终端中打开", en: "Open in Terminal")) {
                            viewModel.openInTerminal(directoryURL: url)
                        }
                        Button(L10n.tr(lang, zh: "复制完整路径", en: "Copy POSIX Path")) {
                            viewModel.copyPOSIXPaths([url])
                        }
                        if item.id.hasPrefix("fav:custom:") {
                            Divider()
                            Button(L10n.tr(lang, zh: "取消固定", en: "Unpin from Favorites"), role: .destructive) {
                                viewModel.unpinFavoriteFolder(id: item.id)
                            }
                        }
                    }
                }
            }

            // Drag-to-Pin Drop Zone
            HStack(spacing: 5) {
                Image(systemName: "plus.circle.dashed")
                    .font(.system(size: 11))
                Text(L10n.tr(lang, zh: "拖拽文件夹固定", en: "Drop folder to pin"))
                    .font(.system(size: 11, weight: .regular))
            }
            .foregroundStyle(isPinDropTargeted ? theme.accentPrimary.swiftUIColor : theme.textTertiary.swiftUIColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isPinDropTargeted ? theme.accentPrimary.swiftUIColor : theme.borderSubtle.swiftUIColor,
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            )
            .padding(.top, 3)
            .onDrop(of: [UTType.fileURL], isTargeted: $isPinDropTargeted) { providers in
                handlePinFolderDrop(providers: providers)
            }
        }
    }

    // MARK: - 2. Mounted Volumes (Capacity Bar + 1-Click Eject)

    @ViewBuilder
    private func volumesSection(theme: ThemePalette, lang: AppLanguage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader(L10n.tr(lang, zh: "磁盘与宗卷", en: "VOLUMES"), theme: theme)
                .padding(.horizontal, 6)

            ForEach(viewModel.volumes) { volume in
                let isSelected = volume.mountPoint.standardizedFileURL == viewModel.currentDirectoryURL.standardizedFileURL

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Button {
                            viewModel.activeTagFilter = nil
                            viewModel.navigate(to: volume.mountPoint)
                        } label: {
                            HStack(spacing: 7) {
                                Image(
                                    systemName: volume.isNetwork
                                        ? "externaldrive.connected.to.line.below"
                                        : (volume.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                                )
                                .font(.system(size: 12.5))
                                .foregroundStyle(
                                    isSelected ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                )
                                .frame(width: 16)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(volume.name)
                                        .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                                        .lineLimit(1)

                                    Text(
                                        L10n.tr(
                                            lang,
                                            zh: "\(ByteSizeFormatter.format(volume.availableCapacityBytes)) 可用",
                                            en: "\(ByteSizeFormatter.format(volume.availableCapacityBytes)) free"
                                        )
                                    )
                                    .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                                }
                                Spacer(minLength: 2)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if volume.isEjectable || volume.isRemovable {
                            Button {
                                viewModel.ejectVolume(volume.mountPoint)
                            } label: {
                                Image(systemName: "eject.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(L10n.tr(lang, zh: "推出 \(volume.name)", en: "Eject \(volume.name)"))
                        }
                    }

                    // Sleek Capacity Progress Gauge
                    GeometryReader { geo in
                        let frac = volume.usageFraction
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(theme.borderStrong.swiftUIColor)
                                .frame(height: 3.5)
                            Capsule()
                                .fill(
                                    frac > 0.90
                                        ? theme.statusDestructive.swiftUIColor
                                        : theme.accentPrimary.swiftUIColor
                                )
                                .frame(width: max(4, geo.size.width * frac), height: 3.5)
                        }
                    }
                    .frame(height: 3.5)
                    .padding(.leading, 23)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                )
                .contextMenu {
                    Button(L10n.tr(lang, zh: "打开", en: "Open")) {
                        viewModel.navigate(to: volume.mountPoint)
                    }
                    Button(L10n.tr(lang, zh: "在新标签页中打开", en: "Open in New Tab")) {
                        viewModel.navigate(to: volume.mountPoint, inNewTab: true)
                    }
                    Button(L10n.tr(lang, zh: "复制完整路径", en: "Copy POSIX Path")) {
                        viewModel.copyPOSIXPaths([volume.mountPoint])
                    }
                    if volume.isEjectable || volume.isRemovable {
                        Divider()
                        Button(L10n.tr(lang, zh: "推出", en: "Eject")) {
                            viewModel.ejectVolume(volume.mountPoint)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3. Cloud / iCloud Drive

    @ViewBuilder
    private func cloudSection(theme: ThemePalette, lang: AppLanguage) -> some View {
        let cloudItems = discoveredCloudFolders.map { folder in
            SidebarItem(
                id: folder.id,
                title: folder.isICloud
                    ? L10n.tr(lang, zh: "iCloud 云盘", en: "iCloud Drive")
                    : folder.folderName,
                url: folder.url,
                section: .iCloud,
                sfSymbol: folder.isICloud ? "icloud.fill" : "cloud.fill"
            )
        }
        if !cloudItems.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                sectionHeader(L10n.tr(lang, zh: "云盘", en: "CLOUD"), theme: theme)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 2)

                ForEach(cloudItems) { item in
                    let isSelected = item.url?.standardizedFileURL == viewModel.currentDirectoryURL.standardizedFileURL
                    Button {
                        if let url = item.url {
                            viewModel.activeTagFilter = nil
                            viewModel.navigate(to: url)
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: item.sfSymbol)
                                .font(.system(size: 12.5))
                                .foregroundStyle(
                                    isSelected ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                )
                                .frame(width: 16)
                            Text(item.title)
                                .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                                .foregroundStyle(theme.textPrimary.swiftUIColor)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if let url = item.url {
                            Button(L10n.tr(lang, zh: "打开", en: "Open")) {
                                viewModel.navigate(to: url)
                            }
                            Button(L10n.tr(lang, zh: "在新标签页中打开", en: "Open in New Tab")) {
                                viewModel.navigate(to: url, inNewTab: true)
                            }
                            Button(L10n.tr(lang, zh: "复制完整路径", en: "Copy POSIX Path")) {
                                viewModel.copyPOSIXPaths([url])
                            }
                        }
                    }
                }
            }
        }
    }

    private func refreshCloudFoldersInBackground() {
        cloudDiscoveryTask?.cancel()
        cloudDiscoveryTask = Task.detached(priority: .utility) {
            let found = Self.discoverCloudFoldersOffMainThread()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self.discoveredCloudFolders != found {
                    self.discoveredCloudFolders = found
                }
            }
        }
    }

    private nonisolated static func discoverCloudFoldersOffMainThread() -> [DiscoveredCloudFolder] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var items: [DiscoveredCloudFolder] = []

        let iCloudURL = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        if fm.fileExists(atPath: iCloudURL.path) {
            items.append(DiscoveredCloudFolder(
                id: "cloud:icloud",
                url: iCloudURL.standardizedFileURL,
                folderName: "iCloud Drive",
                isICloud: true
            ))
        }

        let cloudStorageRoot = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(
            at: cloudStorageRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            let sorted = entries.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            for entry in sorted {
                let standardized = entry.standardizedFileURL
                items.append(DiscoveredCloudFolder(
                    id: "cloud:\(standardized.path)",
                    url: standardized,
                    folderName: standardized.lastPathComponent,
                    isICloud: false
                ))
            }
        }
        return items
    }

    // MARK: - 4. Saved Workspaces

    @ViewBuilder
    private func workspacesSection(theme: ThemePalette, lang: AppLanguage) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                sectionHeader(L10n.tr(lang, zh: "工作区", en: "WORKSPACES"), theme: theme)
                Spacer()
                Button {
                    viewModel.isSaveWorkspacePresented = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                }
                .buttonStyle(.plain)
                .help(
                    L10n.tr(
                        lang,
                        zh: "将当前多窗格布局与标签页保存为工作区",
                        en: "Save Current Multi-Pane Layout & Tabs as Workspace"
                    )
                )
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 2)

            if viewModel.savedWorkspaces.isEmpty {
                Button {
                    viewModel.isSaveWorkspacePresented = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.split.2x2")
                            .font(.system(size: 11.5))
                        Text(L10n.tr(lang, zh: "+ 保存当前工作区…", en: "+ Save Workspace…"))
                            .font(.system(size: 12, weight: .regular))
                    }
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            } else {
                ForEach(viewModel.savedWorkspaces) { ws in
                    Button {
                        viewModel.activateSavedWorkspace(ws)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: ws.layout.sfSymbol)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.textSecondary.swiftUIColor)
                                .frame(width: 16)
                            Text(ws.name)
                                .font(.system(size: 12.5, weight: .regular))
                                .foregroundStyle(theme.textPrimary.swiftUIColor)
                                .lineLimit(1)
                            Spacer()
                            if ws.syncBrowsingEnabled {
                                Image(systemName: "link")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(L10n.tr(lang, zh: "激活工作区", en: "Activate Workspace")) {
                            viewModel.activateSavedWorkspace(ws)
                        }
                        Divider()
                        Button(L10n.tr(lang, zh: "删除工作区", en: "Delete Workspace"), role: .destructive) {
                            viewModel.deleteSavedWorkspace(ws)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 5. Finder Color Tags Filter

    @ViewBuilder
    private func tagsSection(theme: ThemePalette, lang: AppLanguage) -> some View {
        let tagColors: [FinderTagColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]

        VStack(alignment: .leading, spacing: 2) {
            sectionHeader(L10n.tr(lang, zh: "标签", en: "TAGS"), theme: theme)
                .padding(.horizontal, 6)
                .padding(.bottom, 2)

            ForEach(tagColors, id: \.rawValue) { color in
                let tag = FinderTag(name: color.displayName, color: color)
                let isSelected = viewModel.activeTagFilter?.color == color

                Button {
                    viewModel.setTagFilter(tag)
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(RGBAColor(hex: color.dotHex).swiftUIColor)
                            .frame(width: 9, height: 9)
                        Text(color.localizedName(lang))
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(theme.textPrimary.swiftUIColor)
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.accentPrimary.swiftUIColor)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isSelected ? theme.selectionActivePaneBg.swiftUIColor : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func sectionHeader(_ title: String, theme: ThemePalette) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(theme.textTertiary.swiftUIColor)
    }

    // MARK: - Drop Helpers

    private func handlePinFolderDrop(providers: [NSItemProvider]) -> Bool {
        Task {
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let url = await Self.extractFileURL(from: provider) {
                    await MainActor.run {
                        viewModel.pinFavoriteFolder(url)
                    }
                }
            }
        }
        return true
    }

    private func handleFileDropOntoFolder(providers: [NSItemProvider], destination: URL) -> Bool {
        let modifiers = NSEvent.modifierFlags
        Task {
            var urls: [URL] = []
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let url = await Self.extractFileURL(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                // SwiftUI `.onDrop` does not expose `NSDraggingInfo.draggingSourceOperationMask`,
                // so default to Copy unless the user explicitly holds Command.
                let copyInsteadOfMove = WorkspaceViewModel.shouldCopyForDrop(
                    urls: urls,
                    into: destination,
                    modifierFlags: modifiers,
                    sourceAllowsMove: nil
                )
                await MainActor.run {
                    viewModel.handleDrop(urls: urls, into: destination, copyInsteadOfMove: copyInsteadOfMove)
                }
            }
        }
        return true
    }

    static func extractFileURL(from provider: NSItemProvider) async -> URL? {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) else {
            return nil
        }
        let candidate: URL?
        if let data = item as? Data {
            candidate = URL(dataRepresentation: data, relativeTo: nil)
        } else if let url = item as? URL {
            candidate = url
        } else if let str = item as? String {
            candidate = URL(string: str)
        } else {
            candidate = nil
        }
        guard let candidate, candidate.isFileURL else {
            return nil
        }
        return candidate.standardizedFileURL
    }
}

// MARK: - NSVisualEffectView `.sidebar` Vibrancy Background

struct SidebarVisualEffectBackground: NSViewRepresentable {
    let fallbackColor: NSColor
    let isDark: Bool

    func makeNSView(context: Context) -> NSView {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = fallbackColor.cgColor
            return view
        }
        let effectView = NSVisualEffectView()
        effectView.material = .sidebar
        effectView.blendingMode = .withinWindow
        effectView.state = .followsWindowActiveState
        effectView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        return effectView
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let effectView = nsView as? NSVisualEffectView {
            let targetName: NSAppearance.Name = isDark ? .darkAqua : .aqua
            if effectView.appearance?.name != targetName {
                effectView.appearance = NSAppearance(named: targetName)
            }
        } else {
            nsView.layer?.backgroundColor = fallbackColor.cgColor
        }
    }
}

// MARK: - Docked Bottom Stash Shelf (`Shift+Cmd+S`, `36pt` Drop Bar)

public struct StashShelfBarView: View {
    @Bindable var viewModel: WorkspaceViewModel
    @ViewState private var isDropTargeted: Bool = false

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                Text(
                    L10n.tr(
                        lang,
                        zh: "暂存架 (\(viewModel.shelfItems.count))",
                        en: "Stash Shelf (\(viewModel.shelfItems.count))"
                    )
                )
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(theme.textSecondary.swiftUIColor)
            }

            if viewModel.shelfItems.isEmpty {
                Text(
                    L10n.tr(
                        lang,
                        zh: "拖拽文件到此处跨目录暂存，或按 ⇧⌘B 加入所选项",
                        en: "Drop files here to stage across folders, or press ⇧⌘B"
                    )
                )
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(viewModel.shelfItems) { item in
                            HStack(spacing: 5) {
                                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.accentPrimary.swiftUIColor)

                                Button {
                                    viewModel.openOrRevealExternalURLs([item.url], forceReveal: true)
                                } label: {
                                    Text(item.name)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                                .help(L10n.tr(lang, zh: "在窗格中定位 \(item.url.path)", en: "Reveal \(item.url.path)"))

                                if item.logicalSize > 0 {
                                    Text(ByteSizeFormatter.format(item.logicalSize))
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                                }

                                Button {
                                    viewModel.removeShelfItem(item.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                                }
                                .buttonStyle(.plain)
                                .help(L10n.tr(lang, zh: "从暂存架移除", en: "Remove from Shelf"))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(theme.surfacePaneActive.swiftUIColor)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 5) {
                    shelfActionButton(
                        L10n.tr(lang, zh: "全部移到此处", en: "Move All Here"),
                        primary: true,
                        theme: theme
                    ) {
                        viewModel.moveAllShelfItemsHere()
                    }
                    shelfActionButton(
                        L10n.tr(lang, zh: "全部复制到此处", en: "Copy All Here"),
                        primary: false,
                        theme: theme
                    ) {
                        viewModel.copyAllShelfItemsHere()
                    }
                    shelfActionButton(
                        L10n.tr(lang, zh: "打包 ZIP", en: "ZIP All"),
                        primary: false,
                        theme: theme
                    ) {
                        viewModel.zipAllShelfItemsHere()
                    }
                    shelfActionButton(
                        L10n.tr(lang, zh: "清空", en: "Clear"),
                        primary: false,
                        theme: theme
                    ) {
                        viewModel.clearShelf()
                    }
                }
            }

            Button {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    viewModel.settings.showStashShelf = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(L10n.tr(lang, zh: "隐藏暂存架 (⇧⌘S)", en: "Hide Stash Shelf (⇧⌘S)"))
        }
        .padding(.horizontal, 10)
        .frame(height: ThemeTokens.stashShelfBarHeight)
        .background(
            isDropTargeted
                ? theme.selectionActivePaneBg.swiftUIColor
                : theme.surfaceElevated.swiftUIColor
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(isDropTargeted ? theme.accentPrimary.swiftUIColor : theme.borderStrong.swiftUIColor)
                .frame(height: 1)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            Task {
                var dropped: [URL] = []
                for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    if let url = await FinderPlusSidebarView.extractFileURL(from: provider) {
                        dropped.append(url)
                    }
                }
                if !dropped.isEmpty {
                    await MainActor.run {
                        viewModel.stageToShelf(dropped)
                    }
                }
            }
            return true
        }
    }

    @ViewBuilder
    private func shelfActionButton(
        _ title: String,
        primary: Bool,
        theme: ThemePalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(primary ? Color.white : theme.textPrimary.swiftUIColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(primary ? theme.accentPrimary.swiftUIColor : theme.surfacePaneInactive.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            primary ? Color.clear : theme.borderStrong.swiftUIColor,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
    }
}
