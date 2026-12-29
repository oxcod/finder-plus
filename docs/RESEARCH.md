# FinderPlus Product, UX, Visual Design & macOS Integration Research

> **Target Platform**: Apple M2 Max (`arm64`), `macOS 27.0.1`, Swift `6.4` (Zero legacy compatibility overhead)
> **Performance Targets**: Locked **120Hz ProMotion** (`<8.33ms` frame budget), **`<2ms`** directory scan for 10,000+ entries via `getattrlistbulk`, **`<40 MB`** idle resident memory, **`0ms`** keyboard navigation latency.

---

## 1. Executive Summary & Product Thesis

Apple Finder has remained trapped between two incompatible roles: a novice-friendly spatial icon browser from 1984 and a modern developer/power-user workstation tool. Its chronic flaws—single-pane rigidity, no `Cmd+X` file cut, `Enter` triggering accidental renames instead of opening files, historically destructive folder replacement, sluggish Spotlight-coupled search, uneditable path bars, missing folder sizes, and `.DS_Store` littering—force power users to cobble together third-party utilities.

Meanwhile, the 2024–2026 competitive landscape across macOS and Windows reveals a clear blueprint:
- **macOS native contenders** prove that AppKit/C-level architecture (**Nimble Commander**, **Marta**, **ForkLift 4**) achieves unmatched speed and low memory, while newer entrants (**QSpace Pro**, **Bloom**) prove massive demand for **quad-pane workspaces**, **stash shelves**, **operation history/undo**, and **1-click Terminal/Editor integration**.
- **Windows power tools** (**Windows 11 File Explorer**, **Directory Opus 13**, **Voidtools Everything**, **WizTree**, **Files App**) remain decisively ahead in day-to-day ergonomics: **click-to-edit breadcrumb/address bars**, **true `Cut` (`Cmd+X`) with dimmed in-place items**, **safe non-destructive folder merge**, **folders-first natural sorting**, **`F2` stem-only rename + `Enter` to open**, **inline proportional folder-size bars**, and **instant sub-millisecond filename search**.

**FinderPlus** unifies Nimble Commander's bare-metal Darwin speed, Windows Explorer + Directory Opus 13's ergonomic muscle memory, QSpace + Bloom's multi-pane & shelf workflows, and Linear + Raycast's precision dark/light visual craft into a single native Swift 6.4 AppKit + SwiftUI hybrid application capable of replacing Apple Finder as the primary file viewer on macOS with 100% safe, single-command rollback.

---

## 2. 2024–2026 Competitive Landscape Analysis

### 2.1 macOS Finder Replacements & Enhancers

| Product | Core Architecture | Most Praised UX Superpowers | Key Weaknesses / User Complaints (What FinderPlus Must Avoid) |
| :--- | :--- | :--- | :--- |
| **QSpace Pro** | Native macOS + modular extension plugins | • Up to **12 multi-pane layouts** (Dual Horizontal/Vertical, 3-pane, Quad 2×2) saved as named **Workspaces**.<br>• **Stash Shelf**: Persistent/per-window drop zone to collect files across folders before batch move/copy/archive.<br>• **1-Click Terminal & Editor** launcher + **New File** templates + inline **MD5/SHA256/CRC32** checksums.<br>• Interactive editable address bar with path autocomplete. | • **Privacy/Telemetry anxiety**: Frequent Reddit/MacRumors complaints over license "phone-home" network calls.<br>• **Settings fatigue**: Overwhelming wall of preferences and fragmented paid extension licensing.<br>• Slight UI weight when many custom panes/plugins run concurrently. |
| **Bloom** | Modern native macOS (macOS 14+) | • *"Finder, but Refined"* aesthetic (MacStories App of the Year): native translucency without "kitchen-sink" clutter.<br>• **"Footprints" Operation History**: Granular audit log allowing users to step back and undo renames/moves.<br>• **Portal Window**: Floating pocket-sized mini drop-zone for staging screenshots/downloads.<br>• **Direct-disk Search (`Cmd+F`)** scanning tens of thousands of paths in seconds without Spotlight lag + **Peek-in-Archive** inspector. | • Younger feature set for deep developer workflows (fewer customizable context-menu hooks and power columns than Directory Opus or QSpace). |
| **Marta** | Pure Native Swift + Lua scripting | • **Zero-bloat instant cold start** and tiny RAM footprint.<br>• **Keyboard-first orthodox dual-pane** navigation with an instant **Action Lookup / Command Palette** (`Cmd+Shift+P`).<br>• Clean, distraction-free typography and instant inline quick-select/filtering. | • **Mouse-hostile by design**: Lacks rich Quick Look inspector sidebar, visual file shelf/drop stack, and spatial drag-and-drop conveniences. |
| **ForkLift 4** | Native AppKit | • Gold-standard **dual-pane reliability** and non-blocking queued file transfer engine.<br>• **Multi-rule Batch Rename** with live before/after preview, regex, and sequence counters.<br>• **Sync Browsing** (navigating identical relative subfolders in locked dual panes) & folder diff/sync.<br>• Clean `NSFileViewer` integration. | • Strictly capped at **2 panes** (no vertical 3-pane or quad-pane grid).<br>• Heavy focus on remote SFTP/S3 buckets rather than local developer/WizTree disk ergonomics. |
| **Nimble Commander** | Native C++ / Objective-C++ | • **Absolute raw speed benchmark on macOS**: Lists 100,000+ file directories in milliseconds via low-level Darwin syscalls (`getattrlistbulk`) at `<30 MB` idle RAM.<br>• 100% asynchronous non-blocking operations; UI never drops below max refresh rate.<br>• Fast regex batch selection and archive VFS browsing. | • **Utilitarian 1990s Norton Commander UI**: Feels alien to modern macOS HIG; slower OS update cadence. |
| **Path Finder** | Modular Cocoa AppKit | • **Drop Stack** staging shelf, inline **Git status** columns, permissions/ACL octal editor, dual path breadcrumbs, and embedded terminal drawer. | • **Bloat & visual noise**: Heavy memory footprint, slow cold launch, cluttered toolbars, and occasional beachballs on slow/disconnected volumes. |
| **Spacedrive** | Rust core + Tauri / TypeScript WebView | • Modern dark UI, rich media grid, cross-device virtual filesystem taxonomy, and tag-centric organization. | • **WebView & SQLite indexing overhead**: High idle RAM/CPU compared to native AppKit; fights standard local POSIX directory muscle memory. |

