import Foundation

// MARK: - AppLanguage & Zero-Overhead Bilingual Localization Foundation

public enum AppLanguage: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case chineseSimplified = "zh-Hans"
    case english = "en"
    case system = "system"

    public var id: String { rawValue }

    /// Resolves `.system` against `Locale.preferredLanguages.first` (`"zh*"` -> `.chineseSimplified`, else `.english`).
    public var resolved: AppLanguage {
        switch self {
        case .chineseSimplified, .english:
            return self
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
            return preferred.hasPrefix("zh") ? .chineseSimplified : .english
        }
    }

    public var isChinese: Bool {
        resolved == .chineseSimplified
    }

    /// 1-click toggle between `简体中文` and `English`.
    public var toggled: AppLanguage {
        isChinese ? .english : .chineseSimplified
    }

    /// Compact toolbar / status-bar pill badge (`"中"` or `"EN"`).
    public var shortBadge: String {
        isChinese ? "中" : "EN"
    }

    public var displayName: String {
        displayName(in: self)
    }

    public func displayName(in lang: AppLanguage) -> String {
        switch self {
        case .chineseSimplified:
            return "简体中文"
        case .english:
            return "English"
        case .system:
            return lang.isChinese ? "跟随系统" : "System"
        }
    }
}

public enum L10n {
    @inline(__always)
    public static func tr(_ lang: AppLanguage, zh: String, en: String) -> String {
        lang.isChinese ? zh : en
    }

    @inline(__always)
    public static func tr(_ settings: AppSettings, zh: String, en: String) -> String {
        settings.language.isChinese ? zh : en
    }
}

// MARK: - Localized Display Helpers on Core Domain Enums & Models

extension DetailColumnID {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .name: L10n.tr(lang, zh: "名称", en: "Name")
        case .size: L10n.tr(lang, zh: "大小", en: "Size")
        case .dateModified: L10n.tr(lang, zh: "修改时间", en: "Modified")
        case .dateCreated: L10n.tr(lang, zh: "创建时间", en: "Created")
        case .kind: L10n.tr(lang, zh: "种类", en: "Kind")
        case .permissions: L10n.tr(lang, zh: "权限", en: "Permissions")
        case .gitStatus: "Git"
        case .tags: L10n.tr(lang, zh: "标签", en: "Tags")
        }
    }
}

extension SortField {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .name: L10n.tr(lang, zh: "名称", en: "Name")
        case .size: L10n.tr(lang, zh: "大小", en: "Size")
        case .dateModified: L10n.tr(lang, zh: "修改时间", en: "Date Modified")
        case .dateCreated: L10n.tr(lang, zh: "创建时间", en: "Date Created")
        case .kind: L10n.tr(lang, zh: "种类", en: "Kind")
        case .extension: L10n.tr(lang, zh: "扩展名", en: "Extension")
        case .tags: L10n.tr(lang, zh: "标签", en: "Tags")
        case .gitStatus: "Git"
        }
    }
}

extension ViewMode {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .details: L10n.tr(lang, zh: "列表", en: "Details")
        case .grid: L10n.tr(lang, zh: "图标", en: "Grid")
        case .columns: L10n.tr(lang, zh: "分栏", en: "Columns")
        }
    }
}

extension PaneLayout {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .single: L10n.tr(lang, zh: "单栏视图", en: "Single Pane")
        case .dualHorizontal: L10n.tr(lang, zh: "左右双栏 (左 | 右)", en: "Dual Horizontal (Left | Right)")
        case .dualVertical: L10n.tr(lang, zh: "上下双栏 (上 / 下)", en: "Dual Vertical (Top / Bottom)")
        case .quad: L10n.tr(lang, zh: "四宫格 (2×2)", en: "Quad Grid (2×2)")
        }
    }
}

extension PaneSlot {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        L10n.tr(lang, zh: "窗格 \(rawValue + 1)", en: "Pane \(rawValue + 1)")
    }
}

