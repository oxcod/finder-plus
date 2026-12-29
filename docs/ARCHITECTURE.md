# FinderPlus Technical Architecture & Parallel Module Specification

> **Host Target**: Apple M2 Max (`arm64`), `macOS 27.0.1` (`Build 26A434`), Apple Swift `6.4` (`/usr/bin/swift`, CommandLineTools SDK `27.0`)
> **Bundle Identifier**: `com.finderplus.app` | **CLI Binary**: `fp`
> **Performance SLAs**: Locked **120Hz ProMotion** (`<8.33ms`/frame), **`<2ms`** directory scan on 10,000+ entries via Darwin `getattrlistbulk`, **`<40 MB`** idle resident RAM (`16 MB` strict thumbnail LRU cap), **`0ms`** keyboard/pane/palette transition latency, **Zero `.DS_Store`** disk pollution.

---

## 1. Module Dependency Graph & Parallel File Ownership

FinderPlus is partitioned into **6 SwiftPM targets** (+ 3 Swift Testing targets) engineered so **4 parallel implementation workers (`engine`, `ops`, `ui-browser`, `ui-shell`) execute concurrently with ZERO file overlap**:

```text
                       ┌───────────────────────┐
                       │    FinderPlusCore     │  (FROZEN CONTRACT — owned by architect)
                       │  Models • Protocols   │  Zero external dependencies
                       │  Tokens • Shortcuts   │
                       └───────────┬───────────┘
            ┌──────────────────────┼──────────────────────┐
            ▼                      ▼                      ▼
┌──────────────────────┐ ┌──────────────────────┐ ┌───────────────────────┐
│   FinderPlusEngine   │ │    FinderPlusOps     │ │  FinderPlusBrowserUI  │
│  (owned by engine)   │ │    (owned by ops)    │ │ (owned by ui-browser) │
│ • getattrlistbulk    │ │ • Merge-First FileOps│ │ • 120Hz NSTableView   │
│ • Async FolderSizer  │ │ • Footprints Undo    │ │ • 120Hz CollectionView│
│ • FSEvents Watcher   │ │ • BatchRename Engine │ │ • Miller Columns      │
│ • Everything Search  │ │ • Archive (tar/Keka) │ │ • 16MB LRU Thumbnails │
│ • GitStatusService   │ │ • ExternalAppLauncher│ │ • NSPasteboard D&D    │
│ • VolumeManager      │ │ • SystemIntegration  │ │ • NSMenu + QuickLook  │
└───────────┬──────────┘ │ • Stash ShelfService │ └───────────┬───────────┘
            │            └──────────┬───────────┘             ▼
            │                       │             ┌───────────────────────┐
            │                       │             │   FinderPlusChrome    │
            │                       │             │  (owned by ui-shell)  │
            │                       │             │ • Multi-Pane (1/2/4)  │
            │                       │             │ • Dual Address Bar    │
            │                       │             │ • Sidebar & Shelf UI  │
            │                       │             │ • Cmd+K Palette       │
            │                       │             │ • Conflict/Rename UI  │
            └───────────────────────┼─────────────┴───────────┬───────────┘
                                    ▼                         │
                       ┌───────────────────────┐              │
                       │      FinderPlus       │◄─────────────┘
                       │ (Sources/FinderPlusApp│
                       │  owned by ui-shell)   │
                       │ • @main & AppleEvents │
                       │ • Carbon Hotkey & CLI │
                       │ • Menu Bar & DI Wire  │
                       └───────────────────────┘
```

### 1.1 Strict Ownership Boundaries

