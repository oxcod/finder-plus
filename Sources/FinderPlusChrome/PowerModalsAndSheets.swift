import SwiftUI
import AppKit
import FinderPlusCore

// MARK: - 1. Merge-First Conflict Resolution Sheet

public struct ConflictResolutionSheetView: View {
    let conflict: FileConflict
    @Bindable var viewModel: WorkspaceViewModel
    @ViewState private var applyToAll: Bool = false

    public init(conflict: FileConflict, viewModel: WorkspaceViewModel) {
        self.conflict = conflict
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language
        let isDestinationNewer: Bool = {
            guard let s = conflict.sourceModificationDate,
                  let d = conflict.destinationModificationDate else { return false }
            return d > s
        }()
        let isDestinationLarger = conflict.destinationSize > conflict.sourceSize

        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: conflict.isDirectoryConflict ? "folder.fill.badge.gearshape" : "exclamationmark.triangle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        conflict.isDirectoryConflict
                            ? L10n.tr(
                                lang,
                                zh: "发现同名冲突 — 文件夹已存在",
                                en: "Naming Conflict — Folder Already Exists"
                            )
                            : L10n.tr(
                                lang,
                                zh: "发现同名冲突 — 目标位置已存在同名文件",
                                en: "Naming Conflict — File Already Exists in Destination"
                            )
                    )
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)

                    Text(
                        L10n.tr(
                            lang,
                            zh: "「\(conflict.destinationURL.lastPathComponent)」位于 \(conflict.destinationURL.deletingLastPathComponent().path)",
                            en: "“\(conflict.destinationURL.lastPathComponent)” in \(conflict.destinationURL.deletingLastPathComponent().path)"
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
            }

            if conflict.isDirectoryConflict {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(theme.statusGitAdded.swiftUIColor)
                    Text(
                        L10n.tr(
                            lang,
                            zh: "推荐：合并文件夹（安全保留已有文件）— 递归合并两侧内容，绝不删除目标目录独有文件，仅在单个同名文件冲突时再提示。",
                            en: "Merge Folders (Safe — preserves existing files) — recursively combines contents without deleting unique existing files."
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.surfacePaneInactive.swiftUIColor)
                )
            }

            // Side-by-Side Source vs Existing Comparison Cards
            HStack(spacing: 12) {
                conflictComparisonCard(
                    heading: L10n.tr(lang, zh: "待迁入源项目", en: "INCOMING SOURCE"),
                    url: conflict.sourceURL,
                    isDirectory: conflict.isDirectoryConflict,
                    bytes: conflict.sourceSize,
                    modDate: conflict.sourceModificationDate,
                    isNewer: conflict.isSourceNewer,
                    isLarger: conflict.isSourceLarger,
                    theme: theme,
                    lang: lang
                )

                conflictComparisonCard(
                    heading: L10n.tr(lang, zh: "目标位置现有项目", en: "EXISTING IN DESTINATION"),
                    url: conflict.destinationURL,
                    isDirectory: conflict.isDirectoryConflict,
                    bytes: conflict.destinationSize,
                    modDate: conflict.destinationModificationDate,
                    isNewer: isDestinationNewer,
                    isLarger: isDestinationLarger,
                    theme: theme,
                    lang: lang
                )
            }

            // Apply to all remaining checkbox
            Toggle(isOn: $applyToAll) {
                Text(
                    conflict.remainingConflictsCount > 0
                        ? L10n.tr(
                            lang,
                            zh: "应用到剩余所有冲突（还有 \(conflict.remainingConflictsCount) 项）",
                            en: "Apply to all remaining conflicts (\(conflict.remainingConflictsCount) more)"
                        )
                        : L10n.tr(
                            lang,
                            zh: "应用到剩余所有冲突",
                            en: "Apply to all remaining conflicts"
                        )
                )
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textPrimary.swiftUIColor)
            }
            .toggleStyle(.checkbox)

            Divider()

            // Action Buttons
            HStack(spacing: 8) {
                Button(ConflictResolution.skip.localizedName(lang)) {
                    viewModel.resolveActiveConflict(resolution: .skip, applyToAll: applyToAll)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(ConflictResolution.replace.localizedName(lang), role: .destructive) {
                    viewModel.resolveActiveConflict(resolution: .replace, applyToAll: applyToAll)
                }

                Button(ConflictResolution.keepBoth.localizedName(lang)) {
                    viewModel.resolveActiveConflict(resolution: .keepBoth, applyToAll: applyToAll)
                }
                .keyboardShortcut(conflict.isDirectoryConflict ? nil : .defaultAction)

                if conflict.isDirectoryConflict {
                    Button(ConflictResolution.merge.localizedName(lang)) {
                        viewModel.resolveActiveConflict(resolution: .merge, applyToAll: applyToAll)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.accentPrimary.swiftUIColor)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 590)
        .background(theme.surfaceElevated.swiftUIColor)
    }

    @ViewBuilder
    private func conflictComparisonCard(
        heading: String,
        url: URL,
        isDirectory: Bool,
        bytes: Int64,
        modDate: Date?,
        isNewer: Bool,
        isLarger: Bool,
        theme: ThemePalette,
        lang: AppLanguage
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(heading)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                Spacer()
                if isNewer {
                    comparisonBadge(L10n.tr(lang, zh: "较新", en: "Newer"), color: theme.statusGitAdded)
                }
                if isLarger {
                    comparisonBadge(L10n.tr(lang, zh: "较大", en: "Larger"), color: theme.accentPrimary)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: isDirectory ? "folder.fill" : "doc.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                        .lineLimit(1)
                    Text(url.deletingLastPathComponent().path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L10n.tr(lang, zh: "大小:", en: "Size:"))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Spacer()
                    Text(ByteSizeFormatter.format(bytes))
                        .monospacedDigit()
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                }
                HStack {
                    Text(L10n.tr(lang, zh: "修改时间:", en: "Modified:"))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Spacer()
                    Text(modDate.map { Self.dateFormatter.string(from: $0) } ?? "—")
                        .monospacedDigit()
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
            }
            .font(.system(size: 11.5))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfacePaneActive.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func comparisonBadge(_ title: String, color: RGBAColor) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color.swiftUIColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(color.swiftUIColor.opacity(0.16))
            )
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}

// MARK: - 2. Live-Diff Multi-Rule Batch Rename Sheet (`Shift+Cmd+R`)

public struct BatchRenameSheetView: View {
    let request: BatchRenameRequest
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    enum RuleKind: String, CaseIterable, Identifiable {
        case findReplace = "Find & Replace"
        case prefixSuffix = "Prefix & Suffix"
        case sequence = "Sequence Numbering"
        case caseTransform = "Case Transform"
        case changeExtension = "Change Extension"

        var id: String { rawValue }

        func localizedName(_ lang: AppLanguage) -> String {
            switch self {
            case .findReplace:
                L10n.tr(lang, zh: "查找与替换", en: "Find & Replace")
            case .prefixSuffix:
                L10n.tr(lang, zh: "添加前后缀", en: "Prefix & Suffix")
            case .sequence:
                L10n.tr(lang, zh: "序号递增编号", en: "Sequence Numbering")
            case .caseTransform:
                L10n.tr(lang, zh: "大小写与命名转换", en: "Case Transform")
            case .changeExtension:
                L10n.tr(lang, zh: "修改扩展名", en: "Change Extension")
            }
        }
    }

    struct EditableRule: Identifiable, Equatable {
        let id = UUID()
        var kind: RuleKind
        var isEnabled: Bool = true

        // Find & Replace
        var findText: String = ""
        var replaceText: String = ""
        var useRegex: Bool = false
        var caseInsensitive: Bool = true
        var scope: RenameTargetScope = .stemOnly

        // Prefix & Suffix
        var prefixText: String = ""
        var suffixText: String = ""

        // Sequence
        var seqStart: Int = 1
        var seqStep: Int = 1
        var seqDigits: Int = 2
        var seqSeparator: String = "_"
        var seqPosition: SequencePosition = .suffix

        // Case Transform
        var caseTransform: CaseTransform = .kebabCase

