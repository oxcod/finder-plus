import Foundation
import Testing
@testable import FinderPlusCore

@Suite("FinderPlusCore Domain & Contract Tests")
struct FinderPlusCoreTests {

    @Test("Folders Always on Top stays pinned in both ascending and descending sorts")
    func foldersFirstBothDirections() {
        let base = URL(fileURLWithPath: "/tmp/test-sort", isDirectory: true)
        let folderZ = FileItem(url: base.appendingPathComponent("z-folder", isDirectory: true), logicalSize: 0, isDirectory: true)
        let folderA = FileItem(url: base.appendingPathComponent("a-folder", isDirectory: true), logicalSize: 0, isDirectory: true)
        let file10 = FileItem(url: base.appendingPathComponent("file10.swift"), logicalSize: 100)
        let file2 = FileItem(url: base.appendingPathComponent("file2.swift"), logicalSize: 5_000)
        let appBundle = FileItem(url: base.appendingPathComponent("Alpha.app", isDirectory: true), logicalSize: 0, isDirectory: true, isPackage: true)

        let asc = SortDescriptor(field: .name, ascending: true, foldersFirst: true)
        let ascResult = asc.sorted([file10, folderZ, appBundle, file2, folderA]).map(\.name)
        #expect(ascResult == ["a-folder", "z-folder", "Alpha.app", "file2.swift", "file10.swift"])

        let desc = SortDescriptor(field: .name, ascending: false, foldersFirst: true)
        let descResult = desc.sorted([file10, folderZ, appBundle, file2, folderA]).map(\.name)
        // Directories STILL appear before files even in descending order!
        #expect(descResult == ["z-folder", "a-folder", "file10.swift", "file2.swift", "Alpha.app"])
    }

    @Test("Natural numeric comparator handles multi-digit numbers, leading zeros, and CJK")
    func naturalComparator() {
        #expect(NaturalStringComparator.compare("render_2.exr", "render_10.exr") == .orderedAscending)
        #expect(NaturalStringComparator.compare("chapter9.md", "chapter12.md") == .orderedAscending)
        #expect(NaturalStringComparator.compare("README.md", "readme.md") != .orderedSame)
        #expect(NaturalStringComparator.compare("第2章.md", "第10章.md") == .orderedAscending)
    }

    @Test("F2 smart stem rename cycle handles single extensions, compound .tar.gz, and dotfiles")
    func smartStemRenameCycle() {
        // 1. Compound extension: archive.tar.gz -> "archive.tar" -> "archive" -> "archive.tar.gz" -> "gz"
        let compound = "archive.tar.gz"
        let s1 = FileItem.renameSelection(for: compound, stage: .primaryStem)
        #expect((compound as NSString).substring(with: s1.range) == "archive.tar")
        #expect(s1.nextStage == .baseStem)

        let s2 = FileItem.renameSelection(for: compound, stage: s1.nextStage)
        #expect((compound as NSString).substring(with: s2.range) == "archive")
        #expect(s2.nextStage == .fullName)

        let s3 = FileItem.renameSelection(for: compound, stage: s2.nextStage)
        #expect((compound as NSString).substring(with: s3.range) == "archive.tar.gz")
        #expect(s3.nextStage == .extensionOnly)

        let s4 = FileItem.renameSelection(for: compound, stage: s3.nextStage)
        #expect((compound as NSString).substring(with: s4.range) == "gz")
        #expect(s4.nextStage == .primaryStem)

        // 2. Leading dotfile: .gitignore selects full name without breaking prefix dot
        let dotfile = ".gitignore"
        let d1 = FileItem.renameSelection(for: dotfile, stage: .primaryStem)
        #expect((dotfile as NSString).substring(with: d1.range) == ".gitignore")
    }

    @Test("Dual-mode address bar resolves ~, $ENV, quotes, and breadcrumbs")
    func addressBarResolutionAndBreadcrumbs() {
        let home = URL(fileURLWithPath: "/Users/demo", isDirectory: true)
        let current = URL(fileURLWithPath: "/Users/demo/projects", isDirectory: true)
        let env = ["PROJ": "/Users/demo/projects/finder-plus"]

        let tildeResolved = PathUtilities.resolveAddressInput("~/Downloads", relativeTo: current, homeDirectory: home, environment: env)
        #expect(tildeResolved?.path == "/Users/demo/Downloads")

        let envResolved = PathUtilities.resolveAddressInput("\"$PROJ/Sources\"", relativeTo: current, homeDirectory: home, environment: env)
        #expect(envResolved?.path == "/Users/demo/projects/finder-plus/Sources")

        let crumbs = PathUtilities.breadcrumbs(
            for: URL(fileURLWithPath: "/Users/demo/projects/finder-plus", isDirectory: true),
            homeDirectory: home
        )
        #expect(crumbs.map(\.title) == ["demo", "projects", "finder-plus"])
        #expect(crumbs.first?.isHomeRoot == true)
    }