| Worker | Owned Paths (Read/Write) | Must NOT Modify | Locked Integration Entry Point |
| :--- | :--- | :--- | :--- |
| **`architect`** *(done)* | `.gitignore`, `Package.swift`, `docs/ARCHITECTURE.md`, `Sources/FinderPlusCore/**`, `Tests/FinderPlusCoreTests/**` | `docs/RESEARCH.md` | Frozen `FinderPlusCore` models, tokens, shortcuts, 12 protocols, mocks |
| **`engine`** | `Sources/FinderPlusEngine/**`, `Tests/FinderPlusEngineTests/**` | `Package.swift`, `Sources/FinderPlusCore/**`, any other target | `FinderPlusEngineFactory.makeServices() -> EngineServiceBundle` |
| **`ops`** | `Sources/FinderPlusOps/**`, `Tests/FinderPlusOpsTests/**`, `scripts/**` | `Package.swift`, `Sources/FinderPlusCore/**`, any other target | `FinderPlusOpsFactory.makeServices() -> OpsServiceBundle` |
| **`ui-browser`** | `Sources/FinderPlusBrowserUI/**` | `Package.swift`, `Sources/FinderPlusCore/**`, any other target | `FileBrowserPaneView(configuration:services:callbacks:)`, `QuickLookInspectorView`, `QuickLookPanelBridge` |
| **`ui-shell`** | `Sources/FinderPlusChrome/**`, `Sources/FinderPlusApp/**` | `Package.swift`, `Sources/FinderPlusCore/**`, `Sources/FinderPlusBrowserUI/**`, `Sources/FinderPlusEngine/**`, `Sources/FinderPlusOps/**` | `FinderPlusRootView(services:initialURLs:initialLayout:)`, `@main FinderPlusMainApp` |

> [!IMPORTANT]
> **Toolchain & Testing Rule on This Host (`CommandLineTools` Only — No `Xcode.app`)**:
> This machine uses `/Library/Developer/CommandLineTools` with Apple Swift `6.4`. `XCTest` does **not** exist in CommandLineTools.
> - **ALWAYS** write unit tests using Swift Testing (`import Testing`, `@Suite`, `@Test`, `#expect`, `#require`).
> - **NEVER** `import XCTest` in any test file.
> - `Package.swift` already passes `-plugin-path /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing` on all `.testTarget` declarations, so plain `swift build` and plain `swift test` work out of the box with zero flags.

---

## 2. Shared Contract Reference (`FinderPlusCore`)

`Sources/FinderPlusCore/` is complete, unit-tested, and **frozen**:

1. **`Models/FileItem.swift`**:
   - `FileItem` (`Identifiable, Sendable, Hashable, Codable`): Lightweight value type with **zero `NSImage` references** (`url`, `name`, `stem`, `baseStem`, `ext`, `size`, `logicalSize`, `allocatedSize`, `modificationDate`/`modDate`, `creationDate`, `isDirectory`, `isPackage`, `isSymlink`, `isAlias`, `isHidden`, `permissions`/`posixPermissions`, `finderTags`, `gitStatus`, `contentTypeIdentifier`/`contentType`, `iconDescriptor`, `cutState`, `inode`, `childCount`).
   - `FileItem.renameSelection(for:isDirectory:isPackage:stage:)`: Implements Directory Opus 13's 4-stage `F2` smart stem cycle (`primaryStem` → `baseStem` before `.tar.gz` → `fullName` → `extensionOnly`), keeping dotfiles like `.gitignore` intact.
   - `DirectorySnapshot`, `CutState`, `FinderTag`, `FinderTagColor`, `GitFileStatus`, `GitRepositoryStatus`, `FilePermissions`, `FileIconDescriptor`.
2. **`Models/FolderSizeAndSorting.swift`**:
   - `FolderSizeInfo` & `FolderSizeState` (`.uncalculated` / `.unknown`, `.calculating`, `.ready(..., proportionOfMaxSibling:)`, `.failed`), plus `withMaxSibling(_:logarithmic:)` and lock-free `ByteSizeFormatter.format(_:)`.
   - `NaturalStringComparator`: Zero-allocation UTF-8 ASCII natural numeric fast path (`file2` < `file10`) with `localizedStandardCompare` CJK/Unicode fallback.
   - `SortDescriptor` (`FileSortDescriptor`): When `foldersFirst == true` (default), navigable directories stay pinned above files across **both ascending and descending** sorts.
3. **`Models/WorkspaceAndNavigation.swift`**:
   - `PaneLayout` (`.single`, `.dualHorizontal`, `.dualVertical`, `.quad`), `PaneSlot` (`.primary`…`.quaternary`), `ViewMode` (`.details`, `.grid`, `.columns`), `RowDensity` (`.compact = 24pt`, `.comfortable = 28pt`, `.relaxed = 34pt`).
   - `DetailColumnID`, `DetailColumnConfig`, `DirectoryViewSettings` (persisted exclusively under `~/Library/Application Support/FinderPlus/`).
   - `PathUtilities.breadcrumbs(for:)` & `PathUtilities.resolveAddressInput(_:)` (`~`, `$ENV`, `${VAR}`, `file://`, Windows backslashes, quotes, relative paths).
   - `PaneTabModel` (navigation history stack + automatic `lastExitedChildURL` selection when ascending to parent via `Backspace` / `Cmd+Up`) & `SavedWorkspace`.