### 2.2 Windows Ecosystem Benchmarks (Where Windows Decisively Beats Finder)

1. **Windows 11 File Explorer**:
   - **Dual-Mode Breadcrumb / Editable Address Bar**: Interactive breadcrumbs by default; clicking empty bar space or pressing `Alt+D` / `Ctrl+L` converts the bar *in-place* (zero modal dialog) into a raw path input with full path pre-selected for instant `Cmd+C` copy or `Cmd+V` paste-and-jump.
   - **True `Cut` (`Ctrl+X`) & `Paste` (`Ctrl+V`)**: Cut items remain safely untouched on disk while rendered at **~45–50% opacity** until pasted; `Esc` cancels cut cleanly.
   - **Safe Non-Destructive Folder Merge**: Moving/pasting folder `A` into a directory already containing `A` recursively merges contents and only prompts on actual file-level collisions.
   - **Ergonomic Keyboard Defaults**: `Enter` opens/enters; `F2` renames (selecting filename stem only); `Backspace` ascends to parent folder; `Delete` moves to Recycle Bin; `Shift+Delete` permanently deletes; **Folders Always on Top** is universal.
   - **Right-Click `New >` Menu**: Instant file creation from templates (`.txt`, `.md`, scripts, configs) right inside any directory.
2. **Directory Opus 13**:
   - **Inline Proportional Folder Size Bars**: Background folder size calculation rendered with subtle horizontal bar graphs directly inside the `Size` column so space hogs jump out visually without opening a separate disk analyzer.
   - **Breadcrumb Sibling Dropdowns**: Clicking the `›` separator on any breadcrumb segment pops up all sibling subfolders for 1-click branch pivoting.
   - **`F2` Smart Stem Cycle**: Repeatedly pressing `F2` during inline rename cycles selection through `stem` (`archive.tar`) → `base stem` (`archive`) → `full filename` (`archive.tar.gz`) → `extension` (`gz`).
   - **Live-Diff Batch Rename**: Regex, wildcards, case transforms, metadata tokens, and collision highlighting before execution.
3. **Voidtools Everything**:
   - **Sub-Millisecond Filename Search**: Instantaneous search-as-you-type across hundreds of thousands of paths supporting boolean tokens, `ext:swift`, `size:>10mb`, `dm:today`, and regex without Spotlight's sluggish metadata daemon or UI stalls.
4. **WizTree / TreeSize**:
   - **High-Throughput Async Storage Auditing**: Multi-threaded metadata sweeps returning logical vs. allocated block sizes (`ATTR_FILE_ALLOCSIZE` / `ATTR_FILE_DATALENGTH`) in milliseconds with immediate visual proportion bars.
5. **Files App (Windows Modern Community App)**:
   - Clean, translucent tabbed chrome, inline **Git status & branch indicators**, Miller columns + Details parity, and crisp keyboard command palette.

---

## 3. Pain-Point Matrix: Apple Finder Flaw → Best Reference → FinderPlus Spec