        // Extension
        var newExtension: String = ""

        func toCoreRule() -> BatchRenameRule {
            switch kind {
            case .findReplace:
                return .findReplace(
                    find: findText,
                    replace: replaceText,
                    useRegex: useRegex,
                    caseInsensitive: caseInsensitive,
                    scope: scope
                )
            case .prefixSuffix:
                return .addAffix(prefix: prefixText, suffix: suffixText, scope: scope)
            case .sequence:
                return .sequenceNumber(
                    start: seqStart,
                    step: max(1, seqStep),
                    paddingDigits: max(1, seqDigits),
                    separator: seqSeparator,
                    position: seqPosition
                )
            case .caseTransform:
                return .changeCase(caseTransform, scope: scope)
            case .changeExtension:
                return .replaceExtension(newExtension: newExtension)
            }
        }
    }

    @ViewState private var editableRules: [EditableRule] = [EditableRule(kind: .findReplace)]
    @ViewState private var previewItems: [BatchRenamePreviewItem] = []
    @ViewState private var previewGeneration: UInt64 = 0
    @ViewState private var isCalculatingPreview: Bool = false
    @ViewState private var isApplying: Bool = false

    public init(request: BatchRenameRequest, viewModel: WorkspaceViewModel) {
        self.request = request
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language
        let changedCount = previewItems.filter(\.isChanged).count
        let conflictCount = previewItems.filter { $0.hasConflict || $0.validationError != nil }.count
        let canApply = changedCount > 0 && conflictCount == 0 && !isApplying && !isCalculatingPreview

        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        L10n.tr(
                            lang,
                            zh: "批量重命名（共 \(request.items.count) 项）",
                            en: "Batch Rename (\(request.items.count) items)"
                        )
                    )
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Text(
                        L10n.tr(
                            lang,
                            zh: "多规则流水线处理，实时预览「原文件名 → 新文件名」差异并自动拦截重名冲突",
                            en: "Multi-rule pipeline with live Before → After diff and collision safety"
                        )
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
                Spacer()
                Menu {
                    ForEach(RuleKind.allCases) { kind in
                        Button(L10n.tr(lang, zh: "添加：\(kind.localizedName(lang))", en: "Add \(kind.localizedName(lang))")) {
                            editableRules.append(EditableRule(kind: kind))
                        }
                    }
                } label: {
                    Label(L10n.tr(lang, zh: "添加规则", en: "Add Rule"), systemImage: "plus")
                }
            }

            // Pipeline Rules List
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($editableRules) { $rule in
                        ruleEditorCard(rule: $rule, theme: theme, lang: lang)
                    }
                }
            }
            .frame(maxHeight: 200)

            // Live Diff Preview Table
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L10n.tr(lang, zh: "原文件名", en: "BEFORE"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(L10n.tr(lang, zh: "新文件名", en: "AFTER"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(L10n.tr(lang, zh: "状态", en: "STATUS"))
                        .frame(width: 96, alignment: .trailing)
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.surfacePaneInactive.swiftUIColor)

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(previewItems) { preview in
                            HStack(spacing: 8) {
                                Text(preview.originalName)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Text(preview.proposedName)
                                    .font(.system(size: 12, weight: preview.isChanged ? .medium : .regular, design: .monospaced))
                                    .foregroundStyle(
                                        (preview.hasConflict || preview.validationError != nil)
                                            ? theme.statusDestructive.swiftUIColor
                                            : (preview.isChanged
                                                ? theme.statusGitAdded.swiftUIColor
                                                : theme.textTertiary.swiftUIColor)
                                    )
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Group {
                                    if let err = preview.validationError {
                                        Text(localizeValidationError(err, lang: lang))
                                            .foregroundStyle(theme.statusDestructive.swiftUIColor)
                                    } else if preview.hasConflict {
                                        Text(L10n.tr(lang, zh: "重名冲突", en: "Collision"))
                                            .foregroundStyle(theme.statusDestructive.swiftUIColor)
                                    } else if preview.isChanged {
                                        Text(L10n.tr(lang, zh: "将修改", en: "Ready"))
                                            .foregroundStyle(theme.statusGitAdded.swiftUIColor)
                                    } else {
                                        Text(L10n.tr(lang, zh: "未变更", en: "Unchanged"))
                                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                                    }
                                }
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 96, alignment: .trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                        }
                    }
                }
                .frame(height: 210)
                .background(theme.surfacePaneActive.swiftUIColor)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
            )

            // Footer
            HStack {
                Text(
                    L10n.tr(
                        lang,
                        zh: "共 \(previewItems.count) 项中将重命名 \(changedCount) 项",
                        en: "\(changedCount) of \(previewItems.count) items will be renamed"
                    )
                )
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                if conflictCount > 0 {
                    Text(
                        L10n.tr(
                            lang,
                            zh: "• 检测到 \(conflictCount) 处重名或非法冲突",
                            en: "• \(conflictCount) conflict\(conflictCount == 1 ? "" : "s") detected"
                        )
                    )
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(theme.statusDestructive.swiftUIColor)
                }

                Spacer()

                Button(L10n.tr(lang, zh: "取消", en: "Cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(L10n.tr(lang, zh: "应用重命名", en: "Apply Rename")) {
                    applyBatchRename(lang: lang)
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)
                .disabled(!canApply)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 700)
        .background(theme.surfaceElevated.swiftUIColor)
        .task(id: editableRules) {
            await refreshPreview()
        }
    }

    private func localizeValidationError(_ err: String, lang: AppLanguage) -> String {
        guard lang.isChinese else { return err }
        if err.contains("empty") { return "文件名为空" }
        if err.contains("Reserved") { return "保留目录名" }
        if err.contains("'/'") { return "含非法字符" }
        return err
    }

    @ViewBuilder
    private func ruleEditorCard(
        rule: Binding<EditableRule>,
        theme: ThemePalette,
        lang: AppLanguage
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("", isOn: rule.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.checkbox)

                Picker(L10n.tr(lang, zh: "规则", en: "Rule"), selection: rule.kind) {
                    ForEach(RuleKind.allCases) { kind in
                        Text(kind.localizedName(lang)).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 185)

                Spacer()

                if editableRules.count > 1 {
                    Button {
                        editableRules.removeAll { $0.id == rule.wrappedValue.id }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr(lang, zh: "移除此规则", en: "Remove Rule"))
                }
            }

            switch rule.wrappedValue.kind {
            case .findReplace:
                HStack(spacing: 8) {
                    TextField(L10n.tr(lang, zh: "查找内容…", en: "Find…"), text: rule.findText)
                        .textFieldStyle(.roundedBorder)
                    TextField(L10n.tr(lang, zh: "替换为…", en: "Replace with…"), text: rule.replaceText)
                        .textFieldStyle(.roundedBorder)
                    Toggle(L10n.tr(lang, zh: "正则", en: "Regex"), isOn: rule.useRegex)
                    Toggle(L10n.tr(lang, zh: "忽略大小写", en: "Ignore Case"), isOn: rule.caseInsensitive)
                    Picker("", selection: rule.scope) {
                        Text(RenameTargetScope.stemOnly.localizedName(lang)).tag(RenameTargetScope.stemOnly)
                        Text(RenameTargetScope.fullName.localizedName(lang)).tag(RenameTargetScope.fullName)
                        Text(RenameTargetScope.extensionOnly.localizedName(lang)).tag(RenameTargetScope.extensionOnly)
                    }
                    .frame(width: 110)
                }

            case .prefixSuffix:
                HStack(spacing: 8) {
                    TextField(L10n.tr(lang, zh: "前缀…", en: "Prefix…"), text: rule.prefixText)
                        .textFieldStyle(.roundedBorder)
                    TextField(L10n.tr(lang, zh: "后缀…", en: "Suffix…"), text: rule.suffixText)
                        .textFieldStyle(.roundedBorder)
                    Picker("", selection: rule.scope) {
                        Text(RenameTargetScope.stemOnly.localizedName(lang)).tag(RenameTargetScope.stemOnly)
                        Text(RenameTargetScope.fullName.localizedName(lang)).tag(RenameTargetScope.fullName)
                    }
                    .frame(width: 115)
                }

            case .sequence:
                HStack(spacing: 8) {
                    Stepper(
                        L10n.tr(lang, zh: "起始: \(rule.wrappedValue.seqStart)", en: "Start: \(rule.wrappedValue.seqStart)"),
                        value: rule.seqStart,
                        in: 0...99999
                    )
                    Stepper(
                        L10n.tr(lang, zh: "步长: \(rule.wrappedValue.seqStep)", en: "Step: \(rule.wrappedValue.seqStep)"),
                        value: rule.seqStep,
                        in: 1...100
                    )
                    Stepper(
                        L10n.tr(lang, zh: "位数: \(rule.wrappedValue.seqDigits)", en: "Digits: \(rule.wrappedValue.seqDigits)"),
                        value: rule.seqDigits,
                        in: 1...6
                    )
                    TextField(L10n.tr(lang, zh: "分隔符", en: "Sep"), text: rule.seqSeparator)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 56)
                    Picker("", selection: rule.seqPosition) {
                        Text(SequencePosition.suffix.localizedName(lang)).tag(SequencePosition.suffix)
                        Text(SequencePosition.prefix.localizedName(lang)).tag(SequencePosition.prefix)
                        Text(SequencePosition.replaceStem.localizedName(lang)).tag(SequencePosition.replaceStem)
                    }
                    .frame(width: 105)
                }
                .font(.system(size: 12).monospacedDigit())

            case .caseTransform:
                HStack(spacing: 8) {
                    Picker(L10n.tr(lang, zh: "转换方式", en: "Transform"), selection: rule.caseTransform) {
                        ForEach(CaseTransform.allCases, id: \.self) { ct in
                            Text(ct.localizedName(lang)).tag(ct)
                        }
                    }
                    Picker(L10n.tr(lang, zh: "作用范围", en: "Scope"), selection: rule.scope) {
                        Text(RenameTargetScope.stemOnly.localizedName(lang)).tag(RenameTargetScope.stemOnly)
                        Text(RenameTargetScope.fullName.localizedName(lang)).tag(RenameTargetScope.fullName)
                        Text(RenameTargetScope.extensionOnly.localizedName(lang)).tag(RenameTargetScope.extensionOnly)
                    }
                    .frame(width: 165)
                }

            case .changeExtension:
                HStack(spacing: 8) {
                    Text(L10n.tr(lang, zh: "新扩展名:", en: "New Extension:"))
                        .font(.system(size: 12))
                    TextField(L10n.tr(lang, zh: "例如 md, swift, txt", en: "e.g. md, swift, txt"), text: rule.newExtension)
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfacePaneActive.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.borderSubtle.swiftUIColor, lineWidth: 1)
        )
    }

    private func refreshPreview() async {
        previewGeneration &+= 1
        let expectedGeneration = previewGeneration
        isCalculatingPreview = true
        let activeCoreRules = editableRules.filter(\.isEnabled).map { $0.toCoreRule() }
        let computed = await viewModel.services.batchRename.previewRename(
            items: request.items,
            rules: activeCoreRules
        )
        guard !Task.isCancelled, previewGeneration == expectedGeneration else { return }
        previewItems = computed
        isCalculatingPreview = false
    }

    private func applyBatchRename(lang: AppLanguage) {
        let actionable = previewItems.filter(\.canApply)
        guard !actionable.isEmpty else { return }
        isApplying = true
        Task {
            do {
                let renamedURLs = try await viewModel.services.batchRename.applyRename(previewItems: actionable)
                await viewModel.refreshHistoryAndVisiblePanes(
                    selecting: Set(renamedURLs),
                    inDirectory: renamedURLs.first?.deletingLastPathComponent()
                )
                viewModel.showTransientStatus(
                    L10n.tr(
                        lang,
                        zh: "已完成 \(renamedURLs.count) 项批量重命名",
                        en: "Batch renamed \(renamedURLs.count) items"
                    )
                )
                dismiss()
            } catch {
                isApplying = false
                viewModel.showTransientStatus(error.localizedDescription)
            }
        }
    }
}

