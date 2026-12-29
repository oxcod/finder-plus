import SwiftUI
import AppKit
import FinderPlusCore
import FinderPlusChrome

// MARK: - Complete macOS Main Menu (`Commands`) Binding All Keyboard Shortcuts

struct FinderPlusCommands: Commands {
    @Bindable var viewModel: WorkspaceViewModel

    private static var isEditingTextInKeyWindow: Bool {
        MainActor.assumeIsolated {
            NSApp?.keyWindow?.firstResponder is NSText
        }
    }

    var body: some Commands {
        // App Settings (`Cmd+,`)
        CommandGroup(replacing: .appSettings) {
            Button("Settings & Finder Replacement…") {
                viewModel.refreshFinderReplacementStatus()
                viewModel.isSettingsPresented = true
            }
            .keyboardShortcut(",", modifiers: [.command])
        }

        // File Menu (`Cmd+T`, `Shift+Cmd+N`, `Option+Cmd+N`, `Cmd+O`, `Cmd+D`, `Cmd+Return`, `Shift+Cmd+R`, `Cmd+I`, `Cmd+W`)
        CommandGroup(replacing: .newItem) {
            Button("New Tab") {
                viewModel.createNewTab()
            }
            .keyboardShortcut("t", modifiers: [.command])

            Button("New Folder…") {
                viewModel.requestNewFolder()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("New File from Template…") {
                viewModel.requestNewFile()
            }
            .keyboardShortcut("n", modifiers: [.command, .option])

            Menu("New File Quick Create") {
                ForEach(NewFileTemplate.builtInTemplates) { tpl in
                    Button(tpl.displayName) {
                        viewModel.requestNewFile(template: tpl)
                    }
                }
            }

            Divider()

            Button("Open / Enter Selected") {
                viewModel.openItems(Array(viewModel.currentTab.selectedURLs))
            }
            .keyboardShortcut("o", modifiers: [.command])

            Button("Open Folder / Enter") {
                viewModel.openItems(Array(viewModel.currentTab.selectedURLs))
            }
            .keyboardShortcut(.downArrow, modifiers: [.command])

            Button("Duplicate") {
                viewModel.duplicateItems()
            }
            .keyboardShortcut("d", modifiers: [.command])

            Button("Rename (Smart Stem)") {
                viewModel.startInlineRename()
            }
            .keyboardShortcut(.return, modifiers: [.command])

            Button("Batch Rename…") {
                viewModel.requestBatchRename()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Divider()

            Button("Get Info & Checksums") {
                viewModel.showFileInfo()
            }
            .keyboardShortcut("i", modifiers: [.command])

            Button("Compress Selection to ZIP") {
                viewModel.createArchive(
                    from: Array(viewModel.currentTab.selectedURLs),
                    format: .zip
                )
            }
            .disabled(viewModel.currentTab.selectedURLs.isEmpty)

            Divider()

            Button("Close Tab") {
                viewModel.closeTab()
            }
            .keyboardShortcut("w", modifiers: [.command])
        }

        // Edit Menu (Text-Field-Aware `Cmd+Z`, `Cmd+X`, `Cmd+C`, `Cmd+V`, `Option+Cmd+V`, `Option+Cmd+C`, `Cmd+A`, Trash & Delete)
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                } else {
                    viewModel.undoLastOperation()
                }
            }
            .keyboardShortcut("z", modifiers: [.command])

            Button("Footprints Operation History…") {
                viewModel.isFootprintsPopoverPresented.toggle()
            }
            .keyboardShortcut("y", modifiers: [.command])
        }