| # | Apple Finder Flaw | Best-in-Class Reference | FinderPlus Definitive Specification |
| :--- | :--- | :--- | :--- |
| **1** | **Uneditable Path Bar** (`Cmd+Shift+G` opens a detached modal sheet; copying current path is buried). | Windows 11 Explorer + Directory Opus 13 | **In-Place Dual-Mode Address Bar**: Default shows clickable breadcrumbs with `›` sibling-folder popovers and drag-drop targets. Clicking empty trailing space or pressing `Cmd+L` switches in `0ms` to raw editable path text (pre-selected), supporting `~` & `$ENV` expansion, `Tab` folder autocomplete, paste-and-`Enter` jump, and a 1-click Copy Path button (`Cmd+Option+C`). |
| **2** | **No `Cmd+X` File Cut** (`Cmd+X` is disabled; users must remember `Cmd+C` then `Cmd+Option+V`). | Windows Explorer + QSpace Pro | **True Non-Destructive `Cmd+X` Cut & `Cmd+V` Paste**: `Cmd+X` records `ClipboardOperation.cut` and dims cut rows/icons in-place to `45%` opacity (`cutState = .cutPending`). Zero disk mutation occurs until `Cmd+V` executes atomic move/copy+unlink. `Esc` cancels cut state. `Cmd+Option+V` ("Move Here") is also supported for macOS muscle memory. |
| **3** | **Catastrophic Folder "Replace"** (Dropping a folder onto a same-named folder historically wiped unique files or hid Merge behind `Option`). | Windows Explorer + Directory Opus 13 | **Merge-First Conflict Resolution Engine**: Folder collisions default to **Recursive Non-Destructive Merge** (`ConflictResolution.merge`). File-level collisions show side-by-side comparison (thumbnail, byte size, modified timestamp, *"Newer"* / *"Larger"* badge) with **Merge**, **Replace**, **Keep Both** (`file (2).ext`), **Skip**, and **"Apply to all (`N` remaining)"**. |
| **4** | **`Enter` Triggers Accidental Rename** instead of opening files or entering folders. | Windows Explorer + Marta + Nimble Commander | **Ergonomic Key Sanity**: `Return`/`Enter` **always opens selected file(s) or enters selected folder**. Inline rename is bound to **`F2`** AND **`Cmd+Return`** (laptop-friendly, zero `Fn` chord needed). `Cmd+Down` and `Cmd+O` also open/enter for macOS muscle memory. |
| **5** | **Rename Selects Extension or Fights Multi-Part Extensions** (easy to accidentally break `.tar.gz` or dotfiles). | Directory Opus 13 | **Smart Stem Selection & `F2` Cycle**: Initiating rename (`F2` / `Cmd+Return`) selects only the stem (`report` in `report.pdf`; full name on dotfiles like `.env`). Pressing `F2` again while editing cycles selection: `primary stem` → `base stem (before .tar.gz)` → `full name` → `extension only`. |
| **6** | **Folders Mixed Alphabetically With Files** unless buried preferences are toggled; inconsistent descending behavior. | Windows Explorer + Nimble Commander | **Folders Always on Top (Default ON)**: `SortDescriptor.foldersFirst = true` pins directories above files across **both ascending and descending** sorts (toggleable via column header menu or `Cmd+Shift+.` / View menu), paired with fast natural numeric comparison (`file2` < `file10`). |
| **7** | **Blank `—` Folder Sizes** in List View unless heavy `Calculate All Sizes` bogging down Finder is enabled. | WizTree + Directory Opus 13 | **Async `getattrlistbulk` Folder Sizing + Inline Bars**: Non-blocking background recursive size worker with FSEvents cache invalidation. Displays exact right-aligned `tabular-nums` folder size overlaid on a subtle **inline proportional bar** normalized against the largest sibling item in the directory. |
| **8** | **Single-Pane Window Juggling** when moving, diffing, or organizing across project directories. | QSpace Pro + Bloom + ForkLift 4 | **First-Class Multi-Pane & Saved Workspaces**: Instant `0ms` switching between **Single (`Cmd+1` / layout toggle)**, **Dual Horizontal (`Left | Right`)**, **Dual Vertical (`Top / Bottom`)**, and **Quad (`2×2`)** panes, plus per-pane tabs, **Sync Browsing**, and a persistent **Stash Shelf (Drop Stack)** for staging files across arbitrary paths. |
| **9** | **No "New File" Action & Weak Dev Tooling** (Creating a `.md` or `.swift` file or opening Ghostty/Cursor requires Terminal detours). | Windows Explorer + QSpace Pro + Path Finder | **Developer Toolbar & Context Menu**: Right-click / shortcut **New File** with extensible templates (`.txt`, `.md`, `.json`, `.swift`, `.py`, `.sh` `+x`), **1-click Open in Terminal / Open in Editor** auto-detecting installed apps on host (`Ghostty`, `iTerm2`, `Warp`, `Terminal`, `Antigravity`, `Cursor`, `VS Code`, `Zed`, `Xcode`), inline **Git status badges**, and **Copy Path** variants. |
| **10** | **Sluggish Spotlight-Coupled Search** that misses dot-directories, `node_modules`, or system paths. | Voidtools Everything + Bloom | **Everything-Grade Dual Search + `Cmd+K` Palette**: Parallel `getattrlistbulk` direct-disk walker + hot in-memory path index delivering sub-15ms instant filtering on 100k+ entries (`ext:`, `size:`, `dm:`, `/regex/`), paired with a `0ms` **`Cmd+K` Command Palette** for jumping to folders, running batch actions, and switching workspaces. |
| **11** | **`.DS_Store` Pollution** across Git repositories, ZIP archives, USB drives, and SMB/NAS shares. | Marta + Nimble Commander | **Strict Zero-`.DS_Store` Guarantee**: FinderPlus **never creates or mutates `.DS_Store`**. Per-directory view modes and column widths live cleanly in `~/Library/Application Support/FinderPlus/`. Includes 1-click *"Strip `.DS_Store` on Archive / Clean Folder"* action. |
| **12** | **Opaque / Irreversible File Mistakes** and weak batch renaming. | Bloom ("Footprints") + ForkLift 4 | **Rewindable Operation Journal + Live-Diff Batch Rename**: Every move, copy, rename, new file, and trash operation is logged in an undoable session journal (`Cmd+Z` / History popover). Batch Rename (`Cmd+Shift+R`) previews regex/sequence/case diffs and flags collisions before touching disk. |
| **13** | **60Hz Micro-Stutters & Column Truncation** on 10,000+ file folders and narrow Miller/Details columns. | Nimble Commander | **120Hz Virtualized AppKit Engine**: Pure AppKit `NSTableView` & `NSCollectionView` cell reuse backed by Darwin `getattrlistbulk` (`<2ms` scan), off-main-thread `QLThumbnailGenerator` bounded LRU cache, smart middle-truncation, and double-click auto-fit column dividers. |

---

## 4. Complete Keyboard Shortcut Specification

> **Design Rule**: Every daily action is reachable without lifting hands from the keyboard. Windows power-user expectations (`Enter`, `F2`, `Backspace`, `Cmd+X`, `Cmd+L`) work out of the box alongside cherished macOS shortcuts (`Space` Quick Look, `Cmd+Up/Down`, `Cmd+Option+V`, `Cmd+Shift+G`).

### 4.1 Navigation & Address Bar

| Action | Primary Shortcut | Secondary / Alternate | Behavior Specification |
| :--- | :--- | :--- | :--- |
| **Open File / Enter Folder** | `Return` (`Enter`) | `Cmd + Down` / `Cmd + O` | Opens selected file(s) in default app; enters selected directory in current pane. **Never triggers rename.** |
| **Go to Parent Directory** | `Backspace` (`Delete`) | `Cmd + Up` | Ascends one directory level and **auto-selects & scrolls to the child folder** just exited (ignored when a text field is first responder). |
| **Navigate Back / Forward** | `Cmd + [` / `Cmd + ]` | `Mouse Button 4 / 5` / `Cmd + Left / Right` | Steps backward/forward in active pane's navigation history stack. |
| **Edit Address Bar (Raw Path)** | `Cmd + L` | `Cmd + Shift + G` / Click empty bar | Switches breadcrumb bar in-place (`0ms`) to raw path input with full path pre-selected; `Return` jumps, `Esc` restores breadcrumbs. |
| **Quick Jump Home / Desktop / Downloads** | `Cmd + Shift + H` / `D` / `L` | — | Jumps active pane directly to `~`, `~/Desktop`, or `~/Downloads`. |
| **Quick Jump Applications / Root (`/`)** | `Cmd + Shift + A` / `Cmd + Shift + C` | — | Jumps active pane to `/Applications` or Computer volumes overview. |
| **Instant Type-Ahead Filter / Jump** | Printable char (`a–z`, `0–9`) or `/` | `Cmd + F` (Full Search) | Typing printable characters jumps to matching item (or `/` opens instant inline substring/fuzzy filter bar; `Esc` clears filter). |