// MARK: - 3. New Folder / New File Template Sheet (`Shift+Cmd+N`, `Option+Cmd+N`)

public struct NewItemTemplateSheetView: View {
    let request: NewItemSheetRequest
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @ViewState private var isFolder: Bool
    @ViewState private var selectedTemplate: NewFileTemplate
    @ViewState private var itemName: String

    public init(request: NewItemSheetRequest, viewModel: WorkspaceViewModel) {
        self.request = request
        self.viewModel = viewModel
        let initialTpl = request.initialTemplate ?? NewFileTemplate.builtInTemplates[0]
        let defaultFolderName = L10n.tr(
            viewModel.settings.language,
            zh: "未命名文件夹",
            en: "Untitled Folder"
        )
        _isFolder = ViewState(initialValue: request.isFolder)
        _selectedTemplate = ViewState(initialValue: initialTpl)
        _itemName = ViewState(initialValue: request.isFolder ? defaultFolderName : initialTpl.defaultFilename)
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(
                    isFolder
                        ? L10n.tr(lang, zh: "新建文件夹", en: "Create New Folder")
                        : L10n.tr(lang, zh: "从模板新建文件", en: "New File from Template")
                )
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textPrimary.swiftUIColor)
                Spacer()
                Picker("", selection: $isFolder) {
                    Text(L10n.tr(lang, zh: "文件夹", en: "Folder")).tag(true)
                    Text(L10n.tr(lang, zh: "文件", en: "File")).tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                .onChange(of: isFolder) { _, folderMode in
                    itemName = folderMode
                        ? L10n.tr(lang, zh: "未命名文件夹", en: "Untitled Folder")
                        : selectedTemplate.defaultFilename
                }
            }

