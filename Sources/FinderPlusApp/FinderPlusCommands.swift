import SwiftUI
import AppKit
import FinderPlusCore
import FinderPlusChrome

// MARK: - Complete Bilingual macOS Main Menu (`Commands`) Binding All Keyboard Shortcuts

struct FinderPlusCommands: Commands {
    @Bindable var viewModel: WorkspaceViewModel

    private static var isEditingTextInKeyWindow: Bool {
        MainActor.assumeIsolated {
            NSApp?.keyWindow?.firstResponder is NSText
        }
    }

    var body: some Commands {
        let lang = viewModel.settings.language

        // App Settings (`Cmd+,`)
        CommandGroup(replacing: .appSettings) {
            Button(L10n.tr(lang, zh: "设置与系统访达替换…", en: "Settings & Finder Replacement…")) {
                viewModel.refreshFinderReplacementStatus()
                viewModel.isSettingsPresented = true
            }
            .keyboardShortcut(",", modifiers: [.command])

            Button(L10n.tr(lang, zh: "切换中/英文 (简体中文 / English)", en: "Switch Language (简体中文 / English)")) {
                viewModel.toggleLanguage()
            }
        }

        // File Menu (`Cmd+T`, `Shift+Cmd+N`, `Option+Cmd+N`, `Cmd+O`, `Cmd+D`, `Cmd+Return`, `Shift+Cmd+R`, `Cmd+I`, `Cmd+W`)
        CommandGroup(replacing: .newItem) {
            Button(L10n.tr(lang, zh: "新建标签页", en: "New Tab")) {
                viewModel.createNewTab()
            }
            .keyboardShortcut("t", modifiers: [.command])

            Button(L10n.tr(lang, zh: "新建文件夹…", en: "New Folder…")) {
                viewModel.requestNewFolder()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "从模板新建文件…", en: "New File from Template…")) {
                viewModel.requestNewFile()
            }
            .keyboardShortcut("n", modifiers: [.command, .option])

            Menu(L10n.tr(lang, zh: "快速新建文件", en: "New File Quick Create")) {
                ForEach(NewFileTemplate.builtInTemplates) { tpl in
                    Button(tpl.localizedName(lang)) {
                        viewModel.requestNewFile(template: tpl)
                    }
                }
            }

            Divider()

            Button(L10n.tr(lang, zh: "打开 / 进入所选项", en: "Open / Enter Selected")) {
                viewModel.openItems(Array(viewModel.currentTab.selectedURLs))
            }
            .keyboardShortcut("o", modifiers: [.command])

            Button(L10n.tr(lang, zh: "进入文件夹 / 打开", en: "Open Folder / Enter")) {
                viewModel.openItems(Array(viewModel.currentTab.selectedURLs))
            }
            .keyboardShortcut(.downArrow, modifiers: [.command])

            Button(L10n.tr(lang, zh: "创建副本", en: "Duplicate")) {
                viewModel.duplicateItems()
            }
            .keyboardShortcut("d", modifiers: [.command])

            Button(L10n.tr(lang, zh: "重命名", en: "Rename (Smart Stem)")) {
                viewModel.startInlineRename()
            }
            .keyboardShortcut(.return, modifiers: [.command])

            Button(L10n.tr(lang, zh: "批量重命名…", en: "Batch Rename…")) {
                viewModel.requestBatchRename()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Divider()

            Button(L10n.tr(lang, zh: "显示简介", en: "Get Info & Checksums")) {
                viewModel.showFileInfo()
            }
            .keyboardShortcut("i", modifiers: [.command])

            Button(L10n.tr(lang, zh: "压缩所选项为 ZIP", en: "Compress Selection to ZIP")) {
                viewModel.createArchive(
                    from: Array(viewModel.currentTab.selectedURLs),
                    format: .zip
                )
            }
            .disabled(viewModel.currentTab.selectedURLs.isEmpty)

            Divider()

            Button(L10n.tr(lang, zh: "关闭标签页", en: "Close Tab")) {
                viewModel.closeTab()
            }
            .keyboardShortcut("w", modifiers: [.command])
        }

        // Edit Menu (Text-Field-Aware `Cmd+Z`, `Cmd+X`, `Cmd+C`, `Cmd+V`, `Option+Cmd+V`, `Option+Cmd+C`, `Cmd+A`, Trash & Delete)
        CommandGroup(replacing: .undoRedo) {
            Button(L10n.tr(lang, zh: "撤销操作", en: "Undo")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                } else {
                    viewModel.undoLastOperation()
                }
            }
            .keyboardShortcut("z", modifiers: [.command])

            Button(L10n.tr(lang, zh: "操作足迹历史", en: "Footprints Operation History…")) {
                viewModel.isFootprintsPopoverPresented.toggle()
            }
            .keyboardShortcut("y", modifiers: [.command])
        }

        CommandGroup(replacing: .pasteboard) {
            Button(L10n.tr(lang, zh: "剪切", en: "Cut")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                } else {
                    viewModel.cutSelectedItems()
                }
            }
            .keyboardShortcut("x", modifiers: [.command])