extension RowDensity {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .compact: L10n.tr(lang, zh: "紧凑 (24pt)", en: "Compact (24pt)")
        case .comfortable: L10n.tr(lang, zh: "适中 (28pt)", en: "Comfortable (28pt)")
        case .relaxed: L10n.tr(lang, zh: "宽松 (34pt)", en: "Relaxed (34pt)")
        }
    }
}

extension AppAppearanceMode {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .system: L10n.tr(lang, zh: "跟随系统", en: "System")
        case .dark: L10n.tr(lang, zh: "深色 (黑曜石)", en: "Dark (Obsidian)")
        case .light: L10n.tr(lang, zh: "浅色 (工作室)", en: "Light (Studio)")
        }
    }
}

extension ConflictResolution {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .merge: L10n.tr(lang, zh: "合并文件夹", en: "Merge Folders")
        case .replace: L10n.tr(lang, zh: "替换", en: "Replace")
        case .keepBoth: L10n.tr(lang, zh: "保留两者", en: "Keep Both")
        case .skip: L10n.tr(lang, zh: "跳过", en: "Skip")
        }
    }

    public func localizedTitle(_ lang: AppLanguage) -> String {
        localizedName(lang)
    }
}

extension SidebarSection {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        switch self {
        case .favorites: L10n.tr(lang, zh: "个人收藏", en: "Favorites")
        case .volumes: L10n.tr(lang, zh: "磁盘与宗卷", en: "Volumes")
        case .iCloud: L10n.tr(lang, zh: "云盘", en: "Cloud")
        case .tags: L10n.tr(lang, zh: "标签", en: "Tags")
        case .recent: L10n.tr(lang, zh: "最近使用", en: "Recent")
        }
    }
}

extension SidebarItem {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        guard lang.isChinese else { return title }
        switch id {
        case "fav:home": return "个人主目录"
        case "fav:desktop": return "桌面"
        case "fav:downloads": return "下载"
        case "fav:documents": return "文稿"
        case "fav:applications": return "应用程序"
        default:
            if section == .tags, let color = tagFilter?.color, color != .none,
               title.caseInsensitiveCompare(color.displayName) == .orderedSame {
                return color.localizedName(lang)
            }
            return title
        }
    }
}

extension FinderTagColor {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .none: L10n.tr(lang, zh: "无", en: "None")
        case .gray: L10n.tr(lang, zh: "灰色", en: "Gray")
        case .green: L10n.tr(lang, zh: "绿色", en: "Green")
        case .purple: L10n.tr(lang, zh: "紫色", en: "Purple")
        case .blue: L10n.tr(lang, zh: "蓝色", en: "Blue")
        case .yellow: L10n.tr(lang, zh: "黄色", en: "Yellow")
        case .red: L10n.tr(lang, zh: "红色", en: "Red")
        case .orange: L10n.tr(lang, zh: "橙色", en: "Orange")
        }
    }
}

extension SearchMode {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .filename: L10n.tr(lang, zh: "文件名", en: "Filename")
        case .content: L10n.tr(lang, zh: "全文内容 (ripgrep)", en: "Content (ripgrep)")
        case .spotlight: L10n.tr(lang, zh: "聚焦 (Spotlight)", en: "Spotlight")
        }
    }
}

extension NewFileTemplate {
    public func localizedName(_ lang: AppLanguage) -> String {
        guard lang.isChinese else { return displayName }
        switch id {
        case "txt": return "纯文本 (.txt)"
        case "md": return "Markdown 文档 (.md)"
        case "swift": return "Swift 源码 (.swift)"
        case "json": return "JSON 文件 (.json)"
        case "yaml": return "YAML 配置 (.yaml)"
        case "py": return "Python 脚本 (.py)"
        case "sh": return "Shell 脚本 (.sh, +x)"
        case "ts": return "TypeScript (.ts)"
        case "rs": return "Rust 源码 (.rs)"
        case "html": return "HTML5 网页 (.html)"
        case "empty": return "空文件 (无扩展名)"
        default: return displayName
        }
    }
}