            if !isFolder {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                        ForEach(NewFileTemplate.builtInTemplates) { tpl in
                            let selected = selectedTemplate.id == tpl.id
                            Button {
                                selectedTemplate = tpl
                                itemName = tpl.defaultFilename
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: tpl.sfSymbol)
                                        .font(.system(size: 13))
                                        .foregroundStyle(
                                            selected ? theme.accentPrimary.swiftUIColor : theme.textSecondary.swiftUIColor
                                        )
                                    Text(tpl.localizedName(lang))
                                        .font(.system(size: 12, weight: selected ? .medium : .regular))
                                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(
                                            selected
                                                ? theme.selectionActivePaneBg.swiftUIColor
                                                : theme.surfacePaneActive.swiftUIColor
                                        )
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(
                                            selected ? theme.accentPrimary.swiftUIColor : theme.borderSubtle.swiftUIColor,
                                            lineWidth: 1
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 175)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(
                    L10n.tr(
                        lang,
                        zh: "创建于 \(request.directoryURL.path)",
                        en: "Name in \(request.directoryURL.path)"
                    )
                )
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.middle)

                TextField(L10n.tr(lang, zh: "输入名称…", en: "Enter name…"), text: $itemName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
            }

            HStack {
                Spacer()
                Button(L10n.tr(lang, zh: "取消", en: "Cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(
                    isFolder
                        ? L10n.tr(lang, zh: "新建文件夹", en: "Create Folder")
                        : L10n.tr(lang, zh: "新建文件", en: "Create File")
                ) {
                    viewModel.createItemNow(
                        named: itemName,
                        isFolder: isFolder,
                        template: isFolder ? nil : selectedTemplate,
                        in: request.directoryURL
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)
                .disabled(itemName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .background(theme.surfaceElevated.swiftUIColor)
    }
}

// MARK: - 4. Get Info, POSIX Permissions, Checksums & Archive Peek Sheet (`Cmd+I`)

public struct FileInfoSheetView: View {
    let request: FileInfoRequest
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @ViewState private var currentItems: [FileItem]
    @ViewState private var posixOctalDraft: String = "644"
    @ViewState private var selectedAlgorithm: ChecksumAlgorithm = .sha256
    @ViewState private var checksumResult: ChecksumResult?
    @ViewState private var isComputingChecksum: Bool = false
    @ViewState private var archiveEntries: [ArchiveEntry] = []
    @ViewState private var isPeekingArchive: Bool = false
    @ViewState private var resolvedLogicalBytes: Int64?
    @ViewState private var resolvedAllocatedBytes: Int64?
    @ViewState private var resolvedFolderItemCounts: (files: Int, dirs: Int)?
    @ViewState private var isCalculatingFolderSize: Bool = false

    public init(request: FileInfoRequest, viewModel: WorkspaceViewModel) {
        self.request = request
        self.viewModel = viewModel
        self._currentItems = ViewState(initialValue: request.items)
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language
        let primary = request.items[0]
        let hasUnsizedDirectory = request.items.contains { $0.isDirectory && !$0.isPackage }
        let totalLogical = resolvedLogicalBytes ?? request.items.reduce(Int64(0)) { $0 + $1.size }
        let totalAllocated = resolvedAllocatedBytes ?? request.items.reduce(Int64(0)) { $0 + $1.allocatedSize }

        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: primary.isDirectory ? "folder.fill" : "doc.text.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        request.items.count == 1
                            ? primary.name
                            : L10n.tr(
                                lang,
                                zh: "已选择 \(request.items.count) 个项目",
                                en: "\(request.items.count) Selected Items"
                            )
                    )
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Text(
                        request.items.count == 1
                            ? primary.localizedKindDescription(lang)
                            : L10n.tr(lang, zh: "多选项目汇总信息", en: "Multiple Items Summary")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
                Spacer()
                Button(L10n.tr(lang, zh: "完成", en: "Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Metadata Grid
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow(
                            L10n.tr(lang, zh: "完整路径", en: "POSIX Path"),
                            value: primary.url.path,
                            mono: true,
                            theme: theme,
                            lang: lang
                        ) {
                            viewModel.copyPOSIXPaths(request.items.map(\.url))
                        }
                        infoRow(
                            L10n.tr(lang, zh: "逻辑大小", en: "Logical Size"),
                            value: (isCalculatingFolderSize && resolvedLogicalBytes == nil && hasUnsizedDirectory)
                                ? L10n.tr(lang, zh: "计算中…", en: "Computing…")
                                : L10n.tr(
                                    lang,
                                    zh: "\(ByteSizeFormatter.format(totalLogical)) (\(totalLogical) 字节)",
                                    en: "\(ByteSizeFormatter.format(totalLogical)) (\(totalLogical) bytes)"
                                ),
                            mono: true,
                            theme: theme,
                            lang: lang
                        )
                        infoRow(
                            L10n.tr(lang, zh: "磁盘分配大小", en: "Allocated Disk"),
                            value: (isCalculatingFolderSize && resolvedAllocatedBytes == nil && hasUnsizedDirectory)
                                ? L10n.tr(lang, zh: "计算中…", en: "Computing…")
                                : L10n.tr(
                                    lang,
                                    zh: "\(ByteSizeFormatter.format(totalAllocated)) (\(totalAllocated) 字节)",
                                    en: "\(ByteSizeFormatter.format(totalAllocated)) (\(totalAllocated) bytes)"
                                ),
                            mono: true,
                            theme: theme,
                            lang: lang
                        )
                        if let counts = resolvedFolderItemCounts {
                            infoRow(
                                L10n.tr(lang, zh: "包含项数", en: "Contains"),
                                value: L10n.tr(
                                    lang,
                                    zh: "\(counts.files) 个文件，\(counts.dirs) 个文件夹",
                                    en: "\(counts.files) files, \(counts.dirs) folders"
                                ),
                                mono: false,
                                theme: theme,
                                lang: lang
                            )
                        }
                        if request.items.count == 1 {
                            infoRow(
                                L10n.tr(lang, zh: "修改时间", en: "Modified"),
                                value: Self.dateFormatter.string(from: primary.modificationDate),
                                mono: false,
                                theme: theme,
                                lang: lang
                            )
                            infoRow(
                                L10n.tr(lang, zh: "创建时间", en: "Created"),
                                value: Self.dateFormatter.string(from: primary.creationDate),
                                mono: false,
                                theme: theme,
                                lang: lang
                            )
                            infoRow(
                                "Inode",
                                value: "\(primary.inode)",
                                mono: true,
                                theme: theme,
                                lang: lang
                            )
                        }
                    }

                    Divider()

                    // Finder Color Tags Editor (Preserves each item's own existing/custom tags!)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.tr(lang, zh: "访达颜色标签", en: "FINDER COLOR TAGS"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(theme.textTertiary.swiftUIColor)

                        HStack(spacing: 8) {
                            ForEach([FinderTagColor.red, .orange, .yellow, .green, .blue, .purple, .gray], id: \.rawValue) { color in
                                let allHaveColor = !currentItems.isEmpty && currentItems.allSatisfy { item in
                                    item.finderTags.contains { $0.color == color }
                                }
                                let someHaveColor = currentItems.contains { item in
                                    item.finderTags.contains { $0.color == color }
                                }
                                Button {
                                    toggleColorTagPreservingPerItemTags(color)
                                } label: {
                                    Circle()
                                        .fill(RGBAColor(hex: color.dotHex).swiftUIColor)
                                        .frame(width: 18, height: 18)
                                        .opacity(someHaveColor && !allHaveColor ? 0.65 : 1.0)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(theme.textPrimary.swiftUIColor, lineWidth: allHaveColor ? 2 : (someHaveColor ? 1 : 0))
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(color.localizedName(lang))
                            }
                        }
                    }

                    // POSIX Permissions Editor (Single Item)
                    if request.items.count == 1 {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.tr(lang, zh: "POSIX 权限", en: "POSIX PERMISSIONS"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.textTertiary.swiftUIColor)

                            HStack(spacing: 10) {
                                Text(L10n.tr(lang, zh: "八进制:", en: "Octal:"))
                                    .font(.system(size: 12))
                                TextField("755", text: $posixOctalDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 72)

                                if let parsedMode = UInt16(posixOctalDraft, radix: 8) {
                                    Text(
                                        FilePermissions(posixMode: parsedMode).symbolicString(
                                            isDirectory: primary.isDirectory,
                                            isSymlink: primary.isSymlink
                                        )
                                    )
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(theme.textSecondary.swiftUIColor)

                                    Button(L10n.tr(lang, zh: "应用 chmod", en: "Apply chmod")) {
                                        Task {
                                            do {
                                                try await viewModel.services.fileOperations.setPermissions(
                                                    parsedMode,
                                                    for: primary.url
                                                )
                                                viewModel.reloadDirectory(preserveSelection: true)
                                                viewModel.showTransientStatus(
                                                    L10n.tr(
                                                        lang,
                                                        zh: "已将权限更新为 \(posixOctalDraft)",
                                                        en: "Updated permissions to \(posixOctalDraft)"
                                                    )
                                                )
                                            } catch {
                                                viewModel.showTransientStatus(error.localizedDescription)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Cryptographic Checksums (Single Regular File)
                    if request.items.count == 1 && !primary.isDirectory {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L10n.tr(lang, zh: "文件加密校验和", en: "CRYPTOGRAPHIC CHECKSUMS"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.textTertiary.swiftUIColor)

                            HStack(spacing: 8) {
                                Picker(L10n.tr(lang, zh: "算法", en: "Algorithm"), selection: $selectedAlgorithm) {
                                    ForEach(ChecksumAlgorithm.allCases) { alg in
                                        Text(alg.rawValue).tag(alg)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 120)

                                Button(
                                    isComputingChecksum
                                        ? L10n.tr(lang, zh: "计算中…", en: "Computing…")
                                        : L10n.tr(lang, zh: "计算校验值", en: "Compute Digest")
                                ) {
                                    computeDigest(for: primary.url)
                                }
                                .disabled(isComputingChecksum)

                                if let res = checksumResult {
                                    Button(L10n.tr(lang, zh: "复制校验值", en: "Copy Digest")) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(res.hexDigest, forType: .string)
                                        viewModel.showTransientStatus(
                                            L10n.tr(
                                                lang,
                                                zh: "已复制 \(res.algorithm.rawValue) 校验值",
                                                en: "Copied \(res.algorithm.rawValue) digest"
                                            )
                                        )
                                    }
                                }
                            }

                            if let res = checksumResult {
                                Text(res.hexDigest)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(theme.surfacePaneActive.swiftUIColor)
                                    )
                            }
                        }
                    }

                    // Archive Peek Inspector
                    if request.items.count == 1 && viewModel.services.archive.isSupportedArchive(primary.url) {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L10n.tr(lang, zh: "压缩包内容免解压预览", en: "ARCHIVE PEEK"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                                Spacer()
                                Button(L10n.tr(lang, zh: "查看内部列表", en: "Peek Contents")) {
                                    peekArchive(at: primary.url)
                                }
                                Button(L10n.tr(lang, zh: "解压到此处", en: "Extract Here")) {
                                    viewModel.extractArchive(at: primary.url)
                                    dismiss()
                                }
                            }

                            if isPeekingArchive {
                                ProgressView().controlSize(.small)
                            } else if !archiveEntries.isEmpty {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(archiveEntries.prefix(30)) { entry in
                                        HStack {
                                            Image(systemName: entry.isDirectory ? "folder" : "doc")
                                                .font(.system(size: 11))
                                            Text(entry.path)
                                                .font(.system(size: 11.5, design: .monospaced))
                                                .lineLimit(1)
                                            Spacer()
                                            Text(ByteSizeFormatter.format(entry.uncompressedSize))
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(theme.textTertiary.swiftUIColor)
                                        }
                                    }
                                }
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(theme.surfacePaneActive.swiftUIColor)
                                )
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 380)
        }
        .padding(20)
        .frame(width: 540)
        .background(theme.surfaceElevated.swiftUIColor)
        .onAppear {
            posixOctalDraft = primary.permissions.octalString
        }
        .task(id: request.id) {
            let itemsSnapshot = request.items
            guard itemsSnapshot.contains(where: { $0.isDirectory && !$0.isPackage }) else {
                return
            }
            isCalculatingFolderSize = true
            var sumLogical: Int64 = 0
            var sumAllocated: Int64 = 0
            var sumFiles = 0
            var sumDirs = 0
            let paneSizes = viewModel.currentPaneState.folderSizes

            for item in itemsSnapshot {
                if Task.isCancelled { return }
                if item.isDirectory && !item.isPackage {
                    if case .ready(let logical, let allocated, let files, let dirs, _) = paneSizes[item.url] {
                        sumLogical += logical
                        sumAllocated += allocated
                        sumFiles += files
                        sumDirs += dirs
                    } else if let info = try? await viewModel.services.folderSizes.calculateFolderSize(
                        at: item.url,
                        forceRefresh: true
                    ) {
                        sumLogical += info.logicalBytes
                        sumAllocated += info.allocatedBytes
                        sumFiles += info.fileCount
                        sumDirs += info.directoryCount
                    }
                } else {
                    sumLogical += item.logicalSize
                    sumAllocated += item.allocatedSize
                    sumFiles += 1
                }
            }

            if !Task.isCancelled {
                resolvedLogicalBytes = sumLogical
                resolvedAllocatedBytes = sumAllocated
                resolvedFolderItemCounts = (sumFiles, sumDirs)
                isCalculatingFolderSize = false
            }
        }
    }

    private func toggleColorTagPreservingPerItemTags(_ color: FinderTagColor) {
        let shouldRemove = !currentItems.isEmpty && currentItems.allSatisfy { item in
            item.finderTags.contains { $0.color == color }
        }
        var updatedItems = currentItems
        for idx in updatedItems.indices {
            if shouldRemove {
                updatedItems[idx].finderTags.removeAll { $0.color == color }
            } else if !updatedItems[idx].finderTags.contains(where: { $0.color == color }) {
                updatedItems[idx].finderTags.append(FinderTag(name: color.displayName, color: color))
            }
        }
        currentItems = updatedItems
        let snapshot = updatedItems
        Task {
            do {
                for item in snapshot {
                    try await viewModel.services.fileOperations.setFinderTags(item.finderTags, for: [item.url])
                }
                await viewModel.refreshHistoryAndVisiblePanes(
                    selecting: Set(snapshot.map(\.url)),
                    inDirectory: nil
                )
            } catch {
                viewModel.showTransientStatus(error.localizedDescription)
            }
        }
    }

    @ViewBuilder
    private func infoRow(
        _ label: String,
        value: String,
        mono: Bool,
        theme: ThemePalette,
        lang: AppLanguage,
        copyAction: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(mono ? .system(size: 12, design: .monospaced).monospacedDigit() : .system(size: 12).monospacedDigit())
                .foregroundStyle(theme.textPrimary.swiftUIColor)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer()
            if let copyAction {
                Button(L10n.tr(lang, zh: "复制", en: "Copy"), action: copyAction)
                    .controlSize(.small)
            }
        }
    }

    private func computeDigest(for url: URL) {
        isComputingChecksum = true
        let alg = selectedAlgorithm
        Task {
            do {
                let res = try await viewModel.services.fileOperations.computeChecksum(for: url, algorithm: alg)
                await MainActor.run {
                    self.checksumResult = res
                    self.isComputingChecksum = false
                }
            } catch {
                await MainActor.run {
                    self.isComputingChecksum = false
                    viewModel.showTransientStatus(error.localizedDescription)
                }
            }
        }
    }

    private func peekArchive(at url: URL) {
        isPeekingArchive = true
        Task {
            let list = (try? await viewModel.services.archive.listContents(of: url)) ?? []
            await MainActor.run {
                self.archiveEntries = list
                self.isPeekingArchive = false
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()
}

// MARK: - 5. Permanent Delete Confirmation Dialog (`Option+Cmd+Backspace`)

public struct PermanentDeleteSheetView: View {
    let request: PermanentDeleteRequest
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    public init(request: PermanentDeleteRequest, viewModel: WorkspaceViewModel) {
        self.request = request
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "trash.slash.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(theme.statusDestructive.swiftUIColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        L10n.tr(
                            lang,
                            zh: "确定要永久删除这 \(request.urls.count) 个项目吗？",
                            en: "Permanently Delete \(request.urls.count) Item\(request.urls.count == 1 ? "" : "s")?"
                        )
                    )
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Text(
                        L10n.tr(
                            lang,
                            zh: "总大小: \(ByteSizeFormatter.format(request.totalBytes)) • 将绕过废纸篓直接从磁盘抹除，此操作不可撤销。",
                            en: "Total size: \(ByteSizeFormatter.format(request.totalBytes)) • This bypasses Trash and cannot be undone."
                        )
                    )
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(request.urls.prefix(6), id: \.self) { url in
                    Text("• \(url.lastPathComponent)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                        .lineLimit(1)
                }
                if request.urls.count > 6 {
                    Text(
                        L10n.tr(
                            lang,
                            zh: "…以及另外 \(request.urls.count - 6) 项",
                            en: "…and \(request.urls.count - 6) more"
                        )
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.surfacePaneActive.swiftUIColor)
            )

            HStack {
                Button(L10n.tr(lang, zh: "取消", en: "Cancel")) {
                    viewModel.permanentDeleteRequest = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(L10n.tr(lang, zh: "改为移到废纸篓", en: "Move to Trash Instead")) {
                    let targets = request.urls
                    viewModel.permanentDeleteRequest = nil
                    dismiss()
                    viewModel.moveToTrash(targets)
                }

                Button(L10n.tr(lang, zh: "永久删除", en: "Delete Permanently"), role: .destructive) {
                    viewModel.confirmPermanentDelete(request.urls)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.statusDestructive.swiftUIColor)
            }
        }
        .padding(20)
        .frame(width: 490)
        .background(theme.surfaceElevated.swiftUIColor)
    }
}

// MARK: - 6. Footprints Undo History Popover (`Cmd+Y`), Undo Toast & Operation Progress HUD

public struct FootprintsHistoryPopoverView: View {
    @Bindable var viewModel: WorkspaceViewModel

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language
        let canUndo = viewModel.operationHistory.contains { $0.isUndoable && !$0.wasUndone }

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.tr(lang, zh: "操作足迹历史", en: "Footprints Undo History"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Spacer()
                Button(L10n.tr(lang, zh: "撤销 (⌘Z)", en: "Undo (⌘Z)")) {
                    viewModel.undoLastOperation()
                }
                .controlSize(.small)
                .disabled(!canUndo)
            }
            .padding(12)

            Divider()

            if viewModel.operationHistory.isEmpty {
                Text(
                    L10n.tr(
                        lang,
                        zh: "当前会话暂无文件操作记录。",
                        en: "No file operations recorded in this session yet."
                    )
                )
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                .padding(16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(viewModel.operationHistory.prefix(30)) { rec in
                            HStack(spacing: 8) {
                                Image(systemName: rec.wasUndone ? "arrow.uturn.backward.circle" : "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(
                                        rec.wasUndone
                                            ? theme.textTertiary.swiftUIColor
                                            : theme.accentPrimary.swiftUIColor
                                    )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(rec.summary)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(
                                            rec.wasUndone
                                                ? theme.textTertiary.swiftUIColor
                                                : theme.textPrimary.swiftUIColor
                                        )
                                        .lineLimit(1)
                                    Text(rec.timestamp, style: .time)
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                                }
                                Spacer()
                                if rec.wasUndone {
                                    Text(L10n.tr(lang, zh: "已撤销", en: "Undone"))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 260)
            }

            Divider()

            HStack {
                Button {
                    viewModel.isFootprintsPopoverPresented = false
                    viewModel.stripDSStoreInCurrentDirectory(recursive: true)
                } label: {
                    Label(
                        L10n.tr(lang, zh: "清理当前目录 .DS_Store", en: "Clean .DS_Store in Folder"),
                        systemImage: "sparkles"
                    )
                    .font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                Spacer()
            }
            .padding(10)
        }
        .frame(width: 340)
        .background(theme.surfaceElevated.swiftUIColor)
        .task {
            viewModel.operationHistory = await viewModel.services.fileOperations.operationHistory()
        }
    }
}

public struct UndoToastOverlayView: View {
    let record: OperationRecord
    @Bindable var viewModel: WorkspaceViewModel

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(theme.accentPrimary.swiftUIColor)

            Text(record.summary)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textPrimary.swiftUIColor)
                .lineLimit(1)

            Button(L10n.tr(lang, zh: "撤销 ⌘Z", en: "Undo ⌘Z")) {
                viewModel.undoOperationFromToast(expectedRecordID: record.id)
            }
            .buttonStyle(.borderedProminent)
            .tint(theme.accentPrimary.swiftUIColor)
            .controlSize(.small)

            Button {
                viewModel.dismissUndoToast()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
    }
}

public struct OperationProgressHUDView: View {
    let progress: FileOperationProgress
    let theme: ThemePalette
    let language: AppLanguage

    public init(
        progress: FileOperationProgress,
        theme: ThemePalette,
        language: AppLanguage = .chineseSimplified
    ) {
        self.progress = progress
        self.theme = theme
        self.language = language
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.kind.localizedName(language))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Spacer()
                Text("\(progress.completedFiles) / \(progress.totalFiles)")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
            }

            ProgressView(value: progress.fractionCompleted)
                .tint(theme.accentPrimary.swiftUIColor)

            if let current = progress.currentItemURL {
                Text(current.lastPathComponent)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(12)
        .frame(width: 260)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
    }
}

public struct SaveWorkspaceSheetView: View {
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var workspaceName: String = ""

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr(lang, zh: "保存多窗格工作区", en: "Save Multi-Pane Workspace"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textPrimary.swiftUIColor)

            Text(
                L10n.tr(
                    lang,
                    zh: "保存当前的「\(viewModel.layout.localizedName(lang))」分栏布局、所有打开的标签页与同步浏览开关状态。",
                    en: "Saves current \(viewModel.layout.localizedName(lang)) layout, all open tabs, and Sync Browsing state."
                )
            )
            .font(.system(size: 12))
            .foregroundStyle(theme.textSecondary.swiftUIColor)

            TextField(
                L10n.tr(
                    lang,
                    zh: "输入工作区名称（如：Swift 构建 + 文档）…",
                    en: "Workspace name (e.g. Swift Build + Docs)…"
                ),
                text: $workspaceName
            )
            .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button(L10n.tr(lang, zh: "取消", en: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.tr(lang, zh: "保存工作区", en: "Save Workspace")) {
                    viewModel.saveCurrentWorkspace(named: workspaceName)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)
                .disabled(workspaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 430)
        .background(theme.surfaceElevated.swiftUIColor)
    }
}

// MARK: - 7. Settings, Language, Excluded Scan Directories & macOS Finder Replacement Control Center (`Cmd+,`)

public struct SettingsSheetView: View {
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var newExcludedDirectoryDraft: String = ""

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme
        let lang = viewModel.settings.language

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(L10n.tr(lang, zh: "设置与系统访达替换", en: "Settings & Finder Replacement"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                    .lineLimit(1)

                Spacer()

                Picker("", selection: $viewModel.selectedSettingsSection) {
                    ForEach(SettingsSectionTab.allCases) { sec in
                        Text(sec.localizedTitle(lang)).tag(sec)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 455)
            }

            Divider()

            ScrollView {
                switch viewModel.selectedSettingsSection {
                case .appearance:
                    appearanceSettingsPane(theme: theme, lang: lang)
                case .excludedDirectories:
                    excludedDirectoriesSettingsPane(theme: theme, lang: lang)
                case .behavior:
                    behaviorAndToolsPane(theme: theme, lang: lang)
                case .finderReplacement:
                    finderReplacementControlCenterPane(theme: theme, lang: lang)
                }
            }
            .frame(height: 430)

            Divider()

            HStack {
                Text(
                    L10n.tr(
                        lang,
                        zh: "零 .DS_Store 承诺 — 所有配置与目录视图状态仅存储于 ~/Library/Application Support/FinderPlus/",
                        en: "Zero .DS_Store Guarantee — preferences stored in ~/Library/Application Support/FinderPlus/"
                    )
                )
                .font(.system(size: 11))
                .foregroundStyle(theme.textTertiary.swiftUIColor)
                Spacer()
                Button(L10n.tr(lang, zh: "完成", en: "Done")) {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 690)
        .background(theme.surfaceElevated.swiftUIColor)
        .onAppear {
            viewModel.refreshFinderReplacementStatus()
        }
    }

    // MARK: - Tab 1: General, Interface Language & Appearance

    @ViewBuilder
    private func appearanceSettingsPane(theme: ThemePalette, lang: AppLanguage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(L10n.tr(lang, zh: "界面语言 / Interface Language", en: "Interface Language / 界面语言")) {
                HStack {
                    Picker(
                        L10n.tr(lang, zh: "显示语言", en: "Display Language"),
                        selection: Binding(
                            get: { viewModel.settings.language },
                            set: { viewModel.setLanguage($0) }
                        )
                    ) {
                        ForEach(AppLanguage.allCases) { option in
                            Text(option.displayName(in: lang)).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(8)
            }

            GroupBox(L10n.tr(lang, zh: "主题配色与 120Hz 行高密度", en: "Theme & 120Hz Row Density")) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker(
                        L10n.tr(lang, zh: "外观主题", en: "Theme Palette"),
                        selection: $viewModel.settings.appearanceMode
                    ) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Text(mode.localizedName(lang)).tag(mode)
                        }
                    }

                    Picker(
                        L10n.tr(lang, zh: "列表行高密度", en: "Table Row Density"),
                        selection: $viewModel.settings.rowDensity
                    ) {
                        ForEach(RowDensity.allCases) { density in
                            Text(density.localizedName(lang)).tag(density)
                        }
                    }

                    Picker(
                        L10n.tr(lang, zh: "默认视图模式", en: "Default View Mode"),
                        selection: $viewModel.settings.defaultViewMode
                    ) {
                        ForEach(ViewMode.allCases) { vm in
                            Text(vm.localizedName(lang)).tag(vm)
                        }
                    }

                    Picker(
                        L10n.tr(lang, zh: "启动默认分栏布局", en: "Default Launch Layout"),
                        selection: $viewModel.settings.defaultPaneLayout
                    ) {
                        ForEach(PaneLayout.allCases) { pl in
                            Text(pl.localizedName(lang)).tag(pl)
                        }
                    }

                    Toggle(
                        L10n.tr(lang, zh: "显示列表奇偶行微弱斑马纹", en: "Show Subtle Alternating Table Row Stripes"),
                        isOn: $viewModel.settings.showAlternatingRowStripes
                    )
                }
                .padding(8)
            }

            GroupBox(L10n.tr(lang, zh: "内联文件夹体积与 Git 状态", en: "Inline Folder Sizing & Git Metadata")) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(
                        L10n.tr(lang, zh: "自动异步计算文件夹递归大小", en: "Calculate Recursive Folder Sizes Automatically"),
                        isOn: $viewModel.settings.calculateFolderSizesAutomatically
                    )
                    Toggle(
                        L10n.tr(lang, zh: "显示内联文件夹大小比例条", en: "Show Proportional Inline Folder Size Bars"),
                        isOn: $viewModel.settings.showInlineFolderSizeBars
                    )
                    Toggle(
                        L10n.tr(lang, zh: "文件夹大小比例条使用对数刻度", en: "Use Logarithmic Scale for Folder Size Bars"),
                        isOn: $viewModel.settings.logarithmicFolderSizeBars
                    )
                    Toggle(
                        L10n.tr(lang, zh: "显示内联 Git 仓库修改状态角标", en: "Show Inline Git Repository Status Badges"),
                        isOn: $viewModel.settings.showGitStatusBadges
                    )

                    Divider()
                        .padding(.vertical, 2)

                    HStack {
                        Text(
                            L10n.tr(
                                lang,
                                zh: "已配置跳过 \(viewModel.settings.excludedDirectoryNames.count) 类海量小文件目录（如 node_modules、.cache）",
                                en: "Skipping \(viewModel.settings.excludedDirectoryNames.count) heavy directory types (node_modules, .cache…)"
                            )
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)

                        Spacer()

                        Button(L10n.tr(lang, zh: "管理排除目录 →", en: "Manage Exclusions →")) {
                            viewModel.selectedSettingsSection = .excludedDirectories
                        }
                        .controlSize(.small)
                    }
                }
                .padding(8)
            }
        }
    }

    // MARK: - Tab 2: Excluded Scan Directories (`排除扫描目录`)

    @ViewBuilder
    private func excludedDirectoriesSettingsPane(theme: ThemePalette, lang: AppLanguage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox(
                L10n.tr(
                    lang,
                    zh: "排除扫描目录 (跳过 node_modules / .cache 等海量小文件)",
                    en: "Excluded Scan Directories (Skip massive trees like node_modules / .cache)"
                )
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(
                        L10n.tr(
                            lang,
                            zh: "跳过前端依赖、构建产物与缓存目录可避免穿透数百万零碎文件，大幅加速文件搜索与文件夹体积计算。你仍可直接点进这些目录正常浏览。",
                            en: "Skipping dependency, build, and cache trees avoids traversing millions of tiny files during Search and Folder Size calculation. Direct browsing inside them remains unaffected."
                        )
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)

                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(
                            L10n.tr(
                                lang,
                                zh: "搜索文件时跳过排除目录",
                                en: "Skip excluded directories during File Search"
                            ),
                            isOn: $viewModel.settings.excludeDirectoriesInSearch
                        )

                        Toggle(
                            L10n.tr(
                                lang,
                                zh: "计算文件夹体积时跳过排除目录",
                                en: "Skip excluded directories during Folder Size calculation"
                            ),
                            isOn: $viewModel.settings.excludeDirectoriesInFolderSizes
                        )
                    }

                    Divider()

                    // Add New Directory Name Input + `Add` + `Reset Defaults`
                    HStack(spacing: 8) {
                        TextField(
                            L10n.tr(
                                lang,
                                zh: "用逗号分隔，如 node_modules, Application Support",
                                en: "Comma-separated, e.g. node_modules, Application Support"
                            ),
                            text: $newExcludedDirectoryDraft
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit {
                            submitNewExcludedDirectory()
                        }

                        Button(L10n.tr(lang, zh: "添加", en: "Add")) {
                            submitNewExcludedDirectory()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.accentPrimary.swiftUIColor)
                        .disabled(
                            newExcludedDirectoryDraft
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'/,;、"))
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .isEmpty
                        )

                        Button(
                            L10n.tr(
                                lang,
                                zh: "恢复默认 (\(AppSettings.defaultExcludedDirectoryNames.count)项)",
                                en: "Reset Defaults"
                            )
                        ) {
                            viewModel.resetExcludedDirectoriesToDefaults()
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack {
                        Text(
                            L10n.tr(
                                lang,
                                zh: "当前排除列表（共 \(viewModel.settings.excludedDirectoryNames.count) 项，点击 × 移除）:",
                                en: "Active excluded directory names (\(viewModel.settings.excludedDirectoryNames.count) — click × to remove):"
                            )
                        )
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                        Spacer()
                    }

                    if viewModel.settings.excludedDirectoryNames.isEmpty {
                        Text(
                            L10n.tr(
                                lang,
                                zh: "列表为空 — 当前不会跳过任何子目录。",
                                en: "List is empty — no directories are currently skipped."
                            )
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                        .padding(.vertical, 8)
                    } else {
                        ExcludedChipsFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                            ForEach(viewModel.settings.excludedDirectoryNames, id: \.self) { dirName in
                                HStack(spacing: 5) {
                                    Text(dirName)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                                        .lineLimit(1)

                                    Button {
                                        viewModel.removeExcludedDirectory(dirName)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                                            .frame(width: 14, height: 14)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help(
                                        L10n.tr(
                                            lang,
                                            zh: "移除 \(dirName)",
                                            en: "Remove \(dirName)"
                                        )
                                    )
                                }
                                .padding(.leading, 8)
                                .padding(.trailing, 5)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(theme.surfacePaneActive.swiftUIColor)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
            }
        }
    }

    private func submitNewExcludedDirectory() {
        let draft = newExcludedDirectoryDraft
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        viewModel.addExcludedDirectory(draft)
        newExcludedDirectoryDraft = ""
    }

    // MARK: - Tab 3: Sorting, Ergonomics & Default Tools

    @ViewBuilder
    private func behaviorAndToolsPane(theme: ThemePalette, lang: AppLanguage) -> some View {
        let terminals = viewModel.detectedApps.filter { $0.category == .terminal }
        let editors = viewModel.detectedApps.filter { $0.category == .editor || $0.category == .ide }

        VStack(alignment: .leading, spacing: 14) {
            GroupBox(L10n.tr(lang, zh: "排序与文件操作体验", en: "Sorting & Ergonomics")) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(
                        L10n.tr(lang, zh: "文件夹始终置顶（升序与降序均保持置顶）", en: "Folders Always on Top (Ascending & Descending)"),
                        isOn: $viewModel.settings.foldersAlwaysOnTop
                    )
                    Toggle(
                        L10n.tr(lang, zh: "自然数字排序（file2 < file10）", en: "Natural Numeric Sorting (file2 < file10)"),
                        isOn: $viewModel.settings.naturalNumericSorting
                    )
                    Toggle(
                        L10n.tr(lang, zh: "显示隐藏点文件（.git、.env 等）", en: "Show Hidden Dotfiles (.git, .env)"),
                        isOn: $viewModel.settings.showHiddenFiles
                    )
                    Toggle(
                        L10n.tr(lang, zh: "将 .app / .bundle 包视为单个文件排序", en: "Treat .app / .bundle Packages as Files"),
                        isOn: $viewModel.settings.treatPackagesAsFiles
                    )
                    Toggle(
                        L10n.tr(lang, zh: "永久删除前弹出二次确认（⌥⌘⌫）", en: "Confirm Permanent Delete (⌥⌘⌫)"),
                        isOn: $viewModel.settings.confirmPermanentDelete
                    )
                    Toggle(
                        L10n.tr(lang, zh: "打包压缩时自动剔除 .DS_Store 文件", en: "Strip .DS_Store Entries Automatically When Creating Archives"),
                        isOn: $viewModel.settings.stripDSStoreWhenArchiving
                    )
                }
                .padding(8)
            }

            GroupBox(L10n.tr(lang, zh: "默认开发者工具与系统快捷键", en: "Default Developer Tools & System Helpers")) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker(
                        L10n.tr(lang, zh: "默认终端应用 (⇧⌘M)", en: "Default Terminal (⇧⌘M)"),
                        selection: $viewModel.settings.preferredTerminalAppID
                    ) {
                        ForEach(terminals) { app in
                            Text(app.name).tag(app.id)
                        }
                        if terminals.isEmpty {
                            Text("Apple Terminal").tag("com.apple.Terminal")
                        }
                    }

                    Picker(
                        L10n.tr(lang, zh: "默认代码编辑器 (⇧⌘E)", en: "Default Code Editor (⇧⌘E)"),
                        selection: $viewModel.settings.preferredEditorAppID
                    ) {
                        ForEach(editors) { app in
                            Text(app.name).tag(app.id)
                        }
                        if editors.isEmpty {
                            Text("Antigravity").tag("com.google.antigravity")
                        }
                    }

                    Toggle(
                        L10n.tr(lang, zh: "启用顶部菜单栏快捷访问图标", en: "Enable Menu Bar Quick-Access Icon"),
                        isOn: $viewModel.settings.enableMenuBarHelper
                    )
                    Toggle(
                        L10n.tr(lang, zh: "启用全局唤起快捷键（⌥⌘Space）", en: "Enable Global Summon Hotkey (⌥⌘Space)"),
                        isOn: $viewModel.settings.enableGlobalSummonHotkey
                    )
                }
                .padding(8)
            }
        }
    }

    // MARK: - Tab 4: macOS Finder Replacement Control Center

    @ViewBuilder
    private func finderReplacementControlCenterPane(theme: ThemePalette, lang: AppLanguage) -> some View {
        let status = viewModel.finderReplacementStatus

        VStack(alignment: .leading, spacing: 14) {
            // Live Status Badges Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(
                        L10n.tr(
                            lang,
                            zh: "macOS 系统访达替换控制中心",
                            en: "macOS FINDER REPLACEMENT CONTROL CENTER"
                        )
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Spacer()
                    Text(
                        status.isFullyActive
                            ? L10n.tr(lang, zh: "已接管默认访达", en: "ACTIVE DEFAULT")
                            : L10n.tr(lang, zh: "标准共存模式", en: "STANDARD MODE")
                    )
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(
                        status.isFullyActive ? theme.statusGitAdded.swiftUIColor : theme.textSecondary.swiftUIColor
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            (status.isFullyActive ? theme.statusGitAdded : theme.borderStrong)
                                .swiftUIColor.opacity(0.2)
                        )
                    )
                }

                statusBadgeRow(
                    title: L10n.tr(
                        lang,
                        zh: "NSFileViewer（「在访达中显示」目标应用）",
                        en: "NSFileViewer (“Reveal in Finder” target)"
                    ),
                    badge: status.isNSFileViewerActive
                        ? "com.finderplus.app ●"
                        : (status.currentNSFileViewer ?? "com.apple.finder"),
                    isActive: status.isNSFileViewerActive,
                    theme: theme
                )

                statusBadgeRow(
                    title: L10n.tr(
                        lang,
                        zh: "LaunchServices public.folder 默认文件夹处理器",
                        en: "LaunchServices public.folder Default Handler"
                    ),
                    badge: status.isDefaultFolderHandler
                        ? "com.finderplus.app ●"
                        : (status.currentFolderHandlerBundleID ?? "com.apple.finder"),
                    isActive: status.isDefaultFolderHandler,
                    theme: theme
                )

                statusBadgeRow(
                    title: L10n.tr(lang, zh: "命令行启动器 (fp)", en: "CLI Launcher (fp)"),
                    badge: status.installedCLIPaths.isEmpty
                        ? L10n.tr(lang, zh: "未安装", en: "Not Installed")
                        : status.installedCLIPaths.map(\.path).joined(separator: ", "),
                    isActive: !status.installedCLIPaths.isEmpty,
                    theme: theme
                )

                statusBadgeRow(
                    title: L10n.tr(lang, zh: "激活前原始配置备份快照", en: "Pre-Activation Rollback Snapshot"),
                    badge: status.hasBackupSnapshot
                        ? L10n.tr(lang, zh: "已安全保存并受保护", en: "Saved & Protected")
                        : L10n.tr(lang, zh: "激活时自动捕获备份", en: "Captured Automatically on Activation"),
                    isActive: status.hasBackupSnapshot,
                    theme: theme
                )
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.surfacePaneActive.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.borderStrong.swiftUIColor, lineWidth: 1)
            )

            // Opt-in Finder Quit / Desktop Controls
            VStack(alignment: .leading, spacing: 8) {
                Toggle(
                    L10n.tr(
                        lang,
                        zh: "允许退出苹果原生访达（为 com.apple.finder 添加「退出」菜单项）",
                        en: "Allow Quitting Apple Finder (adds Quit menu item to com.apple.finder)"
                    ),
                    isOn: $viewModel.settings.allowQuittingAppleFinder
                )
                Toggle(
                    L10n.tr(
                        lang,
                        zh: "隐藏苹果原生访达桌面图标（纯净壁纸模式，随时可恢复）",
                        en: "Hide Apple Finder Desktop Icons (Clean Wallpaper Mode — reversible)"
                    ),
                    isOn: $viewModel.settings.hideAppleFinderDesktopIcons
                )
            }
            .font(.system(size: 12.5))

            // Primary Activation & 1-Click Rollback Actions
            HStack(spacing: 10) {
                Button {
                    viewModel.activateAsDefaultFileManager()
                } label: {
                    Label(
                        L10n.tr(
                            lang,
                            zh: "设为默认文件管理器 (替代原生访达)",
                            en: "Activate as Default File Manager"
                        ),
                        systemImage: "checkmark.seal.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)

                Button {
                    viewModel.installCLILauncherOnly()
                } label: {
                    Label(
                        L10n.tr(lang, zh: "安装 fp 命令行", en: "Install fp CLI"),
                        systemImage: "terminal"
                    )
                }

                Spacer()

                Button(role: .destructive) {
                    viewModel.restoreAppleFinder()
                } label: {
                    Label(
                        L10n.tr(lang, zh: "一键恢复苹果原生访达", en: "Restore Apple Finder"),
                        systemImage: "arrow.counterclockwise.circle.fill"
                    )
                }
                .buttonStyle(.bordered)
            }

            Text(
                L10n.tr(
                    lang,
                    zh: "100% SIP 安全用户态集成：绝不修改 /System 或关闭 SIP。你随时可以在此点击一键恢复，或在终端执行 `fp --restore-finder` / `./scripts/restore-apple-finder.sh` 回滚。",
                    en: "100% SIP-Safe User-Space Integration: Never modifies /System or SIP. You can also roll back anytime from Terminal via `fp --restore-finder` or `./scripts/restore-apple-finder.sh`."
                )
            )
            .font(.system(size: 11))
            .foregroundStyle(theme.textTertiary.swiftUIColor)
        }
    }

    @ViewBuilder
    private func statusBadgeRow(
        title: String,
        badge: String,
        isActive: Bool,
        theme: ThemePalette
    ) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary.swiftUIColor)
            Spacer()
            Text(badge)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isActive ? theme.statusGitAdded.swiftUIColor : theme.textPrimary.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

// MARK: - Wrapping Flow Layout for Excluded Directory Chips

private struct ExcludedChipsFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? 560
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: min(maxWidth, max(usedWidth, 1)), height: currentY + rowHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let maxWidth = bounds.width > 0 ? bounds.width : 560
        var currentX: CGFloat = bounds.minX
        var currentY: CGFloat = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && (currentX - bounds.minX) + size.width > maxWidth {
                currentX = bounds.minX
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