            Button(L10n.tr(lang, zh: "复制", en: "Copy")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                } else {
                    viewModel.copySelectedItems()
                }
            }
            .keyboardShortcut("c", modifiers: [.command])

            Button(L10n.tr(lang, zh: "复制完整路径", en: "Copy Full POSIX Path")) {
                viewModel.copyPOSIXPaths()
            }
            .keyboardShortcut("c", modifiers: [.command, .option])

            Button(L10n.tr(lang, zh: "粘贴", en: "Paste")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                } else {
                    viewModel.pasteIntoDirectory(forceMove: false)
                }
            }
            .keyboardShortcut("v", modifiers: [.command])

            Button(L10n.tr(lang, zh: "移动到此处", en: "Move Copied Items Here")) {
                viewModel.pasteIntoDirectory(forceMove: true)
            }
            .keyboardShortcut("v", modifiers: [.command, .option])

            Divider()

            Button(L10n.tr(lang, zh: "全选", en: "Select All")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                } else {
                    viewModel.selectAllInActivePane()
                }
            }
            .keyboardShortcut("a", modifiers: [.command])

            Divider()

            Button(L10n.tr(lang, zh: "移到废纸篓", en: "Move to Trash")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSTextView.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else if !viewModel.isModalOrPalettePresented {
                    viewModel.moveToTrash()
                }
            }
            .keyboardShortcut(.delete, modifiers: [.command])

            Button(L10n.tr(lang, zh: "永久删除…", en: "Delete Permanently…")) {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSTextView.deleteWordBackward(_:)), to: nil, from: nil)
                } else if !viewModel.isModalOrPalettePresented {
                    viewModel.requestPermanentDelete()
                }
            }
            .keyboardShortcut(.delete, modifiers: [.command, .option])
        }

        // View Menu (`Cmd+1..3`, `Cmd+0`, `Option+Cmd+I`, `Shift+Cmd+S`, `Shift+Cmd+.`, `Shift+Cmd+J`, `Cmd+R`)
        CommandMenu(L10n.tr(lang, zh: "视图", en: "View")) {
            Button(L10n.tr(lang, zh: "列表视图", en: "Details View")) {
                viewModel.setViewMode(.details)
            }
            .keyboardShortcut("1", modifiers: [.command])

            Button(L10n.tr(lang, zh: "图标视图", en: "Grid View")) {
                viewModel.setViewMode(.grid)
            }
            .keyboardShortcut("2", modifiers: [.command])

            Button(L10n.tr(lang, zh: "分栏视图", en: "Columns View")) {
                viewModel.setViewMode(.columns)
            }
            .keyboardShortcut("3", modifiers: [.command])

            Divider()

            Button(
                viewModel.settings.showNavigationSidebar
                    ? L10n.tr(lang, zh: "隐藏侧边栏", en: "Hide Sidebar")
                    : L10n.tr(lang, zh: "显示侧边栏", en: "Show Sidebar")
            ) {
                viewModel.settings.showNavigationSidebar.toggle()
            }
            .keyboardShortcut("0", modifiers: [.command])

            Button(L10n.tr(lang, zh: "切换右侧检查器", en: "Toggle Inspector Pane")) {
                viewModel.settings.showInspectorSidebar.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])

            Button(L10n.tr(lang, zh: "切换暂存架", en: "Toggle Stash Shelf")) {
                viewModel.settings.showStashShelf.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])

            Divider()

            Toggle(
                L10n.tr(lang, zh: "显示隐藏文件", en: "Show Hidden Dotfiles"),
                isOn: $viewModel.settings.showHiddenFiles
            )
            .keyboardShortcut(".", modifiers: [.command, .shift])

            Toggle(
                L10n.tr(lang, zh: "文件夹始终置顶", en: "Folders Always on Top"),
                isOn: $viewModel.settings.foldersAlwaysOnTop
            )

            Menu(L10n.tr(lang, zh: "行高密度", en: "Row Density")) {
                ForEach(RowDensity.allCases) { density in
                    Button {
                        viewModel.settings.rowDensity = density
                    } label: {
                        HStack {
                            Text(density.localizedName(lang))
                            if viewModel.settings.rowDensity == density {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            Button(L10n.tr(lang, zh: "计算当前所有文件夹大小", en: "Calculate All Visible Folder Sizes")) {
                viewModel.calculateAllFolderSizesNow()
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "空格快速预览 (Quick Look)", en: "Quick Look Preview")) {
                viewModel.toggleQuickLook()
            }

            Button(L10n.tr(lang, zh: "刷新当前目录", en: "Refresh Directory")) {
                viewModel.reloadDirectory(preserveSelection: true)
            }
            .keyboardShortcut("r", modifiers: [.command])

            Divider()

            Button(L10n.tr(lang, zh: "切换中/英文 (简体中文 / English)", en: "Switch Language (简体中文 / English)")) {
                viewModel.toggleLanguage()
            }
        }

        // Go Menu (`Cmd+[`, `Cmd+]`, `Cmd+Up`, `Cmd+L`, `Shift+Cmd+G`, `Cmd+K`, `Cmd+F`, `Shift+Cmd+H/D/L/A/C`)
        CommandMenu(L10n.tr(lang, zh: "前往", en: "Go")) {
            Button(L10n.tr(lang, zh: "后退", en: "Back")) {
                viewModel.navigateBack()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(viewModel.currentTab.backHistory.isEmpty)

            Button(L10n.tr(lang, zh: "前进", en: "Forward")) {
                viewModel.navigateForward()
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(viewModel.currentTab.forwardHistory.isEmpty)

            Button(L10n.tr(lang, zh: "返回上一级目录", en: "Enclosing Folder")) {
                viewModel.navigateUp()
            }
            .keyboardShortcut(.upArrow, modifiers: [.command])
            .disabled(viewModel.currentDirectoryURL.standardizedFileURL.path == "/")

            Divider()

            Button(L10n.tr(lang, zh: "编辑路径地址栏", en: "Edit Address Bar")) {
                viewModel.beginAddressBarEditing()
            }
            .keyboardShortcut("l", modifiers: [.command])

            Button(L10n.tr(lang, zh: "前往文件夹…", en: "Go to Folder…")) {
                viewModel.beginAddressBarEditing()
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "命令面板", en: "Command Palette…")) {
                viewModel.presentCommandPalette(tab: .commands)
            }
            .keyboardShortcut("k", modifiers: [.command])

            Button(L10n.tr(lang, zh: "搜索文件", en: "Search Files…")) {
                viewModel.presentCommandPalette(tab: .search)
            }
            .keyboardShortcut("f", modifiers: [.command])

            Divider()

            Button(L10n.tr(lang, zh: "个人主目录", en: "Home")) {
                viewModel.executeShortcutAction(.jumpHome)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "桌面", en: "Desktop")) {
                viewModel.executeShortcutAction(.jumpDesktop)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "下载", en: "Downloads")) {
                viewModel.executeShortcutAction(.jumpDownloads)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "应用程序", en: "Applications")) {
                viewModel.executeShortcutAction(.jumpApplications)
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "电脑 / 宗卷", en: "Computer / Volumes")) {
                viewModel.executeShortcutAction(.jumpRootVolumes)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }

        // Workspace & Developer Superpowers Menu (`Ctrl+Cmd+1..4`, Sync Browsing, Shelf, Terminal, Editor, Rollback)
        CommandMenu(L10n.tr(lang, zh: "工作区", en: "Workspace")) {
            Button(L10n.tr(lang, zh: "单栏", en: "Single Pane Layout")) {
                viewModel.setLayout(.single)
            }
            .keyboardShortcut("1", modifiers: [.control, .command])

            Button(L10n.tr(lang, zh: "左右双栏", en: "Dual Horizontal Layout (Left | Right)")) {
                viewModel.setLayout(.dualHorizontal)
            }
            .keyboardShortcut("2", modifiers: [.control, .command])

            Button(L10n.tr(lang, zh: "上下双栏", en: "Dual Vertical Layout (Top / Bottom)")) {
                viewModel.setLayout(.dualVertical)
            }
            .keyboardShortcut("3", modifiers: [.control, .command])

            Button(L10n.tr(lang, zh: "四宫格", en: "Quad Grid Layout (2×2)")) {
                viewModel.setLayout(.quad)
            }
            .keyboardShortcut("4", modifiers: [.control, .command])

            Divider()

            Button(L10n.tr(lang, zh: "切换到下一个窗格", en: "Focus Next Pane")) {
                viewModel.focusNextPane()
            }

            Button(L10n.tr(lang, zh: "切换到下一个标签页", en: "Next Tab in Active Pane")) {
                viewModel.selectNextTabInActivePane()
            }

            Toggle(
                L10n.tr(lang, zh: "双栏同步浏览", en: "Dual-Pane Sync Browsing"),
                isOn: $viewModel.syncBrowsingEnabled
            )

            Button(L10n.tr(lang, zh: "保存当前工作区预设…", en: "Save Current Workspace Preset…")) {
                viewModel.isSaveWorkspacePresented = true
            }

            Divider()

            Button(L10n.tr(lang, zh: "将所选项加入暂存架", en: "Stage Selected Items on Stash Shelf")) {
                viewModel.stageToShelf()
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])

            Divider()

            Button(L10n.tr(lang, zh: "在终端中打开", en: "Open Current Folder in Terminal")) {
                viewModel.openInTerminal()
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "在编辑器中打开", en: "Open in Code Editor")) {
                viewModel.openInEditor()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])

            Button(L10n.tr(lang, zh: "清理当前目录 .DS_Store 文件", en: "Clean .DS_Store Files in Current Folder")) {
                viewModel.stripDSStoreInCurrentDirectory(recursive: true)
            }

            Button(L10n.tr(lang, zh: "管理排除扫描目录…", en: "Manage Excluded Scan Directories…")) {
                viewModel.selectedSettingsSection = .excludedDirectories
                viewModel.isSettingsPresented = true
            }

            Divider()

            Button(L10n.tr(lang, zh: "一键恢复苹果原生访达", en: "Restore Apple Finder as Default File Manager")) {
                viewModel.restoreAppleFinder()
            }
        }
    }
}