4. **`Models/OperationsAndTools.swift`**:
   - `ClipboardOperation` (`.copy` / `.cut`, `pasteboardTypeName = "com.finderplus.clipboard-operation"`).
   - `ConflictResolution` (`.merge`, `.replace`, `.keepBoth`, `.skip`), `FileConflict` (defaults to `.merge` for folder collisions), `ConflictDecision`, `ConflictHandler`.
   - `FileOperationKind`, `FileOperationProgress`, `TrashRecord`, `OperationRecord` ("Footprints" undoable history log).
   - `NewFileTemplate` (`builtInTemplates`: `.txt`, `.md`, `.swift`, `.json`, `.yaml`, `.py`, `.sh` `+x`, `.ts`, `.rs`, `.html`, empty file).
   - `ChecksumAlgorithm` (`.sha256`, `.sha512`, `.sha1`, `.md5`, `.crc32`) & `ChecksumResult`.
   - `BatchRenameRule`, `BatchRenamePreviewItem`, `BatchRenameEvaluator` (pure live-diff & collision evaluator).
   - `ArchiveFormat`, `ArchiveEntry`, `ShelfItem`.
5. **`Models/SidebarSearchAndSystem.swift`**:
   - `SidebarSection`, `SidebarItem`, `VolumeInfo`, `DirectoryChangeFlags`, `DirectoryChangeEvent`.
   - `SearchMode`, `SearchScope`, `SearchQuery` (including `SearchQuery.parseEverythingSyntax(_:)` for `ext:`, `size:`, `dm:`, `/regex/`), `SearchResult`.
   - `DetectedExternalApp`, `KnownExternalAppCatalog` (with `probeCurrentHost()`), `SystemIntegrationBackup`, `FinderReplacementStatus`.
6. **`Design/SettingsThemeAndShortcuts.swift`**:
   - `FinderPlusPaths` (`~/Library/Application Support/FinderPlus/`), `AppSettings`, `RGBAColor`, `ThemePalette`, `ThemeTokens` (Obsidian Dark & Studio Light tokens matching `docs/RESEARCH.md` Section 5.4, `16 MB` thumbnail cache budget, `0ms` keyboard motion constant, `tabular-nums` font helpers), `KeyboardShortcuts` (all 48 default bindings).
7. **`Protocols/ServiceProtocols.swift` & `Mocks/MockServices.swift`**:
   - All 12 `Sendable` service protocols, `EngineServiceBundle`, `OpsServiceBundle`, `FinderPlusServices`, `BrowserPaneConfiguration`, `BrowserPaneCallbacks`, and `.mock()` / `.noop` defaults.

---

## 3.Verified Local Host Environment Catalog (Apple M2 Max)

Inspected directly on `/Users/pkq` so "Open in Terminal", "Open in Editor", Archive extraction, and Search work out-of-the-box on first launch:

| Category | App / Tool | Bundle ID | Verified `.app` Path | Verified CLI Binary |
| :--- | :--- | :--- | :--- | :--- |
| **Terminal (Default)** | **Ghostty** | `com.mitchellh.ghostty` | `/Applications/Ghostty.app` | `/opt/homebrew/bin/ghostty` |
| **Terminal** | **Kaku** | `fun.tw93.kaku` | `/Applications/Kaku.app` | `/Applications/Kaku.app/Contents/MacOS/kaku` |
| **Terminal** | **Apple Terminal** | `com.apple.Terminal` | `/System/Applications/Utilities/Terminal.app` | — |
| **Editor (Default)** | **Antigravity** | `com.google.antigravity` | `/Applications/Antigravity.app` | `/Users/pkq/.local/bin/agy` |
| **Editor** | **Zed** | `dev.zed.Zed` | `/Applications/Zed.app` | `/Applications/Zed.app/Contents/MacOS/cli` |
| **Editor** | **Visual Studio Code** | `com.microsoft.VSCode` | `/Applications/Visual Studio Code.app` | `/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code` |
| **Editor** | **Trae** | `com.trae.app` | `/Applications/Trae.app` | `/Applications/Trae.app/Contents/Resources/app/bin/trae` |
| **Editor** | **Kiro** | `dev.kiro.desktop` | `/Applications/Kiro.app` | — |
| **Editor** | **OpenCode** | `ai.opencode.desktop` | `/Applications/OpenCode.app` | — |
| **Editor** | **JetBrains Air** | `com.jetbrains.air` | `/Users/pkq/Applications/Air.app` | — |
| **Editor** | **Typora** | `abnerworks.Typora` | `/Applications/Typora.app` | — |
| **Editor** | **MiaoYan** | `com.tw93.miaoyan` | `/Applications/MiaoYan.app` | — |
| **CLI Editor** | **Neovim** | — | — | `/opt/homebrew/bin/nvim` (launch inside preferred terminal) |
| **IDE** | **IntelliJ IDEA / WebStorm / CLion / DataGrip / Android Studio** | `com.jetbrains.*` / `com.google.android.studio` | `/Users/pkq/Applications/*.app` | — |
| **Archiver** | **Keka** | `com.aone.keka` | `/Applications/Keka.app` | `/Applications/Keka.app/Contents/MacOS/keka7zz`, `kekaunar`, `kekaunrar`, `kekatar`, `kekazstd` |
| **Media** | **IINA** | `com.colliderli.iina` | `/Applications/IINA.app` | — |
| **Fast Search CLIs** | **fd** & **ripgrep** | — | — | `/opt/homebrew/bin/fd`, `/opt/homebrew/bin/rg` |

---

## 4. Detailed Module Implementation Specifications

### 4.1 `FinderPlusEngine` (`engine` worker)

Wire all 6 live services into `FinderPlusEngineFactory.makeServices()`:

1. **`DarwinDirectoryScanner: DirectoryScannerProtocol` (`<2ms` for 10,000+ items)**:
   - Open directory descriptor via `Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)` (`defer { close(fd) }`).
   - Call `Darwin.getattrlistbulk(fd, &attrList, buffer, bufferSize, UInt64(FSOPT_PACK_INVAL_ATTRS))` using a reusable `128 KB` aligned buffer (`UnsafeMutableRawPointer`).
   - Request in a single kernel pass:
     - `commonattr`: `ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_ACCESSMASK | ATTR_CMN_OWNERID | ATTR_CMN_GRPID | ATTR_CMN_FILEID | ATTR_CMN_FLAGS`
     - `dirattr`: `ATTR_DIR_ENTRYCOUNT`
     - `fileattr`: `ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE`
   - Parse packed records strictly following Darwin's `attribute_set_t` field order (`length: UInt32`, `returned: attribute_set_t`, `error: UInt32` if returned, `name: attrreference_t`, `objtype: fsobj_type_t`, `crtime: timespec`, `modtime: timespec`, `accessmask: UInt32`, `ownerid: uid_t`, `grpid: gid_t`, `fileid: UInt64`, `flags: UInt32`, then `ATTR_DIR_ENTRYCOUNT` for `VDIR` or `ATTR_FILE_TOTALSIZE` + `ATTR_FILE_ALLOCSIZE` for `VREG`/`VLNK`).
   - Detect `isHidden` from leading `.` OR `(flags & UInt32(UF_HIDDEN)) != 0`.
   - Detect `isPackage` via fast extension table (`.app`, `.bundle`, `.framework`, `.plugin`, `.xcodeproj`, `.xcworkspace`, `.playground`, `.rtfd`, `.pages`, `.key`, `.numbers`) without triggering extra per-item `stat` calls.
   - Read Finder tags via `listxattr`/`getxattr` for `com.apple.metadata:_kMDItemUserTags` (`PropertyListSerialization`) only when extended attributes exist or via lightweight batch enrichment, falling back gracefully on permissions errors.
2. **`DarwinFolderSizeService: FolderSizeServiceProtocol`**:
   - Actor-coordinated LRU cache (`[URL: FolderSizeInfo]`, capped at 4,096 folders) + deduplicated in-flight `Task` table.
   - Recursively walks subdirectories using the same lightweight `getattrlistbulk` inner loop (`ATTR_CMN_OBJTYPE`, `ATTR_FILE_TOTALSIZE`, `ATTR_FILE_ALLOCSIZE` only — skipping timestamps/permissions for maximum throughput!) without following symlinks (`VLNK`), yielding progressive `.calculating` updates every ~5,000 files and final `.ready` states via `streamFolderSizes(for:maxSiblingHint:)`.