### 4.2 File Operations & Clipboard

| Action | Primary Shortcut | Secondary / Alternate | Behavior Specification |
| :--- | :--- | :--- | :--- |
| **Inline Rename (Smart Stem)** | `F2` | `Cmd + Return` | Edits item name inline selecting **filename stem only**. Pressing `F2` again cycles `stem` → `base stem` → `full name` → `extension`. |
| **Batch Rename** | `Cmd + Shift + R` | — | Opens multi-rule Batch Rename sheet when ≥2 items selected (or works on single item with regex/date tokens). |
| **Copy Items** | `Cmd + C` | — | Copies file URLs to `NSPasteboard` and sets `ClipboardOperation.copy` (clears any active `cutPending` state). |
| **True Cut Items** | `Cmd + X` | — | Copies file URLs to pasteboard with `ClipboardOperation.cut`; dims items in-place to `45%` opacity. `Esc` cancels cut state. |
| **Paste (Copy or Execute Cut Move)** | `Cmd + V` | — | Copies items (if `copy`) or atomically moves items and clears `cutPending` (if `cut`), invoking Merge-First Conflict Dialog on collisions. |
| **Move Here (macOS Classic)** | `Cmd + Option + V` | — | Moves `Cmd+C`-copied items into active directory (full parity with macOS Finder muscle memory). |
| **Duplicate** | `Cmd + D` | — | Duplicates selected item(s) in-place with smart numeric suffix (`name copy.ext` / `name 2.ext`). |
| **New Folder** | `Cmd + Shift + N` | — | Creates `Untitled Folder` inline in current directory and immediately activates stem rename editor. |
| **New File (Template Picker / Instant)** | `Option + Cmd + N` | — | Opens instant keyboard-navigable template popover (`.txt`, `.md`, `.swift`, `.json`, `.py`, `.sh`, custom) and begins inline stem rename. |
| **Move to Trash** | `Cmd + Backspace` | `Forward Delete` (`Fn + Backspace`) | Moves selected item(s) to macOS Trash via `FileManager.trashItem` and pushes undo entry to Operation History. |
| **Permanent Delete** | `Cmd + Option + Backspace` | `Shift + Forward Delete` | Opens high-clarity destructive confirmation modal showing count + total bytes; permanently unlinks upon confirmation. |
| **Undo / Operation History** | `Cmd + Z` | `Cmd + Y` (History Log) | Undoes last file operation (rename, move, copy, trash, new file); `Cmd+Y` toggles "Footprints" Operation History popover. |

### 4.3 Selection, Preview, Multi-Pane & Developer Superpowers

| Action | Primary Shortcut | Secondary / Alternate | Behavior Specification |
| :--- | :--- | :--- | :--- |
| **Quick Look Preview** | `Space` | `Cmd + Y` (macOS alt) | Toggles native floating `QLPreviewPanel` tracking selection at 120Hz as Up/Down arrows move through list. |
| **Toggle Right Inspector / Preview Pane** | `Cmd + I` (Popover) / `Cmd + Option + I` (Pane) | `Cmd + Shift + P` | `Cmd+I` opens rich File Info/Checksum sheet; `Cmd+Option+I` toggles docked right-hand Quick Look + Metadata Inspector pane. |
| **Switch Active Pane** | `Tab` | `Cmd + `` ` `` (within panes) | Cycles keyboard focus across visible panes (`Pane 1 → Pane 2 → Pane 3 → Pane 4`) in `0ms` with crisp focus ring update. |
| **Layout: Single / Dual-H / Dual-V / Quad** | `Ctrl + Cmd + 1` / `2` / `3` / `4` | Toolbar Layout Pill | Instantaneously reconfigures workspace into Single, Dual Left\|Right, Dual Top/Bottom, or Quad 2×2 panes. |
| **New Tab / Close Tab / Next Tab** | `Cmd + T` / `Cmd + W` / `Ctrl + Tab` | `Cmd + 1…9` (Tab index) | Manages tabs within the currently focused pane (`Cmd+Shift+T` reopens last closed tab or see Terminal below). |
| **Toggle Stash Shelf (Drop Stack)** | `Cmd + Shift + S` | Drag file to window edge | Toggles docked/floating Stash Shelf; `Cmd+Shift+B` stages selected items directly onto the Shelf without dragging. |
| **Open Current Dir in Terminal** | `Cmd + Shift + M` | `Ctrl + ~` | Opens current directory in preferred detected terminal (`Ghostty`, `iTerm2`, `Warp`, `Terminal`). |
| **Open in Code Editor** | `Cmd + Shift + E` | — | Opens selected file(s) or current folder in preferred detected editor (`Antigravity`, `Cursor`, `VS Code`, `Zed`, `Xcode`). |
| **Copy Full POSIX Path** | `Cmd + Option + C` | `Cmd + Shift + C` (menu) | Copies exact POSIX path(s) (newline-separated for multi-selection) to clipboard with subtle status-bar confirmation pill. |
| **View Modes: Details / Grid / Columns** | `Cmd + 1` / `Cmd + 2` / `Cmd + 3` | — | Switches active pane between `Details` (`NSTableView`), `Grid` (`NSCollectionView`), and `Columns` (Miller view). |
| **Toggle Hidden Dotfiles** | `Cmd + Shift + .` | — | Toggles visibility of dotfiles (`.git`, `.env`, `.config`) instantaneously (`0ms` filter toggle, no disk re-scan). |
| **Calculate All Folder Sizes Now** | `Cmd + Shift + J` | — | Prioritizes recursive folder size sweep + inline visual bars for all visible directories in active pane. |
| **Command Palette / Everything Search** | `Cmd + K` | `Cmd + Option + F` | Opens instant `0ms` Raycast/Linear-style Command & Global File Search Palette. |
| **Global System Summon Hotkey** | `Option + Cmd + Space` | Configurable | System-wide hotkey bringing FinderPlus to front (or toggling floating Stash Portal). |

---

## 5. Visual, Layout & 120Hz Motion Design Specification