extension ArchiveFormat {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .zip: L10n.tr(lang, zh: "ZIP 压缩包 (.zip)", en: "ZIP Archive (.zip)")
        case .tarGz: L10n.tr(lang, zh: "Gzip Tar 归档 (.tar.gz)", en: "Gzipped Tarball (.tar.gz)")
        case .tarXz: L10n.tr(lang, zh: "XZ Tar 归档 (.tar.xz)", en: "XZ Tarball (.tar.xz)")
        case .tarZst: L10n.tr(lang, zh: "Zstandard Tar 归档 (.tar.zst)", en: "Zstandard Tarball (.tar.zst)")
        case .sevenZip: L10n.tr(lang, zh: "7-Zip 压缩包 (.7z)", en: "7-Zip Archive (.7z)")
        }
    }
}

extension FileItem {
    public func localizedKindDescription(_ lang: AppLanguage) -> String {
        if isPackage { return L10n.tr(lang, zh: "应用程序 / 包", en: "Application / Package") }
        if isDirectory { return L10n.tr(lang, zh: "文件夹", en: "Folder") }
        if isSymlink { return L10n.tr(lang, zh: "替身 / 符号链接", en: "Alias / Symlink") }
        if ext.isEmpty { return L10n.tr(lang, zh: "文稿", en: "Document") }
        return L10n.tr(lang, zh: "\(ext.uppercased()) 文件", en: "\(ext.uppercased()) File")
    }
}

extension FileOperationKind {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .copy: L10n.tr(lang, zh: "复制", en: "Copy")
        case .move: L10n.tr(lang, zh: "移动", en: "Move")
        case .cutPaste: L10n.tr(lang, zh: "剪切并粘贴", en: "Cut & Paste")
        case .rename: L10n.tr(lang, zh: "重命名", en: "Rename")
        case .batchRename: L10n.tr(lang, zh: "批量重命名", en: "Batch Rename")
        case .createFolder: L10n.tr(lang, zh: "新建文件夹", en: "Create Folder")
        case .createFile: L10n.tr(lang, zh: "新建文件", en: "Create File")
        case .duplicate: L10n.tr(lang, zh: "创建副本", en: "Duplicate")
        case .trash: L10n.tr(lang, zh: "移到废纸篓", en: "Move to Trash")
        case .permanentDelete: L10n.tr(lang, zh: "永久删除", en: "Permanent Delete")
        case .createSymlink: L10n.tr(lang, zh: "创建符号链接", en: "Create Symlink")
        case .setTags: L10n.tr(lang, zh: "设置标签", en: "Set Tags")
        case .setPermissions: L10n.tr(lang, zh: "修改权限", en: "Set Permissions")
        case .extractArchive: L10n.tr(lang, zh: "解压归档", en: "Extract Archive")
        case .createArchive: L10n.tr(lang, zh: "创建压缩包", en: "Create Archive")
        }
    }
}

extension RenameTargetScope {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .stemOnly: L10n.tr(lang, zh: "仅主文件名", en: "Stem")
        case .fullName: L10n.tr(lang, zh: "完整文件名", en: "Full Name")
        case .extensionOnly: L10n.tr(lang, zh: "仅扩展名", en: "Extension")
        }
    }
}

extension CaseTransform {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .lowercase: L10n.tr(lang, zh: "全部小写 (lowercase)", en: "lowercase")
        case .uppercase: L10n.tr(lang, zh: "全部大写 (UPPERCASE)", en: "UPPERCASE")
        case .titleCase: L10n.tr(lang, zh: "首字母大写 (Title Case)", en: "Title Case")
        case .snakeCase: "snake_case"
        case .kebabCase: "kebab-case"
        }
    }
}

extension SequencePosition {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .prefix: L10n.tr(lang, zh: "前缀", en: "Prefix")
        case .suffix: L10n.tr(lang, zh: "后缀", en: "Suffix")
        case .replaceStem: L10n.tr(lang, zh: "替换主名", en: "Replace")
        }
    }
}