3. **`FSEventsDirectoryWatcher: DirectoryWatcherProtocol`**:
   - Uses `CoreServices` `FSEventStreamCreate` (`kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer`, latency `0.05`s) scheduled on a dedicated serial `DispatchQueue` (`FSEventStreamSetDispatchQueue`).
   - Coalesces burst events and yields typed `DirectoryChangeEvent` values; cleanly stops/releases streams on `AsyncStream.Continuation.onTermination`.
4. **`HybridSearchEngine: SearchEngineProtocol`**:
   - Supports `SearchQuery.parseEverythingSyntax` filters (`ext:`, `size:`, `dm:`, regex, hidden toggle).
   - `.filename` mode: Uses `/opt/homebrew/bin/fd` when available (streaming chunked `[SearchResult]` batches every 25ms) OR parallel native `getattrlistbulk` BFS walker (never dependent on Spotlight indexing!).
   - `.content` mode: Uses `/opt/homebrew/bin/rg --json` (or `--line-number --no-heading`) streaming matched line numbers and previews, with native Swift fallback if `rg` is absent.
   - `.spotlight` mode: Uses `/usr/bin/mdfind -onlyin <root>`.
5. **`GitStatusService: GitStatusServiceProtocol`**:
   - Fast upward `.git` root probe (`stat` up parent chain, no process spawn outside git repos!).
   - Runs `/usr/bin/git -C <root> status --porcelain=v2 -b -z` asynchronously off-main-thread, parses `# branch.head`, `# branch.ab`, and NUL-delimited `1`/`2`/`u`/`?` entries into `GitRepositoryStatus`, with short TTL cache & `invalidate(for:)`.
6. **`MacVolumeManager: VolumeManagerProtocol`**:
   - Enumerates `FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys:options:)`, builds `SidebarItem` lists (Favorites, Volumes with free capacity subtitles & `usageFraction`, Cloud/iCloud Drive if present, Finder color tags), observes `NSWorkspace.didMountNotification` / `didUnmountNotification`, and ejects removable volumes via `NSWorkspace.shared.unmountAndEjectDevice(at:)`.

---

### 4.2 `FinderPlusOps` (`ops` worker)

Wire all 6 live services into `FinderPlusOpsFactory.makeServices()` and create `scripts/`:

1. **`MergeFirstFileOperationsService: FileOperationsServiceProtocol`**:
   - **Non-Destructive Recursive Folder Merge**: When copying or moving directory `Src/Foo` into `Dst` where `Dst/Foo` already exists, invoke `conflictHandler` (defaulting to `.merge`). On `.merge`, ensure `Dst/Foo` exists and recursively copy/move children, prompting only on actual leaf file collisions!
   - **APFS Instant Clones**: Use `Darwin.copyfile(src, dst, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE))` for files on same volume (0-byte instant CoW clone on APFS!) with chunked progress reporting fallback across volumes.
   - **Keep Both Disambiguation**: Generate clean `name (2).ext`, `name (3).ext` suffixes without overwriting.
   - **Footprints Undo Journal (`OperationRecord`)**: Record reversible operations (`createFolder`, `createFile`, `rename`, `copy`, `move`, `cutPaste`, `duplicate`, `trash`) persisted to `FinderPlusPaths.operationHistoryFileURL` so `undoLastOperation()` (`Cmd+Z`) reverses renames, moves items back to original paths, or restores trashed items from `TrashRecord.trashedURL`!
   - **Zero-`.DS_Store` Stripper & Checksums**: `stripDSStoreFiles(in:recursive:)` removes `.DS_Store` clutter on demand; `computeChecksum(for:algorithm:)` streams 256 KB chunks through `CryptoKit` (`SHA256`, `SHA512`, `Insecure.SHA1`, `Insecure.MD5`) and IEEE `CRC32`.
   - **Tags & Permissions**: `setFinderTags` writes `NSURLTagNamesKey` / `com.apple.metadata:_kMDItemUserTags`; `setPermissions` calls `Darwin.chmod`.