> **Design System Foundation**: Synthesized from `qiaomu-design` standards—combining **Linear** & **Raycast** dark-mode luminance precision, **Carbon 4px/8px structural grid**, **W3C Chinese Typography (`clreq`)** legibility discipline, and **Emil Kowalski / Apple Fluid Interfaces** motion laws.

### 5.1 Window Anatomy & Spatial Hierarchy

```text
┌──────────────────────────────────────────────────────────────────────────────────────────┐
│ [● ● ●]  [◀ ▶ ↑]  [ Sidebar ◧ ]   ~/projects/finder-plus/Sources › FinderPlusCore  [📋]  │ ← 38pt Unified Toolbar + 28pt Dual-Mode Breadcrumb/Address Bar
│                                   [🔍 Filter / Cmd+K]  [◫ Layout] [⌘>_ Term] [✎ Code]   │
├───────────────┬───────────────────────────────────┬──────────────────┬───────────────────┤
│ FAVORITES     │ Name ▲         Size      Modified │ Name        Size │ PREVIEW / INFO    │
│  🏠 Home      │ 📁 Models   ██ 1.4 MB   Today 14:20│ 📁 Tests   64 KB │ ┌───────────────┐ │
│  🖥 Desktop   │ 📁 Protocols █ 420 KB   Today 14:18│ 📄 Pack…  2.1 KB │ │               │ │
│  ⬇ Downloads │ 📄 FileItem…   12.4 KB  Today 14:22│                  │ │  Quick Look   │ │
│  📄 Documents │ 📄 ThemeTok…    8.1 KB  Today 14:10│                  │ │   Live View   │ │
│               │ 📄 OldDraft…    4.0 KB  (Cut 45%)  │                  │ └───────────────┘ │
│ VOLUMES       │                                   │                  │ SHA256: 8f3c…a91b │
│  💾 Macintosh │ ← Active Pane (1px Focus Ring +   │ ← Inactive Pane  │ 12.4 KB (16 KB)   │
│     412GB free│   Surface Luminance Lift)         │                  │ rwxr-xr-x  main ● │
├───────────────┴───────────────────────────────────┴──────────────────┼───────────────────┤
│ 📥 STASH SHELF (3 staged): [report.pdf ×] [logo.svg ×] [config.json ×]│ [Move Here] [Clear]│ ← Collapsible Stash Shelf (`36pt` bar or floating Portal)
├──────────────────────────────────────────────────────────────────────┴───────────────────┤
│ 142 items (3 selected • 24.5 KB)  │  Folders First • Natural Sort  │  412.8 GB available │ ← 24pt Precision Status Bar (`tabular-nums`)
└──────────────────────────────────────────────────────────────────────────────────────────┘
```

1. **Grid & Key Lines (`4pt` Micro / `8pt` Structural Grid)**:
   - Unified Top Chrome: `38pt` height (compact, single-row or clean split with per-pane `28pt` tab + breadcrumb bar in multi-pane mode).
   - Translucent Sidebar: `200pt` default width (`160pt–280pt` resizable, collapsible to `0pt` removing it completely from the focus/accessibility responder chain). Uses `NSVisualEffectView` (`.sidebar`, `.withinWindow`), switched to solid `surface-sidebar` when *Reduce Transparency* is active.
   - Inspector / Preview Sidebar: `260pt` default width (`220pt–380pt`), collapsible on the trailing edge.
   - Precision Status Bar: `24pt` fixed height at window bottom; zero layout shift during async operations.
2. **Multi-Pane Focus Discipline (`qiaomu-design` Anti-Clutter Rule)**:
   - **Strictly NO left-vertical-bar accent stripes on selected rows or cards, and NO italic text anywhere in UI.**
   - Active vs. Inactive Pane distinction uses **three coordinated, low-noise cues**:
     1. **Container Ring**: Active pane has a crisp `1pt` inner border in `border-pane-active` (`rgba(113, 112, 255, 0.45)` dark / `rgba(79, 86, 211, 0.40)` light); inactive panes use `border-subtle` (`rgba(255,255,255,0.06)`).
     2. **Surface Luminance Step**: Active pane canvas sits one luminance step clearer (`surface-canvas-active`) than inactive panes (`surface-canvas-inactive`), avoiding heavy drop shadows on dark surfaces.
     3. **Selection Fill Differentiation**: Selected rows in the *active* pane use `selection-bg-active` (rich tinted accent fill); selected rows in *inactive* panes drop smoothly to `selection-bg-inactive` (neutral `rgba(255,255,255,0.07)` dark / `rgba(0,0,0,0.06)` light) so the eye knows within `<50ms` where `Enter` or `Cmd+Backspace` will act.

### 5.2 120Hz Table Density & Column Engineering

| Density Preset | Row Height | Icon Size | Primary Font | Metadata Font | Horizontal Cell Gap | Rows Visible in `1000pt` Pane |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Compact (Default)** | **`24pt`** | `16 × 16pt` | `12.5pt` Regular/500 | `11.5pt` Regular | `8pt` | **~41 rows** |
| **Comfortable** | **`28pt`** | `18 × 18pt` | `13.0pt` Regular/500 | `12.0pt` Regular | `10pt` | ~35 rows |
| **Relaxed** | **`34pt`** | `22 × 22pt` | `13.5pt` Regular/500 | `12.0pt` Regular | `12pt` | ~29 rows |

- **120Hz Virtualization Rules**:
  - Details view MUST use AppKit **`NSTableView`** (view-based with static identifier cell reuse, `usesStaticContents = false`, `floatsGroupRows = false`, fixed uniform `rowHeight` for $O(1)$ scroll offset math). Never use SwiftUI `List` or `Table` for directory rows—SwiftUI diffing drops below 120Hz above ~5,000 items.
  - Grid view MUST use AppKit **`NSCollectionView`** with uniform item sizes and recycled item views.
  - **Zero Synchronous Disk or Thumbnail Work on Main Thread**: Cell configuration reads strictly from immutable value-type `FileItem` structs in memory. Icons start with cached UTType vector/bitmap symbols and upgrade asynchronously via `QLThumbnailGenerator` capped by a strict **16 MB LRU cache** (canceling in-flight requests for rows that scroll off-screen).