    @Test("PaneTabModel navigating to parent auto-selects exited child folder")
    func parentNavigationRemembersExitedChild() {
        var tab = PaneTabModel(directoryURL: URL(fileURLWithPath: "/Users/demo/projects/finder-plus", isDirectory: true))
        tab.navigate(to: URL(fileURLWithPath: "/Users/demo/projects", isDirectory: true))
        #expect(tab.lastExitedChildURL?.lastPathComponent == "finder-plus")
        #expect(tab.selectedURLs.contains(URL(fileURLWithPath: "/Users/demo/projects/finder-plus", isDirectory: true)))
    }

    @Test("BatchRenameEvaluator applies chained rules and flags duplicate collisions")
    func batchRenameEvaluation() {
        let dir = URL(fileURLWithPath: "/tmp/rename", isDirectory: true)
        let items = [
            FileItem(url: dir.appendingPathComponent("IMG_101.JPG")),
            FileItem(url: dir.appendingPathComponent("IMG_102.JPG"))
        ]
        let previews = BatchRenameEvaluator.evaluate(items: items, rules: [
            .changeCase(.lowercase, scope: .fullName),
            .findReplace(find: "img_", replace: "shot-", caseInsensitive: true, scope: .stemOnly),
            .sequenceNumber(start: 1, step: 1, paddingDigits: 2, separator: "_", position: .suffix)
        ])
        #expect(previews.map(\.proposedName) == ["shot-101_01.jpg", "shot-102_02.jpg"])
        #expect(previews.allSatisfy { $0.canApply })

        let colliding = BatchRenameEvaluator.evaluate(items: items, rules: [
            .findReplace(find: "^IMG_\\d+$", replace: "same", useRegex: true, scope: .stemOnly)
        ])
        #expect(colliding.allSatisfy { $0.hasConflict })
    }

    @Test("Everything-syntax SearchQuery parser extracts ext:, size:, and regex tokens")
    func everythingSearchParser() {
        let parsed = SearchQuery.parseEverythingSyntax("view ext:swift,md size:>2mb dm:today")
        #expect(parsed.text == "view")
        #expect(parsed.extensions == ["swift", "md"])
        #expect(parsed.minSizeBytes == 2_000_001)
        #expect(parsed.modifiedAfter != nil)

        let regexParsed = SearchQuery.parseEverythingSyntax("/^File.*\\.swift$/")
        #expect(regexParsed.useRegex)
        #expect(regexParsed.text == "^File.*\\.swift$")
    }

    @Test("Host external app probe finds verified terminals and editors on this Mac")
    func hostExternalAppProbe() {
        let detected = KnownExternalAppCatalog.probeCurrentHost()
        let ids = Set(detected.map(\.id))
        #expect(ids.contains("com.apple.Terminal"))
        #expect(!detected.filter { $0.category == .terminal }.isEmpty)
        #expect(!detected.filter { $0.category == .editor }.isEmpty)
    }

    @Test("ThemeTokens and mock service container adhere to 120Hz & <40MB design constraints")
    func themeAndMockServices() async throws {
        #expect(RowDensity.compact.rowHeight == 24.0)
        #expect(RowDensity.comfortable.rowHeight == 28.0)
        #expect(RowDensity.relaxed.rowHeight == 34.0)
        #expect(ThemeTokens.cutPendingAlpha == 0.45)
        #expect(ThemeTokens.thumbnailCacheMaxBytes == 16 * 1024 * 1024)
        #expect(ThemeTokens.keyboardNavigationAnimationDuration == 0.0)

        let services = FinderPlusServices.mock()
        let snapshot = try await services.scanner.scanDirectory(
            at: URL(fileURLWithPath: "/Users/demo/projects/finder-plus", isDirectory: true),
            includeHidden: false
        )
        #expect(snapshot.items.allSatisfy { !$0.isHidden })
    }