        CommandGroup(replacing: .pasteboard) {
            Button("Cut") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                } else {
                    viewModel.cutSelectedItems()
                }
            }
            .keyboardShortcut("x", modifiers: [.command])

            Button("Copy") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                } else {
                    viewModel.copySelectedItems()
                }
            }
            .keyboardShortcut("c", modifiers: [.command])

            Button("Copy Full POSIX Path") {
                viewModel.copyPOSIXPaths()
            }
            .keyboardShortcut("c", modifiers: [.command, .option])

            Button("Paste") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                } else {
                    viewModel.pasteIntoDirectory(forceMove: false)
                }
            }
            .keyboardShortcut("v", modifiers: [.command])

            Button("Move Copied Items Here") {
                viewModel.pasteIntoDirectory(forceMove: true)
            }
            .keyboardShortcut("v", modifiers: [.command, .option])

            Divider()

            Button("Select All") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                } else {
                    viewModel.selectAllInActivePane()
                }
            }
            .keyboardShortcut("a", modifiers: [.command])

            Divider()

            Button("Move to Trash") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSTextView.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else if !viewModel.isModalOrPalettePresented {
                    viewModel.moveToTrash()
                }
            }
            .keyboardShortcut(.delete, modifiers: [.command])

            Button("Delete Permanently…") {
                if Self.isEditingTextInKeyWindow {
                    NSApp.sendAction(#selector(NSTextView.deleteWordBackward(_:)), to: nil, from: nil)
                } else if !viewModel.isModalOrPalettePresented {
                    viewModel.requestPermanentDelete()
                }
            }
            .keyboardShortcut(.delete, modifiers: [.command, .option])
        }

        // View Menu (`Cmd+1..3`, `Cmd+0`, `Option+Cmd+I`, `Shift+Cmd+S`, `Shift+Cmd+.`, `Shift+Cmd+J`, `Cmd+R`)
        CommandMenu("View") {
            Button("Details View") {
                viewModel.setViewMode(.details)
            }
            .keyboardShortcut("1", modifiers: [.command])

            Button("Grid View") {
                viewModel.setViewMode(.grid)
            }
            .keyboardShortcut("2", modifiers: [.command])

            Button("Columns View") {
                viewModel.setViewMode(.columns)
            }
            .keyboardShortcut("3", modifiers: [.command])

            Divider()

            Button(viewModel.settings.showNavigationSidebar ? "Hide Sidebar" : "Show Sidebar") {
                viewModel.settings.showNavigationSidebar.toggle()
            }
            .keyboardShortcut("0", modifiers: [.command])

            Button(viewModel.settings.showInspectorSidebar ? "Hide Inspector Pane" : "Show Inspector Pane") {
                viewModel.settings.showInspectorSidebar.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])

            Button(viewModel.settings.showStashShelf ? "Hide Stash Shelf" : "Show Stash Shelf") {
                viewModel.settings.showStashShelf.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])

            Divider()

            Toggle("Show Hidden Dotfiles", isOn: $viewModel.settings.showHiddenFiles)
                .keyboardShortcut(".", modifiers: [.command, .shift])

            Toggle("Folders Always on Top", isOn: $viewModel.settings.foldersAlwaysOnTop)

            Menu("Row Density") {
                ForEach(RowDensity.allCases) { density in
                    Button {
                        viewModel.settings.rowDensity = density
                    } label: {
                        HStack {
                            Text(density.displayName)
                            if viewModel.settings.rowDensity == density {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            Button("Calculate All Visible Folder Sizes") {
                viewModel.calculateAllFolderSizesNow()
            }
            .keyboardShortcut("j", modifiers: [.command, .shift])

            Button("Quick Look Preview") {
                viewModel.toggleQuickLook()
            }

            Button("Refresh Directory") {
                viewModel.reloadDirectory(preserveSelection: true)
            }
            .keyboardShortcut("r", modifiers: [.command])
        }

        // Go Menu (`Cmd+[`, `Cmd+]`, `Cmd+Up`, `Cmd+L`, `Shift+Cmd+G`, `Cmd+K`, `Cmd+F`, `Shift+Cmd+H/D/L/A/C`)
        CommandMenu("Go") {
            Button("Back") {
                viewModel.navigateBack()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(viewModel.currentTab.backHistory.isEmpty)

            Button("Forward") {
                viewModel.navigateForward()
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(viewModel.currentTab.forwardHistory.isEmpty)

            Button("Enclosing Folder") {
                viewModel.navigateUp()
            }
            .keyboardShortcut(.upArrow, modifiers: [.command])
            .disabled(viewModel.currentDirectoryURL.standardizedFileURL.path == "/")

            Divider()

            Button("Edit Address Bar") {
                viewModel.beginAddressBarEditing()
            }
            .keyboardShortcut("l", modifiers: [.command])

            Button("Go to Folder…") {
                viewModel.beginAddressBarEditing()
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])

            Button("Command Palette…") {
                viewModel.presentCommandPalette(tab: .commands)
            }
            .keyboardShortcut("k", modifiers: [.command])

            Button("Everything Direct-Disk Search…") {
                viewModel.presentCommandPalette(tab: .search)
            }
            .keyboardShortcut("f", modifiers: [.command])

            Divider()

            Button("Home") {
                viewModel.executeShortcutAction(.jumpHome)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button("Desktop") {
                viewModel.executeShortcutAction(.jumpDesktop)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])

            Button("Downloads") {
                viewModel.executeShortcutAction(.jumpDownloads)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])

            Button("Applications") {
                viewModel.executeShortcutAction(.jumpApplications)
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])

            Button("Computer / Volumes") {
                viewModel.executeShortcutAction(.jumpRootVolumes)
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }

        // Workspace & Developer Superpowers Menu (`Ctrl+Cmd+1..4`, Sync Browsing, Shelf, Terminal, Editor, Rollback)
        CommandMenu("Workspace") {
            Button("Single Pane Layout") {
                viewModel.setLayout(.single)
            }
            .keyboardShortcut("1", modifiers: [.control, .command])

            Button("Dual Horizontal Layout (Left | Right)") {
                viewModel.setLayout(.dualHorizontal)
            }
            .keyboardShortcut("2", modifiers: [.control, .command])

            Button("Dual Vertical Layout (Top / Bottom)") {
                viewModel.setLayout(.dualVertical)
            }
            .keyboardShortcut("3", modifiers: [.control, .command])

            Button("Quad Grid Layout (2×2)") {
                viewModel.setLayout(.quad)
            }
            .keyboardShortcut("4", modifiers: [.control, .command])

            Divider()

            Button("Focus Next Pane") {
                viewModel.focusNextPane()
            }

            Button("Next Tab in Active Pane") {
                viewModel.selectNextTabInActivePane()
            }

            Toggle("Dual-Pane Sync Browsing", isOn: $viewModel.syncBrowsingEnabled)

            Button("Save Current Workspace Preset…") {
                viewModel.isSaveWorkspacePresented = true
            }

            Divider()

            Button("Stage Selected Items on Stash Shelf") {
                viewModel.stageToShelf()
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])

            Divider()

            Button("Open Current Folder in Terminal") {
                viewModel.openInTerminal()
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])

            Button("Open in Code Editor") {
                viewModel.openInEditor()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])

            Button("Clean .DS_Store Files in Current Folder") {
                viewModel.stripDSStoreInCurrentDirectory(recursive: true)
            }

            Divider()

            Button("Restore Apple Finder as Default File Manager") {
                viewModel.restoreAppleFinder()
            }
        }
    }
}
