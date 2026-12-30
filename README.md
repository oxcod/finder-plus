<div align="center">

# FinderPlus (`fp`)

**120Hz ProMotion Native macOS File Manager & Full Apple Finder Replacement**

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-6E78FF)](#verified-benchmarks)
[![GitHub Release](https://img.shields.io/github/v/release/oxcod/finder-plus?color=3B82F6)](https://github.com/oxcod/finder-plus/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-22C55E.svg)](LICENSE)

**English** | [简体中文](README.zh-CN.md)

</div>

<p align="center">
  <img src="docs/screenshots/hero-dual-pane-dark.png" alt="FinderPlus Dual-Pane Dark Mode Workspace" width="100%" />
  <br />
  <sub><em>Dual-Pane Workspace (Dark Mode) — Instant 0ms split panes, proportional inline folder-size bars, 0-I/O Skipped badges on excluded dirs, Git branch status, and ~57 MB RAM footprint.</em></sub>
</p>

FinderPlus is a high-performance, **zero-`.DS_Store`**, multi-pane native file manager engineered in **Swift 6** (`AppKit` + `SwiftUI` hybrid) for macOS (`arm64`, `macOS 15+`). It combines bare-metal Darwin `getattrlistbulk` kernel throughput with Windows 11 Explorer / Directory Opus 13 keyboard & conflict ergonomics, QSpace / ForkLift multi-pane & Stash Shelf workflows, Voidtools Everything direct-disk search, and 100% SIP-safe, 1-command reversible Apple Finder replacement.

---

## Interface & Feature Showcase

### Zero-Restart Bilingual UI (`简体中文` / `English`), Light Mode & QuickLook Inspector

Toggle between **Simplified Chinese**, **English**, and **System** live in `0ms` from the toolbar `中 / EN` pill—plus full macOS Light/Dark/Automatic appearance sync. The docked right-hand **QuickLook Inspector (`⌥⌘I`)** renders live previews, full metadata, Finder Tags, POSIX permissions, and streaming SHA-256 checksums.

![FinderPlus Light Mode Chinese UI & QuickLook Inspector](docs/screenshots/workspace-light-zh.png)

### Horizontal Miller Columns View (`⌘3`)

Pure AppKit Miller Columns with smooth multi-level directory hierarchy traversal, folders pinned on top, inline size indicators, and a dedicated file preview & metadata column.

![FinderPlus Miller Columns View](docs/screenshots/miller-columns-dark.png)

### Direct-Disk Everything Search (`⌘F`) & `0ms` Command Palette (`⌘K`)

Phase-0 shallow-first `getattrlistbulk` pass followed by streaming `fd` / `ripgrep` / Spotlight search—supporting `ext:`, `size:`, `dm:`, and `/regex/` syntax, multi-scope filtering (`Current Folder`, `Home`, `All Volumes`), and a per-query `Skip Excluded (24)` toggle chip.

![FinderPlus Direct-Disk Everything Search](docs/screenshots/search-palette-dark.png)

### Excluded Scan Directories & SIP-Safe Finder Replacement Settings (`⌘,`)

Manage excluded scan directories independently for Search and Folder Sizing with instant chip editing, alongside 1-click SIP-safe Apple Finder replacement and rollback controls—all stored strictly inside `~/Library/Application Support/FinderPlus/` with zero `.DS_Store` files.

![FinderPlus Settings & Excluded Scan Directories](docs/screenshots/settings-excluded-zh.png)

---

## Key Capabilities

- **120Hz Virtualized Browser Views (`FinderPlusBrowserUI`)**:
  - Pure AppKit `NSTableView` (**Details** at `24pt` Compact / `28pt` Comfortable / `34pt` Relaxed row density), `NSCollectionView` (**Grid**), and horizontal **Miller Columns**.
  - Strictly bounded **16 MB byte-accounted LRU thumbnail cache** (`QLThumbnailGenerator` off-main-thread + zero-I/O UTType Layer-0 icon cache).
  - **Inline Proportional Folder-Size Bars & Mount-Point Isolation**: Async recursive `getattrlistbulk` folder sizing skips configurable heavy directories (`node_modules`, `.git`, `.cache`, `.venv`, `target`, `.build`, `DerivedData`, `Pods`, `dist`, `.next`, etc.) and isolates nested volume mount points via `getfsstat`.
  - **Folders Always on Top** pinned across both ascending and descending sorts + fast UTF-8 natural numeric sorting (`file2` < `file10`).
  - **Zero-Restart Bilingual UI (`简体中文` / `English`) & Live System Theme Sync**: 1-click toolbar **`中 / EN`** switcher and automatic macOS Light/Dark transitions update every view, context menu, sheet, and macOS menu bar item in `0ms`.
- **Windows & Directory Opus Ergonomics (`FinderPlusChrome` & `FinderPlusOps`)**:
  - **In-Place Dual-Mode Breadcrumb & Raw Path Address Bar**: Clickable segment pills with `›` sibling-subfolder popovers; press `⌘L` (or click empty bar space) to switch in `0ms` to an editable path input supporting `~`, `$ENV`, Windows backslashes, and `Tab` autocomplete.
  - **True `⌘X` Cut & `⌘V` Paste**: Dims cut items in-place to `45%` opacity with zero disk mutation until `⌘V` (`Esc` cancels cleanly; process-local change-count authorization prevents accidental external moves).
  - **Non-Destructive Merge-First Transfers & Identity-Verified Footprints Undo (`⌘Z` / `⌘Y`)**: Folder collisions default to recursive **Merge** (never wiping non-colliding files). Every create, rename, batch rename, copy, duplicate, move, `.replace` (backed up in `UndoBackups/`), and trash action is recorded with `(dev, inode, size, mtime)` verification and race-free `rmdir()` cleanup.
  - **Keyboard Sanity**: `Return` always opens files or enters folders (**never triggers accidental rename**); `F2` / `⌘Return` initiates inline rename cycling `primary stem` → `base stem` (before `.tar.gz`) → `full name` → `extension`; `Backspace` / `⌘↑` ascends to parent and auto-selects the exited child folder.
- **Multi-Pane Workspaces & Power Developer Tools**:
  - **`0ms` Multi-Pane Layouts**: Single (`⌃⌘1`), Dual Horizontal (`⌃⌘2`), Dual Vertical (`⌃⌘3`), and Quad 2×2 (`⌃⌘4`) with per-pane tabs (`⌘T` / `⌘W` / `⌃Tab`), `Tab` pane focus cycling, and **Sync Browsing**.
  - **Phase-0 Shallow-First `⌘F` Everything Search & `0ms` `⌘K` Command Palette**: Immediate Depth-1/Depth-2 `getattrlistbulk` pass with depth-prioritized folder/prefix scoring before streaming deep `fd` / `ripgrep` / Spotlight matches.
  - **Live-Diff Batch Rename (`⇧⌘R`)**, **Stash Shelf (`⇧⌘S`)**, **New File Templates (`⌥⌘N`)**, **Archive Peek / Anti-Tarbomb Extract / Zero-`.DS_Store` Compress** (`.zip`, `.tar.gz`, `.tar.xz`, `.tar.zst`, `.tar`, `.7z`, `.rar`), **Streaming Checksums** (SHA-256, SHA-512, SHA-1, MD5, CRC32), **Inline Git Status Badges** (hardened with `-c core.fsmonitor=false`), and **1-Click Terminal / Editor Launchers** (`Ghostty`, `Kaku`, `Terminal`, `Antigravity`, `Zed`, `VS Code`, `Trae`, `Cursor`, `Neovim`, JetBrains IDEs).
- **Strict Zero-`.DS_Store` Guarantee**:
  - FinderPlus never creates or mutates `.DS_Store` files anywhere on disk. All settings, saved workspaces, shelf items, undo journals, and per-folder view configs live in `~/Library/Application Support/FinderPlus/`.

---

## Architecture & Module Layout

```text
FinderPlusCore       Frozen domain models, 12 Sendable service protocols, ThemeTokens & 48 shortcuts
├── FinderPlusEngine Darwin getattrlistbulk scanner, async FolderSizer, FSEvents, HybridSearch, Git, Volumes
├── FinderPlusOps    Merge-First FileOps, FootprintsJournal, BatchRename, Archive, ExternalApps, Shelf, SystemIntegration
└── FinderPlusBrowserUI  120Hz NSTableView, NSCollectionView, Miller Columns, 16MB LRU Thumbnails, D&D, NSMenu, QuickLook
    └── FinderPlusChrome Unified 38pt Chrome, Multi-Pane Split, Dual Address Bar, Sidebar, Shelf, Cmd+K Palette, Sheets
        └── FinderPlus   (@main FinderPlusApp) Deterministic NSWindow, 'misc'/'mvis' & 'aevt'/'odoc' AppleEvents, Carbon Hotkey, fp CLI
```

### Verified Benchmarks

Measured on Apple M2 Max (`arm64`, Release Build):

| Metric | Measured Result |
| :--- | :--- |
| **5,000-File Directory Scan (`getattrlistbulk` + `FileItem` hydration)** | **`~10.3 ms`** median (`-c release`) |
| **Multi-Repo Workspace Search (140+ repos, 24 exclusions)** | **Top-level match `#1` in Batch #1 (`~91 ms`)**, `0` `node_modules` noise |
| **Idle CPU Usage** | **`0.0%`** |
| **Physical Memory Footprint (`TASK_VM_INFO` `phys_footprint`)** | **`~26 MB`** cold launch • **`~55–65 MB`** active 120Hz window with thumbnails & folder sizes |
| **Release Binary Size (`Contents/MacOS/FinderPlus`)** | **`~10.3 MB`** signed `arm64` Mach-O + `993 KB` CoreGraphics `AppIcon.icns` |
| **`.DS_Store` Files Created** | **`0`** |

---

## Download, Build & `fp` CLI Usage

### Prebuilt macOS Installer (Recommended)

Download the latest Apple Silicon (`arm64`, macOS 15+) installer directly from [**GitHub Releases**](https://github.com/oxcod/finder-plus/releases/latest):

- **`FinderPlus-1.0.0-arm64.dmg`** — Open the DMG and drag `FinderPlus.app` into `Applications`.
- **`FinderPlus-1.0.0-arm64.zip`** — Standalone compressed `.app` bundle.

> [!NOTE]
> Release builds are ad-hoc signed (not notarized with a paid Apple Developer ID). On first launch, right-click `FinderPlus.app` → **Open**, or run:
> ```bash
> xattr -cr /Applications/FinderPlus.app
> ```

### Build from Source — Requirements

- macOS 15.0+ (Apple Silicon recommended)
- Swift 6.0+ toolchain (Xcode or macOS Command Line Tools)
- Optional (recommended for fastest deep search & archive support): `fd`, `ripgrep` (`rg`), `Keka`

### Build & Run Unit Tests

```bash
swift build
swift test
swift build -c release
```

### Package & Install `/Applications/FinderPlus.app` + `fp` CLI

```bash
./scripts/build-app-bundle.sh --install
```

This compiles the Release binary, renders `AppIcon.icns` programmatically via CoreGraphics, signs `/Applications/FinderPlus.app` (`com.finderplus.app`), registers LaunchServices document/folder types, and installs the non-blocking `fp` CLI launcher to `~/.local/bin/fp` and `/opt/homebrew/bin/fp`.

### `fp` CLI Reference

```bash
fp                                # Open current working directory ($PWD) in FinderPlus
fp ~/Downloads                    # Open folder in FinderPlus
fp Package.swift                  # Open parent folder and select/reveal Package.swift
fp -d . ./Sources                 # Open two directories side-by-side in Dual Horizontal layout
fp --search "FolderSize" .        # Launch directly into Everything Search (⌘F)
fp --settings-excluded            # Open Settings directly on Excluded Scan Directories
fp --window-size 1440x900 .       # Launch with custom initial window dimensions (default: 1280x800)
fp --activate-default             # Activate FinderPlus as default macOS file manager (NSFileViewer + public.folder)
fp --restore-finder               # Atomically restore Apple Finder (com.apple.finder) as default
fp --version                      # Print version info
fp --help                         # Print CLI usage
```

---

## macOS Finder Replacement & 1-Command Atomic Rollback

FinderPlus replaces Apple Finder completely in user space (**100% SIP-safe** — zero `/System` modifications):

1. Sets global `-g NSFileViewer` to `com.finderplus.app` so *"Show / Reveal in Finder"* across browsers, IDEs, Downloads, and `NSWorkspace.shared.activateFileViewerSelecting` routes directly to FinderPlus via `'misc'/'mvis'` AppleEvents.
2. Registers `com.finderplus.app` as the LaunchServices `public.folder` handler (`'aevt'/'odoc'`).
3. Snapshots pre-activation defaults once to `~/Library/Application Support/FinderPlus/system-integration-backup.json`.
4. Provides a zero-TCC Carbon global summon hotkey (**`⌥⌘Space`**) and menu bar helper (`NSStatusItem`).

### Activate Default Finder Replacement

```bash
fp --activate-default
defaults read -g NSFileViewer   # -> com.finderplus.app
```

### 3-Way Instant Rollback to Apple Finder

You can revert to Apple Finder atomically at any time via any of three independent paths:

1. **CLI**:
   ```bash
   fp --restore-finder
   ```
2. **Standalone Zero-Dependency Emergency Script** (works even if `FinderPlus.app` is uninstalled):
   ```bash
   ./scripts/restore-apple-finder.sh
   ```
3. **In-App**: `Settings & Finder Replacement (⌘,)` → **Restore Apple Finder** (or Menu Bar Icon → **Emergency: Restore Apple Finder**).

---

## Essential Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `Return` / `⌘O` / `⌘↓` | Open selected file(s) or enter folder (**never renames**) |
| `F2` / `⌘Return` | Inline rename with 4-stage smart stem selection cycle |
| `Backspace` / `⌘↑` | Go to parent folder & auto-select exited child folder |
| `⌘[` / `⌘]` | Navigate Back / Forward in tab history |
| `⌘L` / `⇧⌘G` | Edit Address Bar as raw path (`~`, `$ENV`, `Tab` autocomplete) |
| `⌥⌘C` | Copy full POSIX path(s) to clipboard |
| `⌘K` / `⌘F` | Open `0ms` Command Palette / Direct-Disk Everything Search |
| `/` | Instant inline substring filter in active pane |
| `Space` / `⌥⌘I` | Toggle floating Quick Look (`Space`) / docked Inspector Pane (`⌥⌘I`) |
| `Tab` | Switch keyboard focus across visible split panes (`0ms`) |
| `⌃⌘1` / `⌃⌘2` / `⌃⌘3` / `⌃⌘4` | Single / Dual Horizontal / Dual Vertical / Quad 2×2 pane layout |
| `⌘1` / `⌘2` / `⌘3` | Details (`NSTableView`) / Grid (`NSCollectionView`) / Miller Columns |
| `⌘T` / `⌘W` / `⌃Tab` | New Tab / Close Tab / Next Tab in active pane |
| `⌘X` / `⌘C` / `⌘V` / `⌥⌘V` | True Cut (`45%` dim) / Copy / Paste (Merge-First) / Move Here |
| `⌘Z` / `⌘Y` | Undo last file operation / Open Footprints Undo History |
| `⇧⌘N` / `⌥⌘N` | New Folder / New File from Template |
| `⇧⌘R` | Multi-rule Batch Rename with live diff |
| `⇧⌘S` / `⇧⌘B` | Toggle Stash Shelf / Stage selected items on Shelf |
| `⇧⌘M` / `⇧⌘E` | Open in Preferred Terminal / Open in Preferred Code Editor |
| `⇧⌘.` / `⇧⌘J` | Toggle hidden dotfiles (`0ms`) / Calculate all folder sizes now |
| `⌘⌫` / `⌥⌘⌫` | Move to Trash / Permanent Delete (with confirmation) |
| `⌥⌘Space` | Global system-wide hotkey to summon/hide FinderPlus |

---

## Documentation

- [README.zh-CN.md](README.zh-CN.md) — 简体中文说明文档。
- [docs/RESEARCH.md](docs/RESEARCH.md) — Competitive UX study, keyboard matrix, visual design tokens & SIP-safe Finder replacement spec.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Swift 6 module architecture, shared contracts & host tool integration catalog.
- [docs/CODEX_REVIEW.md](docs/CODEX_REVIEW.md) — Full Codex CLI systems & security audit findings and verified remediations.

---

## License

MIT License — see [LICENSE](LICENSE) for details.