- **Inline Proportional Folder Size Bar**:
  - Rendered inside the `Size` column cell behind the right-aligned `tabular-nums` text: a `3pt`-radius horizontal bar anchored to the trailing edge (or leading edge of the Size cell), width = `clamp(4pt, (itemSize / maxSiblingSize) * columnWidth, columnWidth - 8pt)` (with optional logarithmic scale toggle so 50 MB folders remain visible next to a 20 GB folder), filled at `12%` accent opacity (`fill-size-bar`).

### 5.3 Typography & CJK Legibility Rules

- **Font Stack (Zero Bundled Font Bloat)**:
  - UI & Filenames: Native macOS system stack (`SF Pro Text` + `PingFang SC` automatic fallback).
  - Numeric Columns (Size, Modified/Created Dates, Item Counts): `NSFont.monospacedDigitSystemFont(ofSize:weight:)` (`tabular-nums` mandatory so byte sizes and timestamps align vertically down to the pixel).
  - Raw Paths, Octal/POSIX Permissions (`rwxr-xr-x`), Checksums, Git Short-SHAs: `SF Mono` (`NSFont.monospacedSystemFont`).
- **Strict Typography Constraints (`chinese-typography.md` & `apple-fluid-interfaces.md`)**:
  - **Zero Negative Letter-Spacing (`tracking = 0`)** on all file lists, breadcrumbs, menus, and body text (negative tracking crushes Chinese character strokes into illegible blobs).
  - **Font Weights**: Use strictly **`Regular (400)`** for standard filenames, **`Medium (500)`** for active tab/breadcrumb leaf/column sort header, and **`Semibold (600)`** for dialog titles. Avoid `Bold (700)` (`PingFang SC` lacks native 700 and synthesizes blurry strokes) and **forbid italics (`0` oblique)** everywhere.
  - **Smart Middle Truncation**: Filename cells use `.byTruncatingMiddle` so file extensions and trailing sequence numbers (`render_pass_0041.exr`, `render_pass_0042.exr`) are never hidden when columns narrow.
  - **Bilingual Spacing**: UI copy follows Pangu spacing (`共 142 项`, `24.5 MB`, no space before `%`).

### 5.4 Semantic Color Tokens (Dark-First Precision + Crisp Light Mode)

> **Token Discipline**: Components reference semantic role tokens (`ThemeTokens`), never raw hex literals. Every interactive state (`default`, `hover`, `active`, `selected-focused`, `selected-unfocused`, `focus-visible`, `cut-pending`, `disabled`) is visually distinct. Dark mode avoids pure `#000000` backgrounds and pure `#FFFFFF` body text (`rgba(255,255,255,0.88)` achieves `>12:1` AAA CJK contrast without halation glare).

| Semantic Token | Dark Mode (Obsidian Blue-Cool) | Light Mode (Crisp Studio Neutral) | Usage Role |
| :--- | :--- | :--- | :--- |
| `surface.windowBg` | `#0B0C0E` | `#F4F5F8` | Root window & inactive chrome foundation |
| `surface.paneActive` | `#111317` | `#FFFFFF` | Active file browser pane canvas |
| `surface.paneInactive` | `#0D0F12` | `#F8F9FB` | Unfocused multi-pane canvas (subtle luminance step) |
| `surface.elevated` | `#181B20` | `#FFFFFF` | Command Palette (`Cmd+K`), popovers, batch rename sheet |
| `surface.rowAlternate` | `rgba(255, 255, 255, 0.018)` | `rgba(0, 0, 0, 0.018)` | Optional ultra-subtle alternating table row striping |
| `surface.rowHover` | `rgba(255, 255, 255, 0.045)` | `rgba(0, 0, 0, 0.035)` | Pointer hover feedback (pointer-fine devices) |
| `selection.activePaneBg` | `rgba(94, 106, 210, 0.28)` | `rgba(79, 90, 210, 0.14)` | Selected row/card fill inside focused pane |
| `selection.inactivePaneBg`| `rgba(255, 255, 255, 0.07)` | `rgba(0, 0, 0, 0.06)` | Selected row/card fill inside unfocused pane |
| `text.primary` | `#E4E6EB` (`rgba(255,255,255,0.89)`) | `#181A1F` (`rgba(0,0,0,0.89)`) | Filenames, active breadcrumb leaf (≥7:1 AAA contrast) |
| `text.secondary` | `#9CA3AF` (`rgba(255,255,255,0.62)`) | `#525866` (`rgba(0,0,0,0.65)`) | Size, Modified Date, inactive tabs, parent breadcrumbs |
| `text.tertiary` | `#636A75` (`rgba(255,255,255,0.40)`) | `#8A909E` (`rgba(0,0,0,0.45)`) | File extensions (optional dim), placeholders, empty states |
| `text.disabled` | `rgba(255, 255, 255, 0.25)` | `rgba(0, 0, 0, 0.26)` | Disabled controls |
| `border.subtle` | `rgba(255, 255, 255, 0.065)` | `rgba(0, 0, 0, 0.075)` | Pane dividers, table header underline, toolbar hairline |
| `border.strong` | `rgba(255, 255, 255, 0.12)` | `rgba(0, 0, 0, 0.14)` | Inputs, floating Command Palette ring |
| `border.paneFocus` | `rgba(113, 112, 255, 0.50)` | `rgba(79, 90, 210, 0.48)` | `1pt` crisp active-pane containment ring |
| `accent.primary` | `#6E78FF` | `#4F5AD2` | Primary CTAs, active filter chip, focus ring |
| `fill.folderSizeBar` | `rgba(110, 120, 255, 0.14)` | `rgba(79, 90, 210, 0.12)` | Inline proportional folder/file size bar inside Size cell |
| `state.cutPendingAlpha` | `0.45` | `0.45` | Opacity multiplier applied to `Cmd+X` cut items in-place |
| `status.gitModified` | `#F5B041` | `#C87D0A` | Modified working-tree badge (`M`) |
| `status.gitAdded` | `#34D399` | `#0F8A5F` | Staged / untracked clean addition badge (`A` / `U`) |
| `status.destructive` | `#FF6363` | `#D9383A` | Permanent delete warning, batch-rename collision alert |