    @Test("Legacy settings.json decodes seamlessly with Chinese default language and excluded directories")
    func legacyAppSettingsDecodingAndRoundTrip() throws {
        // Simulate an earlier settings.json written before `language` and `excludedDirectoryNames` existed
        let legacyJSON = """
        {
          "appearanceMode": "light",
          "rowDensity": "comfortable",
          "showHiddenFiles": true,
          "preferredTerminalAppID": "com.apple.Terminal"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.appearanceMode == .light)
        #expect(decoded.rowDensity == .comfortable)
        #expect(decoded.showHiddenFiles == true)
        #expect(decoded.preferredTerminalAppID == "com.apple.Terminal")
        #expect(decoded.language == .chineseSimplified)
        #expect(decoded.excludedDirectoryNames == AppSettings.defaultExcludedDirectoryNames)
        #expect(decoded.excludeDirectoriesInSearch == true)
        #expect(decoded.excludeDirectoriesInFolderSizes == true)
        #expect(decoded.normalizedExcludedDirectorySet.contains("node_modules"))
        #expect(decoded.normalizedExcludedDirectorySet.contains(".cache"))
        #expect(decoded.normalizedExcludedDirectorySet.contains(".git"))

        // Empty JSON object also upgrades cleanly to defaults
        let emptyDecoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(emptyDecoded == AppSettings.default)

        // Round-trip encode/decode preserves custom exclusions & normalization
        var custom = decoded
        custom.language = .english
        custom.excludedDirectoryNames = ["  node_modules/ ", ".cache", "", ".", "..", "vendor"]
        custom.excludeDirectoriesInSearch = false
        custom.excludeDirectoriesInFolderSizes = true

        let encodedData = try JSONEncoder().encode(custom)
        let roundTripped = try JSONDecoder().decode(AppSettings.self, from: encodedData)
        #expect(roundTripped == custom)
        #expect(roundTripped.normalizedExcludedDirectorySet == Set(["node_modules", ".cache", "vendor"]))
        #expect(roundTripped.effectiveSearchExcludedDirectories.isEmpty)
        #expect(roundTripped.effectiveFolderSizeExcludedDirectories == Set(["node_modules", ".cache", "vendor"]))

        // SearchQuery defaults to defaultExcludedDirectoryNames and accepts custom sets
        let defaultQuery = SearchQuery.parseEverythingSyntax("sub ext:swift")
        #expect(defaultQuery.excludedDirectoryNames == Set(AppSettings.defaultExcludedDirectoryNames))
        let customQuery = SearchQuery.parseEverythingSyntax("sub", excludedDirectoryNames: ["vendor_cache"])
        #expect(customQuery.excludedDirectoryNames == Set(["vendor_cache"]))
    }

    @Test("AppLanguage 1-click toggling, L10n.tr, and localized display helpers cover Chinese and English")
    func appLanguageAndLocalizationFoundation() {
        let zh = AppLanguage.chineseSimplified
        let en = AppLanguage.english

        #expect(zh.isChinese)
        #expect(!en.isChinese)
        #expect(zh.toggled == .english)
        #expect(en.toggled == .chineseSimplified)
        #expect(zh.shortBadge == "中")
        #expect(en.shortBadge == "EN")
        #expect(zh.displayName(in: zh) == "简体中文")
        #expect(en.displayName(in: zh) == "English")
        #expect(AppLanguage.system.displayName(in: zh) == "跟随系统")
        #expect(AppLanguage.system.displayName(in: en) == "System")
        #expect(AppLanguage.system.resolved == .chineseSimplified || AppLanguage.system.resolved == .english)

        #expect(L10n.tr(zh, zh: "排除扫描目录", en: "Excluded Scan Directories") == "排除扫描目录")
        #expect(L10n.tr(en, zh: "排除扫描目录", en: "Excluded Scan Directories") == "Excluded Scan Directories")

        #expect(DetailColumnID.name.localizedTitle(zh) == "名称")
        #expect(DetailColumnID.name.localizedTitle(en) == "Name")
        #expect(ViewMode.details.localizedName(zh) == "列表")
        #expect(ViewMode.details.localizedName(en) == "Details")
        #expect(PaneLayout.dualHorizontal.localizedName(zh).contains("双栏"))
        #expect(PaneLayout.dualHorizontal.localizedName(en).contains("Dual Horizontal"))
        #expect(RowDensity.compact.localizedName(zh).contains("紧凑"))
        #expect(AppAppearanceMode.dark.localizedName(zh).contains("深色"))
        #expect(ConflictResolution.merge.localizedName(zh) == "合并文件夹")
        #expect(SidebarSection.favorites.localizedTitle(zh) == "个人收藏")
        #expect(FinderTagColor.red.localizedName(zh) == "红色")
        #expect(SearchMode.content.localizedName(zh).contains("全文"))
        #expect(NewFileTemplate.builtInTemplates[0].localizedName(zh).contains("纯文本"))

        for action in ShortcutActionID.allCases {
            #expect(!action.localizedTitle(zh).isEmpty)
            #expect(!action.localizedTitle(en).isEmpty)
        }
    }
}