extension DateStampSource {
    public func localizedName(_ lang: AppLanguage) -> String {
        switch self {
        case .modificationDate: L10n.tr(lang, zh: "修改日期", en: "Modified Date")
        case .creationDate: L10n.tr(lang, zh: "创建日期", en: "Created Date")
        case .currentDate: L10n.tr(lang, zh: "当前日期", en: "Current Date")
        }
    }
}

extension ShortcutActionID {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        if !lang.isChinese {
            return KeyboardShortcuts.spec(for: self)?.title ?? rawValue
        }
        switch self {
        case .openOrEnter: return "打开文件 / 进入文件夹"
        case .goToParentDirectory: return "返回上一级目录"
        case .navigateBack: return "后退"
        case .navigateForward: return "前进"
        case .editAddressBar: return "编辑路径地址栏"
        case .jumpHome: return "前往个人主目录 (~)"
        case .jumpDesktop: return "前往桌面"
        case .jumpDownloads: return "前往下载"
        case .jumpApplications: return "前往应用程序"
        case .jumpRootVolumes: return "前往电脑 / 宗卷"
        case .focusInlineFilter: return "当前目录快速筛选"
        case .fullSearch: return "全局磁盘与内容搜索"
        case .inlineRename: return "重命名 (智能主名循环)"
        case .batchRename: return "批量重命名…"
        case .copyItems: return "复制"
        case .cutItems: return "剪切 (非破坏性移动)"
        case .pasteItems: return "粘贴"
        case .moveCopiedItemsHere: return "将所复制项目移动到此处"
        case .duplicateItems: return "创建副本"
        case .newFolder: return "新建文件夹"
        case .newFileFromTemplate: return "从模板新建文件…"
        case .moveToTrash: return "移到废纸篓"
        case .permanentDelete: return "永久删除…"
        case .undoOperation: return "撤销上一步文件操作"
        case .toggleOperationHistory: return "文件操作足迹历史"
        case .quickLookPreview: return "空格快速预览 (Quick Look)"
        case .showFileInfo: return "显示简介与校验和"
        case .toggleInspectorPane: return "切换右侧检查器面板"
        case .switchActivePane: return "切换到下一个窗格"
        case .layoutSingle: return "单栏视图布局"
        case .layoutDualHorizontal: return "左右双栏布局 (左 | 右)"
        case .layoutDualVertical: return "上下双栏布局 (上 / 下)"
        case .layoutQuad: return "四宫格布局 (2×2)"
        case .newTab: return "新建标签页"
        case .closeTab: return "关闭标签页"
        case .nextTab: return "下一个标签页"
        case .toggleStashShelf: return "切换暂存架 (Stash Shelf)"
        case .stageSelectionToShelf: return "将所选项目加入暂存架"
        case .openInTerminal: return "在终端中打开当前目录"
        case .openInEditor: return "在代码编辑器中打开"
        case .copyFullPOSIXPath: return "复制完整 POSIX 路径"
        case .viewModeDetails: return "列表视图"
        case .viewModeGrid: return "图标网格视图"
        case .viewModeColumns: return "分栏视图"
        case .toggleHiddenFiles: return "显示 / 隐藏点文件"
        case .calculateAllFolderSizes: return "计算当前所有文件夹大小"
        case .openCommandPalette: return "命令面板与快速跳转"
        case .globalSummon: return "全局唤起 FinderPlus"
        }
    }
}

extension KeyboardShortcutSpec {
    public func localizedTitle(_ lang: AppLanguage) -> String {
        lang.isChinese ? action.localizedTitle(lang) : title
    }

    public func localizedCategory(_ lang: AppLanguage) -> String {
        guard lang.isChinese else { return category }
        switch category {
        case "Navigation": return "导航"
        case "File Operations": return "文件操作"
        case "Clipboard": return "剪贴板"
        case "View & Preview": return "视图与预览"
        case "Workspace": return "工作区"
        case "Tabs": return "标签页"
        case "Developer": return "开发者工具"
        case "System": return "系统"
        default: return category
        }
    }
}