### 5.5 Motion & Micro-Interaction Laws (`motion-craft.md` & `apple-fluid-interfaces.md`)

1. **The Frequency Law — Zero Animation (`0ms`) on High-Frequency & Keyboard Actions**:
   - Actions executed 50–500×/day (`Up/Down` row selection, `Enter` folder open, `Backspace` parent jump, `Tab` pane focus switch, `Cmd+L` address bar toggle, `Cmd+K` Command Palette open/close, `Cmd+T`/`Cmd+W` tabs, `Cmd+Shift+.` hidden files) MUST execute in **`0ms` (next VSync frame, `<8.33ms`) with ZERO fade/slide animation**. Just like Raycast's launcher, instant appearance feels dramatically faster than even a 120ms fade.
2. **Direct Manipulation (`1:1` Tracking & Velocity Handoff)**:
   - Dragging files to the Stash Shelf, resizing columns, or dragging multi-pane split dividers tracks pointer movement **1:1 at 120Hz**, preserving initial grab offset.
   - Releasing a dragged shelf card or collapsible drawer hands pointer velocity to a **critically damped spring (`duration: 0.22s, bounce: 0.0`)**—no toy bounce unless flicked with real momentum (`bounce <= 0.15`).
3. **Low-Frequency Popovers & Sheets (`<= 200ms`, Asymmetric Exit)**:
   - Toolbar button press feedback: immediate `mouseDown` scale `0.97` (`100ms` ease-out `cubic-bezier(0.23, 1, 0.32, 1)`).
   - Popovers (New File Templates, Checksums, Operation History): anchor `transform-origin` to trigger button, enter from `scale(0.96) + opacity: 0` in **`150ms`**, exit faster in **`100ms`**. Never animate from `scale(0)`, never use `ease-in`, and animate **only GPU-composited `transform` and `opacity`** (never animate layout width/height).
   - Respect `accessibilityDisplayShouldReduceMotion` by replacing all spatial transforms with instant or `80ms` opacity crossfades.

---

## 6. macOS Finder Replacement & 100% Safe Rollback Specification

### 6.1 Architectural Boundary: Why User-Space Replacement Is 100% SIP-Safe

On modern macOS (`macOS 27.0.1` with System Integrity Protection and Signed System Volume), `/System/Library/CoreServices/Finder.app` lives on the cryptographically sealed read-only system volume and manages three OS-private duties:
1. Drawing Desktop icons/stacks (`CreateDesktop`),
2. Hosting the Dock's special Trash tile IPC, and
3. Acting as the fallback `com.apple.finder` LaunchServices bundle.

**Golden Rule**: FinderPlus **NEVER touches SIP, SSV, TCC private databases, or `/System` binaries**. Just like **QSpace Pro**, **ForkLift 4**, and **Path Finder**, FinderPlus achieves complete day-to-day replacement entirely through documented and standard user-domain LaunchServices / `UserDefaults` / AppleEvent hooks—meaning every folder double-click, browser *"Show in Finder"*, Xcode/VS Code *"Reveal in Finder"*, CLI `fp` call, and global hotkey routes directly to FinderPlus, while rollback is 100% atomic and non-destructive.

### 6.2 Complete 7-Point Replacement Mechanism

#### 1. `Info.plist` Document Types, URL Schemes & Services
FinderPlus's app bundle (`com.finderplus.app`) declares support for directories, volumes, and `file://` reveal services:
```xml
<key>CFBundleIdentifier</key>
<string>com.finderplus.app</string>
<key>CFBundleDocumentTypes</key>
<array>
    <dict>
        <key>CFBundleTypeName</key>
        <string>Folder</string>
        <key>CFBundleTypeRole</key>
        <string>Viewer</string>
        <key>LSHandlerRank</key>
        <string>Alternate</string>
        <key>LSItemContentTypes</key>
        <array>
            <string>public.folder</string>
            <string>public.directory</string>
            <string>public.volume</string>
        </array>
    </dict>
</array>
```

#### 2. Global `NSFileViewer` Override (Intercepts "Show / Reveal in Finder" System-Wide)
AppKit's `NSWorkspace.shared.activateFileViewerSelecting(_:)` and third-party apps (Safari, Chrome, Arc, Ego Browser, Xcode, Cursor, VS Code, Slack, Telegram) check the global `-g NSFileViewer` preference to determine which bundle ID receives reveal requests:
```bash
defaults write -g NSFileViewer -string "com.finderplus.app"
```

#### 3. AppleEvent Handlers (`'misc'`/`'mvis'` Reveal & `'aevt'`/`'odoc'` Open)
When `NSFileViewer` points to `com.finderplus.app`, macOS dispatches AppleEvents to FinderPlus (auto-launching it if not running). `FinderPlusApp` MUST register handlers in `applicationWillFinishLaunching(_:)` (before first window restoration so cold-launch events are never dropped!):
- **Reveal Event**: `AEEventClass(kAEMiscStandards)` (`'misc'`) + `AEEventID(kAEShow)` (`'mvis'`). Extracts `keyDirectObject` (`'----'`) supporting single `typeFileURL`, `typeAlias`, string path, or `AEList` of multiple URLs → opens parent folder in active pane/tab, scrolls to target item(s), and selects them.
- **Open Folder Event**: `kCoreEventClass` (`'aevt'`) + `kAEOpenDocuments` (`'odoc'`) / `application(_:open:)` → opens directory URLs directly in FinderPlus.

#### 4. LaunchServices Default Handler for `public.folder`
Registers FinderPlus as the default handler when opening folders from Spotlight, Dock stacks, Desktop, or 3rd-party launchers:
1. Primary Swift API (`macOS 12+`):
   ```swift
   try await NSWorkspace.shared.setDefaultApplication(
       at: Bundle.main.bundleURL,
       toOpen: .folder
   )
   ```
2. Synchronized `com.apple.LaunchServices/com.apple.launchservices.secure` `LSHandlers` user-domain entry for `LSHandlerContentType = "public.folder"` -> `LSHandlerRoleAll = "com.finderplus.app"`.

