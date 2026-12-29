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
                            ? "Folder Already Exists — Safe Merge Recommended"
                            : "File Already Exists in Destination"
                    )
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)

                    Text("“\(conflict.destinationURL.lastPathComponent)” in \(conflict.destinationURL.deletingLastPathComponent().path)")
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
                    Text("Merge Folders recursively combines contents without deleting unique existing files, prompting only if individual files collide.")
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
                    heading: "INCOMING SOURCE",
                    url: conflict.sourceURL,
                    isDirectory: conflict.isDirectoryConflict,
                    bytes: conflict.sourceSize,
                    modDate: conflict.sourceModificationDate,
                    isNewer: conflict.isSourceNewer,
                    isLarger: conflict.isSourceLarger,
                    theme: theme
                )

                conflictComparisonCard(
                    heading: "EXISTING IN DESTINATION",
                    url: conflict.destinationURL,
                    isDirectory: conflict.isDirectoryConflict,
                    bytes: conflict.destinationSize,
                    modDate: conflict.destinationModificationDate,
                    isNewer: isDestinationNewer,
                    isLarger: isDestinationLarger,
                    theme: theme
                )
            }

            // Apply to all remaining checkbox
            Toggle(isOn: $applyToAll) {
                Text(
                    conflict.remainingConflictsCount > 0
                        ? "Apply to all remaining conflicts (\(conflict.remainingConflictsCount) more)"
                        : "Apply to all remaining conflicts in this operation"
                )
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textPrimary.swiftUIColor)
            }
            .toggleStyle(.checkbox)

            Divider()

            // Action Buttons
            HStack(spacing: 8) {
                Button("Skip") {
                    viewModel.resolveActiveConflict(resolution: .skip, applyToAll: applyToAll)
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Replace", role: .destructive) {
                    viewModel.resolveActiveConflict(resolution: .replace, applyToAll: applyToAll)
                }

                Button("Keep Both") {
                    viewModel.resolveActiveConflict(resolution: .keepBoth, applyToAll: applyToAll)
                }
                .keyboardShortcut(conflict.isDirectoryConflict ? nil : .defaultAction)

                if conflict.isDirectoryConflict {
                    Button("Merge Folders") {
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
        theme: ThemePalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(heading)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                Spacer()
                if isNewer {
                    comparisonBadge("Newer", color: theme.statusGitAdded)
                }
                if isLarger {
                    comparisonBadge("Larger", color: theme.accentPrimary)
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
                    Text("Size:")
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Spacer()
                    Text(ByteSizeFormatter.format(bytes))
                        .monospacedDigit()
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                }
                HStack {
                    Text("Modified:")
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
        let changedCount = previewItems.filter(\.isChanged).count
        let conflictCount = previewItems.filter { $0.hasConflict || $0.validationError != nil }.count
        let canApply = changedCount > 0 && conflictCount == 0 && !isApplying && !isCalculatingPreview

        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Batch Rename (\(request.items.count) items)")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Text("Multi-rule pipeline with live Before → After diff and collision safety")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
                Spacer()
                Menu {
                    ForEach(RuleKind.allCases) { kind in
                        Button("Add \(kind.rawValue)") {
                            editableRules.append(EditableRule(kind: kind))
                        }
                    }
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
            }

            // Pipeline Rules List
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($editableRules) { $rule in
                        ruleEditorCard(rule: $rule, theme: theme)
                    }
                }
            }
            .frame(maxHeight: 200)

            // Live Diff Preview Table
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("BEFORE")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("AFTER")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("STATUS")
                        .frame(width: 90, alignment: .trailing)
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
                                        Text(err)
                                            .foregroundStyle(theme.statusDestructive.swiftUIColor)
                                    } else if preview.hasConflict {
                                        Text("Collision")
                                            .foregroundStyle(theme.statusDestructive.swiftUIColor)
                                    } else if preview.isChanged {
                                        Text("Ready")
                                            .foregroundStyle(theme.statusGitAdded.swiftUIColor)
                                    } else {
                                        Text("Unchanged")
                                            .foregroundStyle(theme.textTertiary.swiftUIColor)
                                    }
                                }
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 90, alignment: .trailing)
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
                Text("\(changedCount) of \(previewItems.count) items will be renamed")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                if conflictCount > 0 {
                    Text("• \(conflictCount) conflict\(conflictCount == 1 ? "" : "s") detected")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(theme.statusDestructive.swiftUIColor)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Apply Rename") {
                    applyBatchRename()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)
                .disabled(!canApply)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
        .background(theme.surfaceElevated.swiftUIColor)
        .task(id: editableRules) {
            await refreshPreview()
        }
    }

    @ViewBuilder
    private func ruleEditorCard(rule: Binding<EditableRule>, theme: ThemePalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("", isOn: rule.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.checkbox)

                Picker("Rule", selection: rule.kind) {
                    ForEach(RuleKind.allCases) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(width: 170)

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
                }
            }

            switch rule.wrappedValue.kind {
            case .findReplace:
                HStack(spacing: 8) {
                    TextField("Find…", text: rule.findText)
                        .textFieldStyle(.roundedBorder)
                    TextField("Replace with…", text: rule.replaceText)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Regex", isOn: rule.useRegex)
                    Toggle("Ignore Case", isOn: rule.caseInsensitive)
                    Picker("", selection: rule.scope) {
                        Text("Stem").tag(RenameTargetScope.stemOnly)
                        Text("Full").tag(RenameTargetScope.fullName)
                        Text("Ext").tag(RenameTargetScope.extensionOnly)
                    }
                    .frame(width: 80)
                }

            case .prefixSuffix:
                HStack(spacing: 8) {
                    TextField("Prefix…", text: rule.prefixText)
                        .textFieldStyle(.roundedBorder)
                    TextField("Suffix…", text: rule.suffixText)
                        .textFieldStyle(.roundedBorder)
                    Picker("", selection: rule.scope) {
                        Text("Stem").tag(RenameTargetScope.stemOnly)
                        Text("Full").tag(RenameTargetScope.fullName)
                    }
                    .frame(width: 90)
                }

            case .sequence:
                HStack(spacing: 8) {
                    Stepper("Start: \(rule.wrappedValue.seqStart)", value: rule.seqStart, in: 0...99999)
                    Stepper("Step: \(rule.wrappedValue.seqStep)", value: rule.seqStep, in: 1...100)
                    Stepper("Digits: \(rule.wrappedValue.seqDigits)", value: rule.seqDigits, in: 1...6)
                    TextField("Sep", text: rule.seqSeparator)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 52)
                    Picker("", selection: rule.seqPosition) {
                        Text("Suffix").tag(SequencePosition.suffix)
                        Text("Prefix").tag(SequencePosition.prefix)
                        Text("Replace").tag(SequencePosition.replaceStem)
                    }
                    .frame(width: 95)
                }
                .font(.system(size: 12).monospacedDigit())

            case .caseTransform:
                HStack(spacing: 8) {
                    Picker("Transform", selection: rule.caseTransform) {
                        Text("lowercase").tag(CaseTransform.lowercase)
                        Text("UPPERCASE").tag(CaseTransform.uppercase)
                        Text("Title Case").tag(CaseTransform.titleCase)
                        Text("snake_case").tag(CaseTransform.snakeCase)
                        Text("kebab-case").tag(CaseTransform.kebabCase)
                    }
                    Picker("Scope", selection: rule.scope) {
                        Text("Stem").tag(RenameTargetScope.stemOnly)
                        Text("Full Name").tag(RenameTargetScope.fullName)
                        Text("Extension").tag(RenameTargetScope.extensionOnly)
                    }
                    .frame(width: 140)
                }

            case .changeExtension:
                HStack(spacing: 8) {
                    Text("New Extension:")
                        .font(.system(size: 12))
                    TextField("e.g. md, swift, txt", text: rule.newExtension)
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

    private func applyBatchRename() {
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
                viewModel.showTransientStatus("Batch renamed \(renamedURLs.count) items")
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
        _isFolder = ViewState(initialValue: request.isFolder)
        _selectedTemplate = ViewState(initialValue: initialTpl)
        _itemName = ViewState(initialValue: request.isFolder ? "Untitled Folder" : initialTpl.defaultFilename)
    }

    public var body: some View {
        let theme = viewModel.theme

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(isFolder ? "Create New Folder" : "New File from Template")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Spacer()
                Picker("", selection: $isFolder) {
                    Text("Folder").tag(true)
                    Text("File").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                .onChange(of: isFolder) { _, folderMode in
                    itemName = folderMode ? "Untitled Folder" : selectedTemplate.defaultFilename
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
                                    Text(tpl.displayName)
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
                Text("Name in \(request.directoryURL.path)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textSecondary.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.middle)

                TextField("Enter name…", text: $itemName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(isFolder ? "Create Folder" : "Create File") {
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

    public init(request: FileInfoRequest, viewModel: WorkspaceViewModel) {
        self.request = request
        self.viewModel = viewModel
        self._currentItems = ViewState(initialValue: request.items)
    }

    public var body: some View {
        let theme = viewModel.theme
        let primary = request.items[0]
        let totalLogical = request.items.reduce(Int64(0)) { $0 + $1.size }
        let totalAllocated = request.items.reduce(Int64(0)) { $0 + $1.allocatedSize }

        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: primary.isDirectory ? "folder.fill" : "doc.text.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(theme.accentPrimary.swiftUIColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(request.items.count == 1 ? primary.name : "\(request.items.count) Selected Items")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Text(request.items.count == 1 ? primary.kindDescription : "Multiple Items Summary")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary.swiftUIColor)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Metadata Grid
                    VStack(alignment: .leading, spacing: 6) {
                        infoRow("POSIX Path", value: primary.url.path, mono: true, theme: theme) {
                            viewModel.copyPOSIXPaths(request.items.map(\.url))
                        }
                        infoRow(
                            "Logical Size",
                            value: "\(ByteSizeFormatter.format(totalLogical)) (\(totalLogical) bytes)",
                            mono: true,
                            theme: theme
                        )
                        infoRow(
                            "Allocated Disk",
                            value: "\(ByteSizeFormatter.format(totalAllocated)) (\(totalAllocated) bytes)",
                            mono: true,
                            theme: theme
                        )
                        if request.items.count == 1 {
                            infoRow("Modified", value: Self.dateFormatter.string(from: primary.modificationDate), mono: false, theme: theme)
                            infoRow("Created", value: Self.dateFormatter.string(from: primary.creationDate), mono: false, theme: theme)
                            infoRow("Inode", value: "\(primary.inode)", mono: true, theme: theme)
                        }
                    }

                    Divider()

                    // Finder Color Tags Editor (Preserves each item's own existing/custom tags!)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("FINDER COLOR TAGS")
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
                                                .strokeBorder(Color.white, lineWidth: allHaveColor ? 2 : (someHaveColor ? 1 : 0))
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(color.displayName)
                            }
                        }
                    }

                    // POSIX Permissions Editor (Single Item)
                    if request.items.count == 1 {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("POSIX PERMISSIONS")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.textTertiary.swiftUIColor)

                            HStack(spacing: 10) {
                                Text("Octal:")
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

                                    Button("Apply chmod") {
                                        Task {
                                            do {
                                                try await viewModel.services.fileOperations.setPermissions(
                                                    parsedMode,
                                                    for: primary.url
                                                )
                                                viewModel.reloadDirectory(preserveSelection: true)
                                                viewModel.showTransientStatus("Updated permissions to \(posixOctalDraft)")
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
                            Text("CRYPTOGRAPHIC CHECKSUMS")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.textTertiary.swiftUIColor)

                            HStack(spacing: 8) {
                                Picker("Algorithm", selection: $selectedAlgorithm) {
                                    ForEach(ChecksumAlgorithm.allCases) { alg in
                                        Text(alg.rawValue).tag(alg)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 120)

                                Button(isComputingChecksum ? "Computing…" : "Compute Digest") {
                                    computeDigest(for: primary.url)
                                }
                                .disabled(isComputingChecksum)

                                if let res = checksumResult {
                                    Button("Copy Digest") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(res.hexDigest, forType: .string)
                                        viewModel.showTransientStatus("Copied \(res.algorithm.rawValue) digest")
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
                                Text("ARCHIVE PEEK")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                                Spacer()
                                Button("Peek Contents") {
                                    peekArchive(at: primary.url)
                                }
                                Button("Extract Here") {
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
                Button("Copy", action: copyAction)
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

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "trash.slash.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(theme.statusDestructive.swiftUIColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Permanently Delete \(request.urls.count) Item\(request.urls.count == 1 ? "" : "s")?")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.textPrimary.swiftUIColor)
                    Text("Total size: \(ByteSizeFormatter.format(request.totalBytes)) • This bypasses Trash and cannot be undone.")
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
                    Text("…and \(request.urls.count - 6) more")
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
                Button("Cancel") {
                    viewModel.permanentDeleteRequest = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Move to Trash Instead") {
                    let targets = request.urls
                    viewModel.permanentDeleteRequest = nil
                    dismiss()
                    viewModel.moveToTrash(targets)
                }

                Button("Delete Permanently", role: .destructive) {
                    viewModel.confirmPermanentDelete(request.urls)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.statusDestructive.swiftUIColor)
            }
        }
        .padding(20)
        .frame(width: 480)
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
        let canUndo = viewModel.operationHistory.contains { $0.isUndoable && !$0.wasUndone }

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Footprints History")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Spacer()
                Button("Undo Last (⌘Z)") {
                    viewModel.undoLastOperation()
                }
                .controlSize(.small)
                .disabled(!canUndo)
            }
            .padding(12)

            Divider()

            if viewModel.operationHistory.isEmpty {
                Text("No file operations recorded in this session yet.")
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
                                    Text("Undone")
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
                    Label("Clean .DS_Store in Folder", systemImage: "sparkles")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.textSecondary.swiftUIColor)
                Spacer()
            }
            .padding(10)
        }
        .frame(width: 330)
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

        HStack(spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(theme.accentPrimary.swiftUIColor)

            Text(record.summary)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textPrimary.swiftUIColor)
                .lineLimit(1)

            Button("Undo ⌘Z") {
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

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.kind.rawValue.capitalized)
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

        VStack(alignment: .leading, spacing: 12) {
            Text("Save Multi-Pane Workspace")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textPrimary.swiftUIColor)

            Text("Saves current \(viewModel.layout.displayName) layout, all open tabs, and Sync Browsing state.")
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary.swiftUIColor)

            TextField("Workspace name (e.g. Swift Build + Docs)…", text: $workspaceName)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Workspace") {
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
        .frame(width: 420)
        .background(theme.surfaceElevated.swiftUIColor)
    }
}

// MARK: - 7. Settings & macOS Finder Replacement Control Center Sheet (`Cmd+,`)

public struct SettingsSheetView: View {
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    enum SettingsSection: String, CaseIterable, Identifiable {
        case appearance = "Appearance & Density"
        case behavior = "Sorting & Tools"
        case finderReplacement = "Finder Replacement"

        var id: String { rawValue }
    }

    @ViewState private var selectedSection: SettingsSection = .finderReplacement

    public init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let theme = viewModel.theme

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("FinderPlus Settings")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.textPrimary.swiftUIColor)
                Spacer()
                Picker("", selection: $selectedSection) {
                    ForEach(SettingsSection.allCases) { sec in
                        Text(sec.rawValue).tag(sec)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 420)
            }

            Divider()

            ScrollView {
                switch selectedSection {
                case .appearance:
                    appearanceSettingsPane(theme: theme)
                case .behavior:
                    behaviorAndToolsPane(theme: theme)
                case .finderReplacement:
                    finderReplacementControlCenterPane(theme: theme)
                }
            }
            .frame(height: 390)

            Divider()

            HStack {
                Text("Zero .DS_Store Guarantee — preferences stored in ~/Library/Application Support/FinderPlus/")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary.swiftUIColor)
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 650)
        .background(theme.surfaceElevated.swiftUIColor)
        .onAppear {
            viewModel.refreshFinderReplacementStatus()
        }
    }

    @ViewBuilder
    private func appearanceSettingsPane(theme: ThemePalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Theme & 120Hz Row Density") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Theme Palette", selection: $viewModel.settings.appearanceMode) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Picker("Table Row Density", selection: $viewModel.settings.rowDensity) {
                        ForEach(RowDensity.allCases) { density in
                            Text(density.displayName).tag(density)
                        }
                    }

                    Picker("Default View Mode", selection: $viewModel.settings.defaultViewMode) {
                        ForEach(ViewMode.allCases) { vm in
                            Text(vm.displayName).tag(vm)
                        }
                    }

                    Picker("Default Launch Layout", selection: $viewModel.settings.defaultPaneLayout) {
                        ForEach(PaneLayout.allCases) { pl in
                            Text(pl.displayName).tag(pl)
                        }
                    }

                    Toggle("Show Subtle Alternating Table Row Stripes", isOn: $viewModel.settings.showAlternatingRowStripes)
                }
                .padding(8)
            }

            GroupBox("Inline Folder Sizing & Git Metadata") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Calculate Recursive Folder Sizes Automatically", isOn: $viewModel.settings.calculateFolderSizesAutomatically)
                    Toggle("Show Proportional Inline Folder Size Bars", isOn: $viewModel.settings.showInlineFolderSizeBars)
                    Toggle("Use Logarithmic Scale for Folder Size Bars", isOn: $viewModel.settings.logarithmicFolderSizeBars)
                    Toggle("Show Inline Git Repository Status Badges", isOn: $viewModel.settings.showGitStatusBadges)
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private func behaviorAndToolsPane(theme: ThemePalette) -> some View {
        let terminals = viewModel.detectedApps.filter { $0.category == .terminal }
        let editors = viewModel.detectedApps.filter { $0.category == .editor || $0.category == .ide }

        VStack(alignment: .leading, spacing: 14) {
            GroupBox("Sorting & Ergonomics") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Folders Always on Top (Ascending & Descending)", isOn: $viewModel.settings.foldersAlwaysOnTop)
                    Toggle("Natural Numeric Sorting (file2 < file10)", isOn: $viewModel.settings.naturalNumericSorting)
                    Toggle("Show Hidden Dotfiles (.git, .env)", isOn: $viewModel.settings.showHiddenFiles)
                    Toggle("Treat .app / .bundle Packages as Files", isOn: $viewModel.settings.treatPackagesAsFiles)
                    Toggle("Confirm Permanent Delete (⌥⌘⌫)", isOn: $viewModel.settings.confirmPermanentDelete)
                    Toggle("Strip .DS_Store Entries Automatically When Creating Archives", isOn: $viewModel.settings.stripDSStoreWhenArchiving)
                }
                .padding(8)
            }

            GroupBox("Default Developer Tools & System Helpers") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Default Terminal (⇧⌘M)", selection: $viewModel.settings.preferredTerminalAppID) {
                        ForEach(terminals) { app in
                            Text(app.name).tag(app.id)
                        }
                        if terminals.isEmpty {
                            Text("Apple Terminal").tag("com.apple.Terminal")
                        }
                    }

                    Picker("Default Code Editor (⇧⌘E)", selection: $viewModel.settings.preferredEditorAppID) {
                        ForEach(editors) { app in
                            Text(app.name).tag(app.id)
                        }
                        if editors.isEmpty {
                            Text("Antigravity").tag("com.google.antigravity")
                        }
                    }

                    Toggle("Enable Menu Bar Quick-Access Icon", isOn: $viewModel.settings.enableMenuBarHelper)
                    Toggle("Enable Global Summon Hotkey (⌥⌘Space)", isOn: $viewModel.settings.enableGlobalSummonHotkey)
                }
                .padding(8)
            }
        }
    }

    @ViewBuilder
    private func finderReplacementControlCenterPane(theme: ThemePalette) -> some View {
        let status = viewModel.finderReplacementStatus

        VStack(alignment: .leading, spacing: 14) {
            // Live Status Badges Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("macOS FINDER REPLACEMENT CONTROL CENTER")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textTertiary.swiftUIColor)
                    Spacer()
                    Text(status.isFullyActive ? "ACTIVE DEFAULT" : "STANDARD MODE")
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
                    title: "NSFileViewer (“Reveal in Finder” target)",
                    badge: status.isNSFileViewerActive
                        ? "com.finderplus.app ●"
                        : (status.currentNSFileViewer ?? "com.apple.finder"),
                    isActive: status.isNSFileViewerActive,
                    theme: theme
                )

                statusBadgeRow(
                    title: "LaunchServices public.folder Default Handler",
                    badge: status.isDefaultFolderHandler
                        ? "com.finderplus.app ●"
                        : (status.currentFolderHandlerBundleID ?? "com.apple.finder"),
                    isActive: status.isDefaultFolderHandler,
                    theme: theme
                )

                statusBadgeRow(
                    title: "CLI Launcher (fp)",
                    badge: status.installedCLIPaths.isEmpty
                        ? "Not Installed"
                        : status.installedCLIPaths.map(\.path).joined(separator: ", "),
                    isActive: !status.installedCLIPaths.isEmpty,
                    theme: theme
                )

                statusBadgeRow(
                    title: "Pre-Activation Rollback Snapshot",
                    badge: status.hasBackupSnapshot ? "Saved & Protected" : "Captured Automatically on Activation",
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
                Toggle("Allow Quitting Apple Finder (adds Quit menu item to com.apple.finder)", isOn: $viewModel.settings.allowQuittingAppleFinder)
                Toggle("Hide Apple Finder Desktop Icons (Clean Wallpaper Mode — reversible)", isOn: $viewModel.settings.hideAppleFinderDesktopIcons)
            }
            .font(.system(size: 12.5))

            // Primary Activation & 1-Click Rollback Actions
            HStack(spacing: 10) {
                Button {
                    viewModel.activateAsDefaultFileManager()
                } label: {
                    Label("Set FinderPlus as Default File Manager", systemImage: "checkmark.seal.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.accentPrimary.swiftUIColor)

                Button {
                    viewModel.installCLILauncherOnly()
                } label: {
                    Label("Install fp CLI", systemImage: "terminal")
                }

                Spacer()

                Button(role: .destructive) {
                    viewModel.restoreAppleFinder()
                } label: {
                    Label("Restore Apple Finder", systemImage: "arrow.counterclockwise.circle.fill")
                }
                .buttonStyle(.bordered)
            }

            Text("100% SIP-Safe User-Space Integration: Never modifies /System or SIP. You can also roll back anytime from Terminal via `fp --restore-finder` or `./scripts/restore-apple-finder.sh`.")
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