2. **`BatchRenameService: BatchRenameServiceProtocol`**:
   - `previewRename` delegates to `BatchRenameEvaluator.evaluate` AND checks on-disk collisions against existing unselected siblings in the parent directory!
   - `applyRename` executes a **two-phase atomic rename** (renaming via temporary `.fp-rename-<uuid>` intermediates whenever source and destination sets intersect, e.g. `file1 -> file2` and `file2 -> file3`) so renames never clobber each other.
3. **`ArchiveService: ArchiveServiceProtocol`**:
   - Peek/List (`listContents`), Extract (`extractArchive`), and Compress (`createArchive`).
   - Uses `/usr/bin/ditto -c -k --sequesterRsrc` / `/usr/bin/zip` & `/usr/bin/unzip -Z1` for `.zip`, `/usr/bin/tar` for `.tar.gz`/`.tar.xz`/`.tar.zst`, and `/Applications/Keka.app/Contents/MacOS/keka7zz` & `/Applications/Keka.app/Contents/MacOS/kekaunar` for `.7z`/`.rar`! Strips `.DS_Store` entries automatically when `stripDSStore == true`.
4. **`ExternalAppLauncher: ExternalAppLauncherProtocol`**:
   - Uses `KnownExternalAppCatalog.probeCurrentHost()` plus dynamic `/Applications` & `~/Applications` fallback.
   - `openInTerminal`: Launches Ghostty (`open -b com.mitchellh.ghostty <dir>` or CLI `--working-directory=<dir>`), Kaku, iTerm, Warp, or Apple Terminal at exact `directoryURL`.
   - `openInEditor`: Uses CLI (`agy`, `zed`, `code --goto`, `trae --goto`) when `line` is provided, or `NSWorkspace.shared.open([targetURL], withApplicationAt: appBundleURL, configuration:)` for instant native activation.
5. **`SystemIntegrationService: SystemIntegrationServiceProtocol` & `scripts/`**:
   - Snapshots pre-existing `NSFileViewer`, `public.folder` handler, `CreateDesktop`, and `QuitMenuItem` into `FinderPlusPaths.systemIntegrationBackupFileURL` before first activation.
   - Implements the 7-point SIP-safe activation (`defaults write -g NSFileViewer -string com.finderplus.app`, `NSWorkspace.shared.setDefaultApplication(at:toOpen: .folder)` + `LSHandlers` update, optional `QuitMenuItem`/`CreateDesktop`, and `~/.local/bin/fp` + `/opt/homebrew/bin/fp` CLI launcher symlink).
   - Implements atomic rollback in `restoreAppleFinder()` AND writes standalone executable scripts:
     - `scripts/restore-apple-finder.sh` (`chmod +x` — exact rollback sequence from `docs/RESEARCH.md` Section 6.3).
     - `scripts/build-app-bundle.sh` (`chmod +x` — builds `swift build -c release`, assembles `build/FinderPlus.app` with complete `Info.plist` declaring `com.finderplus.app` & `CFBundleDocumentTypes` for `public.folder`/`public.directory`/`public.volume`, and runs `codesign --force --deep --sign - build/FinderPlus.app`).
6. **`ShelfService: ShelfServiceProtocol`**:
   - Persists staged `ShelfItem` entries in `FinderPlusPaths.shelfFileURL`, broadcasts updates via `AsyncStream<[ShelfItem]>`, and executes batch `moveAll` / `copyAll`.

---

### 4.3 `FinderPlusBrowserUI` (`ui-browser` worker)

Preserve the public signatures of `FileBrowserPaneView`, `QuickLookInspectorView`, and `QuickLookPanelBridge` while replacing their stub bodies with full 120Hz AppKit engines:

1. **120Hz Virtualized Details Table (`NSTableView` via `NSViewRepresentable` / `NSViewControllerRepresentable`)**:
   - Fixed uniform `tableView.rowHeight = configuration.rowDensity.rowHeight` (`24pt` / `28pt` / `34pt`), `intercellSpacing = NSSize(width: gap, height: 0)`, `usesStaticContents = false`, recycled `NSTableCellView` subclasses.
   - Custom `NSTableRowView` drawing `theme.selectionActivePaneBg` (focused pane) vs `theme.selectionInactivePaneBg` (unfocused pane) and subtle hover fill—**strictly NO left-vertical-bar selection stripes and NO italic fonts**.
   - **Name Cell**: Async cached `16/18/22pt` icon + `.byTruncatingMiddle` filename (`Regular 400`, `0` tracking) + Finder color tag dots + inline `NSTextField` editor when `configuration.inlineRenameTargetURL == item.url` supporting `F2` repeated stem-cycle (`FileItem.renameSelection`).
   - **Size Cell**: Inline proportional horizontal bar (`3pt` corner radius, `theme.fillFolderSizeBar`) rendered behind right-aligned `ThemeTokens.tabularMetadataFont` byte string (`FolderSizeState` for directories, `item.logicalSize` normalized against `maxSiblingLogicalBytes` for files).
   - **Cut State**: Rows with `item.isCutPending` render at `alphaValue = configuration.theme.cutPendingAlpha` (`0.45`).
   - **Columns**: Resizable & reorderable `DetailColumnConfig` headers with sort chevron indicators, right-click header menu to toggle optional columns (`Permissions`, `Created`, `Tags`, `Git`) and `Folders Always on Top`, plus double-click divider auto-fit. Never writes `.DS_Store`.
2. **120Hz Virtualized Grid (`NSCollectionView`) & Miller `Columns` Browser**:
   - `ViewMode.grid`: `NSCollectionViewFlowLayout` with recycled icon+label tiles, multi-selection rubber-band marquee, `0.45` cut dimming, and async `QLThumbnailGenerator` previews.
   - `ViewMode.columns`: Multi-column horizontal Miller browser reading child directories on demand via `services.scanner.scanDirectory` with keyboard `Left`/`Right` column traversal.
3. **Bounded 16 MB LRU Icon & Thumbnail Pipeline**:
   - `NSCache` / custom byte-counted LRU (`totalCostLimit = ThemeTokens.thumbnailCacheMaxBytes` = `16 MB`).
   - Instant Layer-0 synchronous lookup by `item.iconDescriptor.genericCacheKey` (`NSWorkspace.shared.icon(for:)` cached per UTType, `<200` entries total!), upgraded asynchronously off-main-thread via `QLThumbnailGenerator.shared.generateBestRepresentation` for visible media/documents only, cancelling requests when cells recycle.
4. **Ergonomic Keyboard, Drag-and-Drop & Context Menu (`NSMenu`)**:
   - Keyboard responder inside AppKit browser: `Return` -> open/enter (never rename!), `F2` & `Cmd+Return` -> inline rename / cycle stem, `Backspace` & `Cmd+Up` -> `onNavigateUp`, `Space` -> `onRequestToggleQuickLook`, `Cmd+C`/`Cmd+X`/`Cmd+V`/`Cmd+Option+V`, `Esc` -> cancel cut / inline filter / rename, `Cmd+Backspace` / `Forward Delete` -> Trash, `Cmd+Option+Backspace` / `Shift+Forward Delete` -> Permanent Delete, printable chars or `/` -> instant type-ahead jump/filter.
   - `NSPasteboard` drag source (`NSFilePromiseProvider` / `NSURL` pasteboard writing) & drop destination (dropping onto folder rows, pane background, or Option-drag copy).
   - Native `NSMenu` context menu (context-sensitive for item vs empty background): Open, Open With, **Open in Terminal** (showing detected Ghostty/Kaku/Terminal submenu), **Open in Editor** (Antigravity/Zed/VS Code/Trae/etc.), **New Folder**, **New File >** (all `NewFileTemplate.builtInTemplates`), Cut, Copy, Paste, Move Here, Duplicate, Rename, **Batch Rename…**, **Add to Stash Shelf**, **Compress / Extract Archive**, **Checksums >** (SHA-256, MD5, CRC32), **Tags**, Copy POSIX Path, Get Info, Move to Trash, Delete Permanently.
5. **QuickLook Integration**:
   - `QuickLookPanelBridge`: `QLPreviewPanelDataSource` & `QLPreviewPanelDelegate` tracking active selection at 120Hz as arrow keys move.
   - `QuickLookInspectorView`: Embeds `QLPreviewView` (`NSViewRepresentable`) + metadata summary (`logicalSize` vs `allocatedSize`, POSIX octal/symbolic permissions, Git status, Finder tags, on-demand SHA-256 checksum button).

---

### 4.4 `FinderPlusChrome` & `FinderPlusApp` (`ui-shell` worker)