#### 5. Optional Finder Desktop & Quit Controls (Opt-In Toggle in Preferences)
Users who want Apple Finder completely out of sight can toggle two optional, reversible user-defaults switches inside FinderPlus Settings:
- **Allow Quitting Apple Finder**: `defaults write com.apple.finder QuitMenuItem -bool true` (lets FinderPlus quit `com.apple.finder` cleanly so it consumes `0 MB` RAM when unused).
- **Hide Desktop Icons (Clean Wallpaper Mode)**: `defaults write com.apple.finder CreateDesktop -bool false && killall Finder`.

#### 6. CLI `fp` Launcher, Global Hotkey & Menu Bar Helper
- **CLI Tool (`fp`)**: Installed via 1-click symlink to `/usr/local/bin/fp` or `~/.local/bin/fp` (and `/opt/homebrew/bin/fp` if writable):
  - `fp` → Opens current working directory (`$PWD`) in FinderPlus.
  - `fp <file-or-dir>` → Opens directory or reveals & highlights `<file>` in FinderPlus.
  - `fp -d <dirA> <dirB>` → Opens `<dirA>` and `<dirB>` side-by-side in Dual Horizontal mode.
- **Global Summon Hotkey (`Option+Cmd+Space`)**: Native Carbon `RegisterEventHotKey` registration (requires zero invasive Input Monitoring / Accessibility TCC prompts!) to summon/hide FinderPlus or pop up the floating Stash Portal from any full-screen app.
- **Lightweight Menu Bar Item (`NSStatusItem`)**: Optional menu bar icon providing:
  - Quick status indicator (`Default File Viewer: FinderPlus ●`),
  - External volumes list with **1-Click Safe Eject / Eject All**,
  - Quick jump to recent workspaces & Stash Shelf,
  - **1-Click "Restore Apple Finder"** emergency switch.

### 6.3 100% Safe Atomic Rollback Specification

Before enabling Finder replacement for the first time, `SystemIntegrationService` snapshots the user's pre-existing `NSFileViewer`, `CreateDesktop`, `QuitMenuItem`, and `public.folder` handler into `~/Library/Application Support/FinderPlus/system-integration-backup.json`.

Rollback is available via **three redundant paths** so the user can never be stranded (even if `FinderPlus.app` is moved to Trash):
1. **In-App Settings / Menu Bar**: *"Restore Apple Finder as Default"* button.
2. **CLI Command**: `fp --restore-finder`.
3. **Standalone Shell Script**: `scripts/restore-apple-finder.sh` in the repository root.

#### Exact Atomic Rollback Sequence (`restore-apple-finder.sh` & `SystemIntegrationService.restoreAppleFinder()`)
```bash
#!/usr/bin/env bash
set -euo pipefail

# 1. Remove global NSFileViewer override ("Show in Finder" reverts to Apple Finder)
defaults delete -g NSFileViewer 2>/dev/null || true

# 2. Restore Apple Finder desktop & standard quit behavior
defaults delete com.apple.finder CreateDesktop 2>/dev/null || true
defaults delete com.apple.finder QuitMenuItem 2>/dev/null || true

# 3. Rebind public.folder in LaunchServices back to com.apple.finder
python3 - <<'PY'
import os, plistlib, subprocess

plist_path = os.path.expanduser(
    "~/Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist"
)
if os.path.exists(plist_path):
    with open(plist_path, "rb") as f:
        data = plistlib.load(f)
    handlers = [
        h for h in data.get("LSHandlers", [])
        if h.get("LSHandlerContentType") not in ("public.folder", "public.directory")
    ]
    handlers.append({
        "LSHandlerContentType": "public.folder",
        "LSHandlerRoleAll": "com.apple.finder",
    })
    data["LSHandlers"] = handlers
    with open(plist_path, "wb") as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_BINARY)
PY

# 4. Flush LaunchServices user cache & relaunch Apple Finder cleanly
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f /System/Library/CoreServices/Finder.app >/dev/null 2>&1 || true
killall cfprefsd 2>/dev/null || true
killall Finder 2>/dev/null || true
open -a /System/Library/CoreServices/Finder.app
```

---

## 7. Architectural Contract Checklist for `FinderPlusCore`

To ensure zero file overlap across downstream implementation modules (`FinderPlusEngine`, `FinderPlusOps`, `FinderPlusBrowserUI`, `FinderPlusChrome`, `FinderPlusApp`), `FinderPlusCore` should codify these exact domain findings:

1. **`FileItem` Value Semantics**: Must remain lightweight, immutable `Sendable` structs populated directly from `getattrlistbulk` buffers (`url`, `name`, `stem`, `ext`, `logicalSize`, `allocatedSize`, `modDate`, `creationDate`, `isDirectory`, `isPackage`, `isSymlink`, `isHidden`, `posixPermissions`, `finderTags`, `gitStatus`, `contentType`, `cutState`). No `NSImage` stored inside `FileItem`—thumbnails/icons live in a separate UI-side bounded LRU cache keyed by `(URL, modDate, size)`.
2. **`FolderSizeState`**: Enum supporting `.uncalculated`, `.calculating(partialBytes: Int64)`, `.ready(logicalBytes: Int64, allocatedBytes: Int64, proportionOfMaxSibling: Double)`, and `.failed` so `NSTableView` cells render inline proportional bars without re-querying.
3. **`SortDescriptor`**: Always carries `foldersFirst: Bool = true`, `field: SortField`, `ascending: Bool`, keeping directories pinned above files in both ascending and descending directions, backed by natural numeric filename ordering.
4. **`ConflictResolution` & `OperationRecord`**: Supports `.merge` (default for folder collisions), `.replace`, `.keepBoth`, `.skip`, plus an undoable `OperationRecord` model powering `Cmd+Z` and the Operation History popover.
5. **`DetectedExternalApp`**: Typed descriptors for auto-discovered local terminals and editors (bundle URL, CLI executable path, display name, category `.terminal` / `.editor`, launch arguments template for directory vs. file+line).
6. **`ThemeTokens` & `RowDensity`**: Semantic dark/light tokens matching Section 5.4 and density presets (`compact = 24pt`, `comfortable = 28pt`, `relaxed = 34pt`), enforcing `0ms` keyboard transitions and `tabular-nums` column alignment.
