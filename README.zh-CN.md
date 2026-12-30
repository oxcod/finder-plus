<div align="center">

# FinderPlus (`fp`)

**120Hz ProMotion 原生 macOS 文件管理器 & 系统访达完全替代方案**

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://swift.org/)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-6E78FF)](#实测性能表现)
[![GitHub Release](https://img.shields.io/github/v/release/oxcod/finder-plus?color=3B82F6)](https://github.com/oxcod/finder-plus/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-22C55E.svg)](LICENSE)

[English](README.md) | **简体中文**

</div>

<p align="center">
  <img src="docs/screenshots/hero-dual-pane-dark.png" alt="FinderPlus 深色双栏工作区" width="100%" />
  <br />
  <sub><em>深色双栏工作区 — 0ms 瞬切分栏、行内文件夹体积占比条、排除目录零 I/O「已跳过 / Skipped」徽标、Git 分支状态与 ~57 MB 极低内存占用。</em></sub>
</p>

FinderPlus 是一款专为 macOS（Apple Silicon `arm64`，`macOS 15+`）打造的高性能、**零 `.DS_Store`** 多栏原生文件管理器，采用 **Swift 6**（`AppKit` + `SwiftUI` 混合架构）编写。它融合了 Darwin `getattrlistbulk` 内核级扫描吞吐、Windows 11 资源管理器 / Directory Opus 13 的顺手键位与合并优先（Merge-First）操作逻辑、QSpace / ForkLift 风格的多栏与中转架工作流、类 Everything 极速直盘搜索，以及 **100% 不触碰 SIP、单命令可逆**的系统访达（Apple Finder）替换能力。

---

## 界面与功能演示

### 零重启中英双语切换、浅色主题与侧边快速预览面板

点击工具栏 **`中 / EN`** 胶囊即可在 **简体中文 / English / 跟随系统** 之间 `0ms` 实时切换，无需重启应用；同步支持浅色、深色与跟随 macOS 系统外观动态切换。右侧停靠式 **快速预览检查器（`⌥⌘I`）** 提供实时文件预览、完整元数据、访达标签、POSIX 权限及流式 SHA-256 校验和计算。

![FinderPlus 浅色中文界面与预览面板](docs/screenshots/workspace-light-zh.png)

### 横向分栏视图（Miller Columns `⌘3`）

纯 AppKit 构建的横向分栏浏览器，支持流畅的多级目录跳转、文件夹始终置顶、体积徽标以及自带的文件预览与详情栏。

![FinderPlus 分栏视图](docs/screenshots/miller-columns-dark.png)

### 极速直盘搜索（`⌘F`）与 `0ms` 命令面板（`⌘K`）

Phase-0 浅层优先 `getattrlistbulk` 扫描结合后台流式 `fd` / `ripgrep` / Spotlight 检索，支持 `ext:`、`size:`、`dm:`、`/正则/` 类 Everything 语法、多范围过滤（当前目录 / 主目录 / 全部宗卷）及单次查询可切换的 **`跳过排除目录 (24)`** 开关。

![FinderPlus 直盘文件搜索](docs/screenshots/search-palette-dark.png)

### 排除扫描目录与 SIP 安全系统访达替换设置（`⌘,`）

可独立控制搜索与文件夹体积计算是否跳过排除目录，支持逗号批量添加与一键恢复默认 24 项预设；并内置一键启用 / 回滚系统访达替换入口。所有配置与视图状态严格保存于 `~/Library/Application Support/FinderPlus/`，绝不污染磁盘生成 `.DS_Store`。

![FinderPlus 排除扫描目录设置面板](docs/screenshots/settings-excluded-zh.png)

---

## 核心特性

- **120Hz 虚拟化原生浏览器视图（`FinderPlusBrowserUI`）**：
  - 纯 AppKit `NSTableView`（**详细信息视图**，支持 `24pt` 紧凑 / `28pt` 舒适 / `34pt` 宽松行高）、`NSCollectionView`（**网格图标视图**）与横向 **分栏视图（Miller Columns）**。
  - 严格限额 **16 MB 字节级 LRU 缩略图缓存**（后台线程 `QLThumbnailGenerator` + 零 I/O 的 UTType 零层图标缓存）。
  - **行内占比体积条 + 挂载点边界隔离**：异步递归 `getattrlistbulk` 文件夹体积计算自动跳过排除目录，并通过 `getfsstat` 严格隔离跨宗卷挂载点边界（防止穿透 `/System/Volumes/Data`、`/Volumes/*` 等）。
  - **文件夹始终置顶**：无论升序还是降序，文件夹始终位于文件上方；内置 UTF-8 自然数字排序（`file2` < `file10`）。
  - **零重启中英双语 & 系统外观实时跟随**：工具栏一键 `中 / EN` 切换与 macOS 深浅色自动跟随，即时刷新所有表格列头、右键菜单、弹窗与系统菜单栏。
- **符合直觉的 Windows / Directory Opus 键盘与文件操作体验（`FinderPlusChrome` & `FinderPlusOps`）**：
  - **双模面包屑 / 原始路径地址栏**：默认展示可点击面包屑胶囊与 `›` 同级子目录菜单；按 `⌘L` 或点击地址栏空白处 `0ms` 切换为可编辑路径输入框，支持 `~`、`$ENV`、Windows 反斜杠与 `Tab` 自动补全。
  - **真正的 `⌘X` 剪切与 `⌘V` 粘贴**：按下 `⌘X` 仅将文件原地半透明置灰（`45%` 透明度），不提前修改磁盘，按 `Esc` 无痕取消；通过进程内剪贴板变更计数校验，避免外部剪贴板误触发移动。
  - **合并优先（Merge-First）传输 & 身份校验操作撤销（`⌘Z` / `⌘Y`）**：同名文件夹冲突默认执行递归**合并**（不会整目录覆盖抹掉未冲突文件）。所有新建、重命名、批量重命名、复制、创建副本、移动、替换覆盖（旧文件自动备份至 `UndoBackups/`）及移到废纸篓均记录 `(dev, inode, size, mtime)` 身份校验与无竞态 `rmdir()` 清理，确保撤销安全不误删用户新增或修改过的文件。
  - **反直觉痛点全消除**：`Return` 始终打开文件或进入文件夹（**绝不误触发重命名**）；`F2` / `⌘Return` 触发行内重命名并在「主文件名 → 复合扩展名前（如 `.tar.gz`）→ 完整文件名 → 扩展名」之间四段循环选区；`Backspace` / `⌘↑` 返回上一级并自动选中刚刚退出的子目录。
- **多栏工作区与开发者效率工具**：
  - **`0ms` 多栏布局与标签页**：单栏 / 左右双栏 / 上下双栏 / 四宫格，每栏独立多标签页（`⌘T` / `⌘W` / `⌃Tab`），`Tab` 秒切焦点窗格，支持双栏**同步浏览**。
  - **浅层优先 `⌘F` 极速搜索 & `0ms` `⌘K` 命令面板**：优先展示浅层目录与前缀匹配结果，毫秒级响应。
  - **多规则实时对比批量重命名（`⇧⌘R`）**、**文件中转架（Stash Shelf `⇧⌘S`）**、**模板新建文件（`⌥⌘N`）**、**压缩包免解压预览 / 防炸弹解压 / 零 `.DS_Store` 打包**（支持 `.zip`、`.tar.gz`、`.tar.xz`、`.tar.zst`、`.tar`、`.7z`、`.rar`）、**流式校验和**（SHA-256 / SHA-512 / SHA-1 / MD5 / CRC32）、**行内 Git 状态徽标**（强制 `-c core.fsmonitor=false` 防仓库 RCE），以及 **一键在终端/编辑器打开**（支持 `Ghostty`、`Kaku`、`Terminal`、`Antigravity`、`Zed`、`VS Code`、`Trae`、`Cursor`、`Neovim` 及 JetBrains 全家桶）。
- **严格零 `.DS_Store` 承诺**：
  - FinderPlus 绝不在磁盘任何位置创建或修改 `.DS_Store`。所有设置、已保存工作区、中转架、撤销日志与目录视图配置均统一存于 `~/Library/Application Support/FinderPlus/`。

---

## 架构与模块划分

```text
FinderPlusCore       核心领域模型、12 个 Sendable 服务协议、视觉 Design Tokens 与 48 组快捷键定义
├── FinderPlusEngine Darwin getattrlistbulk 扫描器、异步目录体积计算、FSEvents 监听、混合搜索引擎、Git 与宗卷管理
├── FinderPlusOps    合并优先文件操作、Footprints 撤销日志、批量重命名、归档服务、外部应用启动、中转架与系统集成
└── FinderPlusBrowserUI  120Hz NSTableView / NSCollectionView / 分栏视图、16MB LRU 缩略图、拖放、右键菜单与 QuickLook
    └── FinderPlusChrome 统一 38pt 顶栏、多栏分屏容器、双模地址栏、侧边栏、中转架、命令/搜索面板与功能弹窗
        └── FinderPlus   (@main FinderPlusApp) 确定性主窗口、AppleEvents ('misc'/'mvis', 'aevt'/'odoc')、全局热键与 fp CLI
```

### 实测性能表现

测试环境：Apple M2 Max（`arm64`，Release 构建）：

| 指标 | 实测结果 |
| :--- | :--- |
| **5,000 文件目录扫描（`getattrlistbulk` + `FileItem` 构建）** | **`~10.3 ms`** 中位数（`-c release`） |
| **多仓库工作区搜索（140+ 仓库，启用 24 项排除目录）** | **首批即命中顶层目标 `#1`（`~91 ms`）**，`0` 条 `node_modules` 噪音 |
| **空闲 CPU 占用** | **`0.0%`** |
| **物理内存占用（`TASK_VM_INFO` `phys_footprint`）** | **`~26 MB`** 冷启动 • **`~55–65 MB`** 活跃 120Hz 窗口（含缩略图与文件夹体积） |
| **Release 二进制体积（`Contents/MacOS/FinderPlus`）** | **`~10.3 MB`** 签名 `arm64` Mach-O + `993 KB` CoreGraphics `AppIcon.icns` |
| **产生的 `.DS_Store` 文件数** | **`0`** |

---

## 下载安装、编译与 `fp` CLI 使用

### 下载预编译安装包（推荐）

直接前往 [**GitHub Releases**](https://github.com/oxcod/finder-plus/releases/latest) 下载适用于 Apple Silicon（`arm64`，macOS 15+）的最新安装包：

- **`FinderPlus-1.0.0-arm64.dmg`** — 打开镜像后将 `FinderPlus.app` 拖入 `Applications` 即可。
- **`FinderPlus-1.0.0-arm64.zip`** — 免镜像独立压缩包。

> [!NOTE]
> 当前安装包使用本地 ad-hoc 签名（未经过付费 Apple Developer 公证）。首次打开请右键 `FinderPlus.app` → **打开**，或在终端执行：
> ```bash
> xattr -cr /Applications/FinderPlus.app
> ```

### 从源码编译 — 环境要求

- macOS 15.0+（推荐 Apple Silicon）
- Swift 6.0+ 工具链（Xcode 或 macOS Command Line Tools）
- 可选推荐（提升深度搜索与归档格式支持）：`fd`、`ripgrep`（`rg`）、`Keka`

### 编译与运行单元测试

```bash
swift build
swift test
swift build -c release
```

### 打包并安装 `/Applications/FinderPlus.app` 及 `fp` 命令行工具

```bash
./scripts/build-app-bundle.sh --install
```

脚本会自动编译 Release 二进制、使用 CoreGraphics 渲染原生 `AppIcon.icns` 图标、执行本地签名并安装至 `/Applications/FinderPlus.app`，同时注册 LaunchServices 类型并在 `~/.local/bin/fp` 与 `/opt/homebrew/bin/fp` 安装非阻塞 `fp` 启动器。

### `fp` 命令行参考

```bash
fp                                # 在 FinderPlus 中打开当前工作目录 ($PWD)
fp ~/Downloads                    # 打开指定文件夹
fp Package.swift                  # 打开父目录并自动选中/定位 Package.swift
fp -d . ./Sources                 # 以左右双栏模式同时打开两个目录
fp --search "FolderSize" .        # 启动并直接打开极速搜索 (⌘F)
fp --settings-excluded            # 启动并直接打开「排除扫描目录」设置页
fp --window-size 1440x900 .       # 指定初始窗口尺寸（默认 1280x800）
fp --activate-default             # 启用 FinderPlus 为 macOS 默认文件管理器
fp --restore-finder               # 一键原子回滚恢复 Apple Finder 为默认
fp --version                      # 查看版本信息
fp --help                         # 查看命令行帮助
```

---

## 系统访达替换与 3 种一键原子回滚方式

FinderPlus 完全在用户态替换系统访达（**100% SIP 安全**，绝不改动 `/System`）：

1. 设置全局 `-g NSFileViewer` 为 `com.finderplus.app`，让浏览器、IDE、下载列表及系统 `activateFileViewerSelecting` 中的「在访达中显示」直接通过 `'misc'/'mvis'` AppleEvents 唤起 FinderPlus。
2. 将 `com.finderplus.app` 注册为 LaunchServices 的 `public.folder` 处理程序（`'aevt'/'odoc'`）。
3. 首次启用前自动备份原始系统配置至 `~/Library/Application Support/FinderPlus/system-integration-backup.json`。
4. 提供无需辅助功能授权的 Carbon 全局呼出热键（**`⌥⌘Space`**）与顶部状态栏常驻图标。

### 启用默认访达替换

```bash
fp --activate-default
defaults read -g NSFileViewer   # -> com.finderplus.app
```

### 3 种随时原子回滚至 Apple Finder 的方式

1. **CLI 命令**：
   ```bash
   fp --restore-finder
   ```
2. **零依赖独立应急回滚脚本**（即使已卸载 `FinderPlus.app` 仍可直接运行）：
   ```bash
   ./scripts/restore-apple-finder.sh
   ```
3. **应用内按钮**：`设置与系统访达替换 (⌘,)` → **恢复 Apple Finder**（或状态栏图标 → **紧急恢复 Apple Finder**）。

---

## 核心快捷键一览

| 快捷键 | 功能说明 |
| :--- | :--- |
| `Return` / `⌘O` / `⌘↓` | 打开选中文件或进入文件夹（**绝不误触发重命名**） |
| `F2` / `⌘Return` | 行内重命名（支持四段式智能选区循环） |
| `Backspace` / `⌘↑` | 返回上一级目录并自动选中刚退出的子目录 |
| `⌘[` / `⌘]` | 标签页历史记录后退 / 前进 |
| `⌘L` / `⇧⌘G` | 地址栏切换为原始路径编辑（支持 `~`、`$ENV`、`Tab` 补全） |
| `⌥⌘C` | 复制选中项完整 POSIX 路径 |
| `⌘K` / `⌘F` | 打开 `0ms` 命令面板 / 极速直盘文件搜索 |
| `/` | 当前窗格即时行内子串过滤 |
| `Space` / `⌥⌘I` | 切换悬浮 Quick Look（`Space`）/ 右侧预览检查器面板（`⌥⌘I`） |
| `Tab` | 多栏布局下 `0ms` 切换活动焦点窗格 |
| `⌃⌘1` / `⌃⌘2` / `⌃⌘3` / `⌃⌘4` | 单栏 / 左右双栏 / 上下双栏 / 四宫格 2×2 布局 |
| `⌘1` / `⌘2` / `⌘3` | 详细信息（`NSTableView`）/ 网格图标 / 横向分栏视图 |
| `⌘T` / `⌘W` / `⌃Tab` | 新建标签页 / 关闭标签页 / 切换下一个标签页 |
| `⌘X` / `⌘C` / `⌘V` / `⌥⌘V` | 原地剪切（`45%` 置灰）/ 复制 / 合并粘贴 / 移动到此处 |
| `⌘Z` / `⌘Y` | 撤销上一次文件操作 / 打开操作足迹撤销历史 |
| `⇧⌘N` / `⌥⌘N` | 新建文件夹 / 从模板新建文件 |
| `⇧⌘R` | 多规则实时预览批量重命名 |
| `⇧⌘S` / `⇧⌘B` | 展开或收起中转架（Shelf）/ 将选中项暂存至中转架 |
| `⇧⌘M` / `⇧⌘E` | 在首选终端打开 / 在首选代码编辑器打开 |
| `⇧⌘.` / `⇧⌘J` | 显隐隐藏文件（`0ms`）/ 立即计算当前目录所有文件夹体积 |
| `⌘⌫` / `⌥⌘⌫` | 移到废纸篓 / 永久删除（带二次确认） |
| `⌥⌘Space` | 全局快捷键呼出或隐藏 FinderPlus |

---

## 更多文档

- [README.md](README.md) — English Documentation.
- [docs/RESEARCH.md](docs/RESEARCH.md) — 竞品体验调研、键位矩阵、视觉规范与 SIP 安全访达替换设计。
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Swift 6 模块架构、共享契约与本机工具集成清单。
- [docs/CODEX_REVIEW.md](docs/CODEX_REVIEW.md) — 完整系统并发与安全审计记录及验证修复清单。

---

## 开源协议

本项目基于 **MIT License** 开源，详见 [LICENSE](LICENSE)。