1. **`WorkspaceViewModel` & Multi-Pane Split Coordinator (`FinderPlusChrome`)**:
   - `@MainActor @Observable` state controller driving `PaneLayout` (`single`, `dualHorizontal`, `dualVertical`, `quad` via `Ctrl+Cmd+1..4`), active `PaneSlot` (`Tab` switches in `0ms`), per-pane `PaneTabModel` tab bar (`Cmd+T`, `Cmd+W`, `Ctrl+Tab`), Sync Browsing toggle, and `SavedWorkspace` presets.
   - Applies the 3 coordinated active-pane cues from `docs/RESEARCH.md` Section 5.1: `1pt` `theme.borderPaneFocus` ring, `surfacePaneActive` vs `surfacePaneInactive` luminance lift, and active vs inactive selection tint.
   - Connects each active tab to `services.scanner`, `services.folderSizes.streamFolderSizes`, `services.watcher.watch` (live FSEvents auto-refresh!), and `services.gitStatus`.
2. **In-Place Dual-Mode Breadcrumb / Raw Path Address Bar**:
   - Default mode: Clickable `BreadcrumbSegment` pills with `›` chevron popovers listing sibling folders for 1-click branch pivoting + trailing Copy Path button (`Cmd+Option+C`).
   - Edit mode (`Cmd+L`, `Cmd+Shift+G`, or clicking empty trailing bar space): Switches in `0ms` to pre-selected raw path `TextField`/`NSTextField` supporting `PathUtilities.resolveAddressInput` (`~`, `$ENV`), `Tab` directory autocomplete suggestions, `Return` to jump, and `Esc` to restore breadcrumbs.
3. **Sidebar, Stash Shelf, `Cmd+K` Command Palette & Power Modals**:
   - Collapsible `NSVisualEffectView` (`.sidebar`, `.withinWindow`) left Sidebar (`200pt` default) showing Favorites, Volumes (with capacity progress gauge & 1-click Eject button), Cloud, and Finder Tag filters.
   - Collapsible bottom **Stash Shelf** (`Cmd+Shift+S`, `36pt` bar + drag-and-drop drop zone) with *Move All Here*, *Copy All Here*, *Archive All*, and *Clear*.
   - **`0ms` `Cmd+K` Command & Everything Search Palette**: Unified keyboard launcher searching both all 48 FinderPlus commands/workspaces AND streaming live `services.search.search(SearchQuery.parseEverythingSyntax(...))` results (`ext:`, `size:`, `dm:`, content search mode toggle).
   - **Merge-First Conflict Dialog**: Side-by-side comparison (`Newer` / `Larger` badges, Merge / Replace / Keep Both / Skip + *Apply to all remaining*).
   - **Live-Diff Batch Rename Sheet (`Cmd+Shift+R`)**: Multi-rule builder rendering live before/after diffs and collision warnings via `services.batchRename.previewRename`.
   - **Footprints Operation History Popover (`Cmd+Y`)** & **Settings Sheet (`Cmd+,`)** (density, appearance, default Terminal/Editor pickers, and 1-click **Activate as Default File Manager** / **Restore Apple Finder** controls).
   - **24pt Precision Status Bar**: Item count, selection count & byte total, active Git branch badge, sort mode pill, and volume free space—all rendered in `tabular-nums`.
4. **Executable Lifecycle, AppleEvents, CLI & Global Hotkey (`FinderPlusApp`)**:
   - `NSApplicationDelegate.applicationWillFinishLaunching`: Registers `NSAppleEventManager` handlers for `'misc'/'mvis'` (**Show / Reveal in Finder** when `NSFileViewer = com.finderplus.app`) and `'aevt'/'odoc'` (Open Folder), routing incoming URLs directly to the active pane and scrolling/selecting revealed files.
   - Command-line flags when invoked via `fp`:
     - `fp` -> opens `$PWD`
     - `fp <path>` -> opens directory or reveals file
     - `fp -d <dirA> <dirB>` -> opens Dual Horizontal layout with `<dirA>` and `<dirB>`
     - `fp --restore-finder` -> runs `services.systemIntegration.restoreAppleFinder()` and exits `0`.
   - Registers Carbon `RegisterEventHotKey` (`Option+Cmd+Space`, zero TCC Input Monitoring prompt!) to summon/toggle FinderPlus, optional `NSStatusItem` menu bar helper (quick volume eject + emergency *Restore Apple Finder*), and complete macOS Main Menu (`NSMenu`) keyboard equivalents.
