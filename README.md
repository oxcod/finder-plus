# FinderPlus (`fp`)

**120Hz ProMotion Native macOS File Manager & Full Apple Finder Replacement**

FinderPlus is a high-performance, zero-`.DS_Store`, multi-pane native file manager engineered in **Swift 6.4** (`AppKit` + `SwiftUI` hybrid) for Apple Silicon (`arm64`, `macOS 15+` / `macOS 27`). It combines bare-metal Darwin `getattrlistbulk` kernel throughput with Windows 11 Explorer / Directory Opus 13 keyboard & conflict ergonomics, QSpace / ForkLift multi-pane & Stash Shelf workflows, Voidtools Everything direct-disk search, and 100% SIP-safe, 1-command reversible Apple Finder replacement.

---

## Key Capabilities

- **120Hz Virtualized Browser Views (`FinderPlusBrowserUI`)**:
  - Pure AppKit `NSTableView` (**Details** at `24pt` Compact / `28pt` Comfortable / `34pt` Relaxed row density), `NSCollectionView` (**Grid**), and horizontal **Miller Columns**.
  - Strictly bounded **16 MB byte-accounted LRU thumbnail cache** (`QLThumbnailGenerator` off-main-thread + zero-I/O UTType Layer-0 icon cache).
  - **Inline Proportional Folder-Size Bars & Smart Excluded Scan Directories (`排除扫描目录`)**: Async recursive `getattrlistbulk` folder sizing skips 24 configurable heavy directories by default (`node_modules`, `.git`, `.cache`, `.venv`, `target`, `.build`, `DerivedData`, `Pods`, `dist`, `.next`, etc.), displaying a subtle `已跳过 / Skipped` badge with **0 disk I/O** on massive dependency trees.
  - **Folders Always on Top** pinned across both ascending and descending sorts + fast UTF-8 natural numeric sorting (`file2` < `file10`).
  - **Zero-Restart Bilingual UI (`简体中文` / `English`)**: 1-click toolbar **`中 / EN`** switcher (plus `跟随系统 / System` mode) updates every table column, browser view, context menu, QuickLook Inspector, address bar, sidebar, command palette, modal sheet, and macOS menu in `0ms` without restarting.
- **Windows & Directory Opus Ergonomics (`FinderPlusChrome` & `FinderPlusOps`)**:
  - **In-Place Dual-Mode Breadcrumb & Raw Path Address Bar**: Clickable segment pills with `›` sibling-subfolder popovers; press `⌘L` (or click empty bar space) to switch in `0ms` to an editable path input supporting `~`, `$ENV`, Windows backslashes, and `Tab` autocomplete.
  - **True `⌘X` Cut & `⌘V` Paste**: Dims cut items in-place to `45%` opacity with zero disk mutation until `⌘V` (`Esc` cancels cleanly; process-local change-count authorization prevents accidental external moves).
  - **Non-Destructive Merge-First Transfers & Identity-Verified Footprints Undo (`⌘Z` / `⌘Y`)**: Folder collisions default to recursive **Merge** (never wiping non-colliding files). Every create, rename, batch rename, copy, duplicate, move, `.replace` (backed up in `UndoBackups/`), and trash action is recorded with `(dev, inode, size, mtime)` verification and race-free `rmdir()` cleanup.
  - **Keyboard Sanity**: `Return` always opens files or enters folders (**never triggers accidental rename**); `F2` / `⌘Return` initiates inline rename cycling `primary stem` → `base stem` (before `.tar.gz`) → `full name` → `extension`; `Backspace` / `⌘↑` ascends to parent and auto-selects the exited child folder.
- **Multi-Pane Workspaces & Power Developer Tools**:
  - **`0ms` Multi-Pane Layouts**: Switch instantaneously between **Single (`⌃⌘1`)**, **Dual Horizontal (`⌃⌘2`)**, **Dual Vertical (`⌃⌘3`)**, and **Quad 2×2 (`⌃⌘4`)** with per-pane tabs (`⌘T` / `⌘W` / `⌃Tab`), `Tab` pane focus cycling, and **Sync Browsing**.
  - **Phase-0 Shallow-First `⌘F` Everything Search & `0ms` `⌘K` Command Palette**: Dedicated toolbar **`🔍 搜索 ⌘F`** + **`⌘K`** pills. `HybridSearchEngine` executes an immediate Depth-1/Depth-2 `getattrlistbulk` pass with depth-prioritized folder/prefix scoring before streaming deep `fd --min-depth 3 --exclude ...` / `ripgrep` / Spotlight matches—ranking top-level project folders at **#1** in `<100ms` across 140+ repositories while skipping `node_modules`/`.cache` (toggleable per query via the `已跳过排除目录 (24) / Skip Excluded` chip).
  - **Live-Diff Batch Rename (`⇧⌘R`)**, **Stash Shelf (`⇧⌘S`)**, **New File Templates (`⌥⌘N`)**, **Archive Peek / Anti-Tarbomb Extract / Zero-`.DS_Store` Compress** (`.zip`, `.tar.gz`, `.tar.xz`, `.tar.zst`, `.tar`, `.7z`, `.rar`), **Streaming Checksums** (SHA-256, SHA-512, SHA-1, MD5, CRC32), **Inline Git Status Badges** (hardened with `-c core.fsmonitor=false`), and **1-Click Terminal / Editor Launchers** (`Ghostty`, `Kaku`, `Terminal`, `Antigravity`, `Zed`, `VS Code`, `Trae`, `Neovim`).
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

### Verified Benchmarks (Apple M2 Max, `arm64`, Release Build)

| Metric | Measured Result |
| :--- | :--- |
| **5,000-File Directory Scan (`getattrlistbulk` + `FileItem` hydration)** | **`~10.3 ms`** median (`-c release`) |
| **Multi-Repo Workspace Search (140+ repos, 24 exclusions)** | **Top-level match `#1` in Batch #1 (`~91 ms`)**, `0` `node_modules` noise |
| **Idle CPU Usage** | **`0.0%`** |
| **Physical Memory Footprint (`TASK_VM_INFO` `phys_footprint`)** | **`~26 MB`** cold launch • **`~55 MB`** active 120Hz window with thumbnails & folder sizes |
| **Release Binary Size (`Contents/MacOS/FinderPlus`)** | **`~10.3 MB`** signed `arm64` Mach-O + `993 KB` CoreGraphics `AppIcon.icns` |
| **`.DS_Store` Files Created** | **`0`** |

---

## Build, Install & `fp` CLI Usage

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

- [docs/RESEARCH.md](docs/RESEARCH.md) — Competitive UX study, keyboard matrix, visual design tokens & SIP-safe Finder replacement spec.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Swift 6 module architecture, shared contracts & host tool integration catalog.
- [docs/CODEX_REVIEW.md](docs/CODEX_REVIEW.md) — Full Codex CLI systems & security audit findings and verified remediations.

---

## License

MIT License — see [LICENSE](LICENSE) for details.
