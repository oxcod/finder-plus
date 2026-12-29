import Foundation
import Darwin
import FinderPlusCore

/// Archive browsing, smart anti-tarbomb & zip-slip-hardened extraction, and atomic zero-`.DS_Store` compression service.
/// Supports `.zip`, `.tar.gz`/`.tgz`, `.tar.xz`/`.txz`, `.tar.zst`, `.tar.bz2`/`.tbz2`, `.tar`, `.7z`, and `.rar`.
public struct ArchiveService: ArchiveServiceProtocol, Sendable {
    public enum DetectedKind: String, Sendable, Equatable {
        case zip
        case tarGz
        case tarXz
        case tarZst
        case tarBz2
        case tar
        case sevenZip
        case rar

        static func detect(from url: URL) -> DetectedKind? {
            let lower = url.lastPathComponent.lowercased()
            if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") {
                return .tarGz
            }
            if lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz") {
                return .tarXz
            }
            if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") {
                return .tarZst
            }
            if lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tbz2") {
                return .tarBz2
            }
            let ext = url.pathExtension.lowercased()
            switch ext {
            case "zip", "jar", "war", "ipa":
                return .zip
            case "tar":
                return .tar
            case "gz":
                return .tarGz
            case "xz":
                return .tarXz
            case "zst":
                return .tarZst
            case "bz2":
                return .tarBz2
            case "7z":
                return .sevenZip
            case "rar":
                return .rar
            default:
                return nil
            }
        }
    }

    public init() {}

    public func isSupportedArchive(_ url: URL) -> Bool {
        DetectedKind.detect(from: url) != nil
    }

    // MARK: - List Contents

    public func listContents(of archiveURL: URL) async throws -> [ArchiveEntry] {
        let target = archiveURL.standardizedFileURL
        guard POSIXFileHelpers.existsNoFollow(at: target) else {
            throw FinderPlusError.itemNotFound(target)
        }
        guard let kind = DetectedKind.detect(from: target) else {
            throw FinderPlusError.unsupportedArchiveFormat(target)
        }

        switch kind {
        case .zip:
            let output = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/unzip"),
                arguments: ["-Z", "-l", "-T", "--", target.path]
            )
            guard output.terminationStatus == 0 else {
                throw FinderPlusError.archiveOperationFailed(
                    output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "unzip failed with exit status \(output.terminationStatus)"
                        : output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            return Self.parseUnzipListOutput(output.stdoutString)

        case .tar, .tarGz, .tarXz, .tarZst, .tarBz2:
            return try await listViaBSDTar(target)

        case .sevenZip, .rar:
            if let sevenZipBin = Self.findWorking7zBinary(),
               let out = try? await ProcessRunner.run(
                   executableURL: sevenZipBin,
                   arguments: ["l", "-slt", "-ba", "--", target.path]
               ),
               out.terminationStatus == 0,
               out.terminationReason == .exit {
                let parsed = Self.parse7zSltOutput(out.stdoutString)
                if !parsed.isEmpty {
                    return parsed
                }
            }
            return try await listViaBSDTar(target)
        }
    }

    private func listViaBSDTar(_ archiveURL: URL) async throws -> [ArchiveEntry] {
        let output = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-tvf", archiveURL.path]
        )
        guard output.terminationStatus == 0 else {
            throw FinderPlusError.archiveOperationFailed(
                output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "tar listing failed with status \(output.terminationStatus)"
                    : output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return Self.parseTarListOutput(output.stdoutString)
    }

    // MARK: - Smart Anti-Tarbomb & Zip-Slip-Safe Extraction

    public func extractArchive(
        at archiveURL: URL,
        to destinationDirectory: URL,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let source = archiveURL.standardizedFileURL
        guard POSIXFileHelpers.existsNoFollow(at: source) else {
            throw FinderPlusError.itemNotFound(source)
        }
        guard let kind = DetectedKind.detect(from: source) else {
            throw FinderPlusError.unsupportedArchiveFormat(source)
        }

        let dstDir = destinationDirectory.standardizedFileURL
        guard FileManager.default.fileExists(atPath: dstDir.path) else {
            throw FinderPlusError.itemNotFound(dstDir)
        }

        progressHandler?(0.05)

        // Pre-flight entry path traversal audit (`..` or absolute `/` paths rejected before touching disk!):
        let listedEntries = try await listContents(of: source)
        for entry in listedEntries {
            try Self.validateSafeArchiveEntryPath(entry.path)
        }

        let fm = FileManager.default
        let stageDir = try await unpackIntoFreshStage(archiveURL: source, kind: kind, parentDirectory: dstDir)
        defer {
            try? fm.removeItem(at: stageDir)
        }

        // Post-unpack symlink escape audit (blocks two-step symlink traversal outside `stageDir`!):
        try Self.validateExtractedTreeContainsNoEscapingSymlinks(in: stageDir)

        progressHandler?(0.85)

        let macosxDir = stageDir.appendingPathComponent("__MACOSX", isDirectory: true)
        if POSIXFileHelpers.existsNoFollow(at: macosxDir) {
            try? fm.removeItem(at: macosxDir)
        }
        let stageDSStore = stageDir.appendingPathComponent(".DS_Store")
        if POSIXFileHelpers.existsNoFollow(at: stageDSStore) {
            try? fm.removeItem(at: stageDSStore)
        }

        let topEntries = (try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil, options: []))?
            .map(\.standardizedFileURL)
            .filter { $0.lastPathComponent != ".DS_Store" && $0.lastPathComponent != "__MACOSX" }
            ?? []

        let finalURL: URL
        if topEntries.count == 1 {
            let singleItem = topEntries[0]
            let singleStat = POSIXFileHelpers.lstatInfo(at: singleItem)
            if singleStat?.isSymlink == true {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe top-level symlink \"\(singleItem.lastPathComponent)\" in single-entry archive"
                )
            }
            let isDir = singleStat?.isDirectory ?? false
            if isDir {
                // Critical containment check BEFORE flattening 1 level upward into `destinationDirectory`:
                // every relative symlink inside `singleItem` (e.g. `../sibling`) must resolve strictly inside
                // `singleItem` itself — not merely inside `stageDir`!
                try Self.validateExtractedTreeContainsNoEscapingSymlinks(in: singleItem)
            }
            let candidateTarget = dstDir.appendingPathComponent(singleItem.lastPathComponent, isDirectory: isDir).standardizedFileURL
            let disambiguatedTarget = POSIXFileHelpers.disambiguatedKeepBothURL(for: candidateTarget)
            do {
                try fm.moveItem(at: singleItem, to: disambiguatedTarget)
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: disambiguatedTarget)
            }
            finalURL = disambiguatedTarget
        } else {
            let stem = Self.cleanArchiveStem(for: source)
            let wrapperCandidate = dstDir.appendingPathComponent(stem, isDirectory: true).standardizedFileURL
            let disambiguatedWrapper = POSIXFileHelpers.disambiguatedKeepBothURL(for: wrapperCandidate)
            do {
                try fm.moveItem(at: stageDir, to: disambiguatedWrapper)
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: disambiguatedWrapper)
            }
            finalURL = disambiguatedWrapper
        }

        progressHandler?(1.0)
        return finalURL
    }

    private func unpackIntoFreshStage(
        archiveURL: URL,
        kind: DetectedKind,
        parentDirectory: URL
    ) async throws -> URL {
        let fm = FileManager.default
        func makeCleanStage() throws -> URL {
            let dir = parentDirectory.appendingPathComponent(".fp-extract-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        switch kind {
        case .zip:
            let stage1 = try makeCleanStage()
            let dittoOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: ["-x", "-k", "--", archiveURL.path, stage1.path]
            )
            if dittoOut.terminationStatus == 0 {
                return stage1
            }
            try? fm.removeItem(at: stage1)

            // Fresh staging directory for `unzip` fallback so failed `ditto` partial files never pollute output!
            let stage2 = try makeCleanStage()
            let unzipOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/unzip"),
                arguments: ["-q", archiveURL.path, "-d", stage2.path]
            )
            guard unzipOut.terminationStatus == 0 else {
                try? fm.removeItem(at: stage2)
                throw FinderPlusError.archiveOperationFailed(unzipOut.stderrString)
            }
            return stage2

        case .tar, .tarGz, .tarXz, .tarZst, .tarBz2:
            let stage = try makeCleanStage()
            let tarOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xf", archiveURL.path, "-C", stage.path]
            )
            guard tarOut.terminationStatus == 0 else {
                try? fm.removeItem(at: stage)
                throw FinderPlusError.archiveOperationFailed(tarOut.stderrString)
            }
            return stage

        case .sevenZip, .rar:
            if let unarBin = Self.findWorkingUnarBinary() {
                let stageUnar = try makeCleanStage()
                if let unarOut = try? await ProcessRunner.run(
                    executableURL: unarBin,
                    arguments: ["-quiet", "-force-overwrite", "-no-directory", "-output-directory", stageUnar.path, "--", archiveURL.path]
                ), unarOut.terminationStatus == 0, unarOut.terminationReason == .exit {
                    return stageUnar
                }
                try? fm.removeItem(at: stageUnar)
            }

            if let sevenZipBin = Self.findWorking7zBinary() {
                let stage7z = try makeCleanStage()
                if let szOut = try? await ProcessRunner.run(
                    executableURL: sevenZipBin,
                    arguments: ["x", "-y", "-o\(stage7z.path)", "--", archiveURL.path]
                ), szOut.terminationStatus == 0, szOut.terminationReason == .exit {
                    return stage7z
                }
                try? fm.removeItem(at: stage7z)
            }

            let stageTar = try makeCleanStage()
            let tarOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xf", archiveURL.path, "-C", stageTar.path]
            )
            guard tarOut.terminationStatus == 0 else {
                try? fm.removeItem(at: stageTar)
                throw FinderPlusError.archiveOperationFailed(
                    tarOut.stderrString.isEmpty
                        ? "Failed to extract \(archiveURL.lastPathComponent)"
                        : tarOut.stderrString
                )
            }
            return stageTar
        }
    }

    static func validateSafeArchiveEntryPath(_ rawPath: String) throws {
        if rawPath.hasPrefix("/") {
            throw FinderPlusError.archiveOperationFailed("Blocked unsafe absolute archive entry path: \(rawPath)")
        }
        // On POSIX/macOS, `/` is the sole directory separator (`\` is a literal filename character).
        for segment in rawPath.split(separator: "/", omittingEmptySubsequences: false) {
            if segment == ".." {
                throw FinderPlusError.archiveOperationFailed("Blocked unsafe parent-traversal archive entry: \(rawPath)")
            }
        }
    }

    static func validateExtractedTreeContainsNoEscapingSymlinks(in containmentRootDir: URL) throws {
        let canonicalRoot = containmentRootDir.resolvingSymlinksInPath().standardizedFileURL
        let allowedPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let fm = FileManager.default

        func isContained(_ path: String) -> Bool {
            path == canonicalRoot.path || path.hasPrefix(allowedPrefix)
        }

        // O(N) memoized symlink resolution + active-stack cycle detection + bounded 64-hop POSIX MAXSYMLINKS cap
        // (prevents both exponential O(2^K) symlink DAG blowup and stack overflow on deep linear acyclic chains).
        let maxSymlinkHops = 64
        var resolvedLinkCache: [String: (url: URL, hops: Int)] = [:]
        var currentlyResolving: Set<String> = []

        func resolveSymlinkNode(at symlinkURL: URL, depth: Int) throws -> (url: URL, hops: Int) {
            if depth > maxSymlinkHops {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked symlink chain \"\(symlinkURL.lastPathComponent)\" exceeding maximum link depth (\(maxSymlinkHops))"
                )
            }
            let linkKey = symlinkURL.standardizedFileURL.path
            if let cached = resolvedLinkCache[linkKey] {
                if depth + cached.hops - 1 > maxSymlinkHops {
                    throw FinderPlusError.archiveOperationFailed(
                        "Blocked symlink chain \"\(symlinkURL.lastPathComponent)\" exceeding maximum link depth (\(maxSymlinkHops))"
                    )
                }
                return cached
            }
            if currentlyResolving.contains(linkKey) {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked cyclic symlink \"\(symlinkURL.lastPathComponent)\""
                )
            }
            currentlyResolving.insert(linkKey)
            defer { currentlyResolving.remove(linkKey) }

            let rawTarget = try fm.destinationOfSymbolicLink(atPath: symlinkURL.path)
            let baseDir = symlinkURL.deletingLastPathComponent().standardizedFileURL
            let (resolvedURL, childMaxHops) = try resolveTargetPath(
                rawTarget,
                fromDirectory: baseDir,
                linkName: symlinkURL.lastPathComponent,
                depth: depth
            )
            let result = (url: resolvedURL, hops: 1 + childMaxHops)
            resolvedLinkCache[linkKey] = result
            return result
        }

        func resolveTargetPath(
            _ rawTarget: String,
            fromDirectory baseDir: URL,
            linkName: String,
            depth: Int
        ) throws -> (url: URL, maxChildHops: Int) {
            // Strictly POSIX: only leading `/` is absolute; `\` is a literal filename character on macOS/Darwin!
            if rawTarget.hasPrefix("/") {
                let absURL = URL(fileURLWithPath: rawTarget).standardizedFileURL
                guard isContained(absURL.path) else {
                    throw FinderPlusError.archiveOperationFailed(
                        "Blocked unsafe symlink \"\(linkName)\" escaping extraction directory"
                    )
                }
                return (absURL, 0)
            }

            var cursor = baseDir.standardizedFileURL
            guard isContained(cursor.path) else {
                throw FinderPlusError.archiveOperationFailed(
                    "Blocked unsafe symlink \"\(linkName)\" escaping extraction directory"
                )
            }

            var maxNestedHops = 0

            // Split strictly on POSIX `/` (never convert `\` to `/`, otherwise a literal folder `a\b` followed by `../..`
            // would be miscounted as 2 levels down instead of 1!).
            for segment in rawTarget.split(separator: "/", omittingEmptySubsequences: true) {
                if segment == "." {
                    continue
                } else if segment == ".." {
                    cursor = cursor.deletingLastPathComponent().standardizedFileURL
                    guard isContained(cursor.path) else {
                        throw FinderPlusError.archiveOperationFailed(
                            "Blocked unsafe symlink \"\(linkName)\" escaping extraction root via '..'"
                        )
                    }
                } else {
                    let nextURL = cursor.appendingPathComponent(String(segment))
                    if let nextStat = POSIXFileHelpers.lstatInfo(at: nextURL), nextStat.isSymlink {
                        let nested = try resolveSymlinkNode(at: nextURL, depth: depth + 1)
                        cursor = nested.url
                        if nested.hops > maxNestedHops {
                            maxNestedHops = nested.hops
                        }
                    } else {
                        cursor = nextURL.standardizedFileURL
                    }
                    guard isContained(cursor.path) else {
                        throw FinderPlusError.archiveOperationFailed(
                            "Blocked unsafe symlink \"\(linkName)\" escaping extraction directory"
                        )
                    }
                }
            }
            return (cursor, maxNestedHops)
        }

        guard let enumerator = fm.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }

        while let itemURL = enumerator.nextObject() as? URL {
            guard let st = POSIXFileHelpers.lstatInfo(at: itemURL) else { continue }
            if st.isSymlink {
                enumerator.skipDescendants()
                _ = try resolveSymlinkNode(at: itemURL, depth: 1)
            }
        }
    }

    // MARK: - Atomic Create Archive (Zero-.DS_Store, Option-Injection Safe, Multi-Parent Recursive Staging)

    public func createArchive(
        from sourceURLs: [URL],
        destinationArchiveURL: URL,
        format: ArchiveFormat,
        stripDSStore: Bool,
        progressHandler: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard !sourceURLs.isEmpty else {
            throw FinderPlusError.archiveOperationFailed("Cannot create archive from empty source selection")
        }

        let dstArchive = destinationArchiveURL.standardizedFileURL
        let canonicalDst = dstArchive.resolvingSymlinksInPath().standardizedFileURL

        // Reject if `dstArchive` already exists and is a directory!
        if let existingDstStat = POSIXFileHelpers.lstatInfo(at: dstArchive),
           existingDstStat.isDirectory && !existingDstStat.isSymlink {
            throw FinderPlusError.destinationAlreadyExists(dstArchive)
        }

        let standardizedSources = sourceURLs.map(\.standardizedFileURL)
        for src in standardizedSources {
            guard let srcStat = POSIXFileHelpers.lstatInfo(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
            let canonicalSrc = src.resolvingSymlinksInPath().standardizedFileURL
            if canonicalDst.path == canonicalSrc.path {
                throw FinderPlusError.archiveOperationFailed(
                    "Destination archive cannot overwrite source item \"\(src.lastPathComponent)\""
                )
            }
            if srcStat.isDirectory && !srcStat.isSymlink {
                let srcPrefix = canonicalSrc.path.hasSuffix("/") ? canonicalSrc.path : canonicalSrc.path + "/"
                if canonicalDst.path.hasPrefix(srcPrefix) {
                    throw FinderPlusError.archiveOperationFailed(
                        "Destination archive cannot be placed inside source folder \"\(src.lastPathComponent)\""
                    )
                }
            }
        }

        let dstParent = dstArchive.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dstParent, withIntermediateDirectories: true)

        progressHandler?(0.05)

        let uniqueParents = Set(standardizedSources.map { $0.deletingLastPathComponent().path })
        let fm = FileManager.default

        var tempStageRoot: URL?
        defer {
            if let tempStageRoot {
                try? fm.removeItem(at: tempStageRoot)
            }
        }

        let workingParent: URL
        let relativeNames: [String]

        if uniqueParents.count == 1 {
            workingParent = standardizedSources[0].deletingLastPathComponent()
            relativeNames = standardizedSources.map(\.lastPathComponent)
        } else {
            let stage = fm.temporaryDirectory.appendingPathComponent("fp-archive-stage-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            tempStageRoot = stage
            var names: [String] = []
            for src in standardizedSources {
                let srcStat = POSIXFileHelpers.lstatInfo(at: src)
                let isDir = (srcStat?.isDirectory ?? false) && !(srcStat?.isSymlink ?? false)
                let candidate = stage.appendingPathComponent(src.lastPathComponent, isDirectory: isDir)
                let target = POSIXFileHelpers.disambiguatedKeepBothURL(for: candidate)
                // Pass `COPYFILE_RECURSIVE` for directories so multi-parent folder archives include all nested children!
                let cloneFlags = isDir
                    ? copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE)
                    : copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW)
                if Darwin.copyfile(src.path, target.path, nil, cloneFlags) != 0 {
                    try? fm.removeItem(at: target)
                    try fm.copyItem(at: src, to: target)
                }
                names.append(target.lastPathComponent)
            }
            workingParent = stage
            relativeNames = names
        }

        // Prefix every relative name with `./` so filenames starting with `-` or `@` are NEVER parsed as CLI options!
        let safeDotSlashNames = relativeNames.map { "./\($0)" }
        let extraEnv = stripDSStore ? ["COPYFILE_DISABLE": "1"] : [:]

        let isPlainTarDestination = dstArchive.pathExtension.lowercased() == "tar"
            && DetectedKind.detect(from: dstArchive) == .tar

        // Build into a unique sibling temp archive file FIRST (preserving any pre-existing `dstArchive` until success!).
        let suffix = isPlainTarDestination ? "tar" : format.fileExtension
        let tempArchiveURL = dstParent
            .appendingPathComponent(".fp-archive-\(UUID().uuidString).\(suffix)")
            .standardizedFileURL
        defer {
            if POSIXFileHelpers.existsNoFollow(at: tempArchiveURL) {
                _ = Darwin.unlink(tempArchiveURL.path)
            }
        }

        if isPlainTarDestination {
            try await createWithBSDTar(
                compressionFlags: [],
                destination: tempArchiveURL,
                workingParent: workingParent,
                dotSlashNames: safeDotSlashNames,
                stripDSStore: stripDSStore,
                extraEnv: extraEnv
            )
        } else {
            switch format {
            case .zip:
                var args = ["-r", "-y", "-q", tempArchiveURL.path] + safeDotSlashNames
                if stripDSStore {
                    args += ["-x", ".DS_Store", "*.DS_Store", "*/.DS_Store", "__MACOSX/*", "*/._*", "._*"]
                }
                let out = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/zip"),
                    arguments: args,
                    currentDirectoryURL: workingParent,
                    extraEnvironment: extraEnv
                )
                guard out.terminationStatus == 0 else {
                    throw FinderPlusError.archiveOperationFailed(out.stderrString)
                }

            case .tarGz:
                try await createWithBSDTar(
                    compressionFlags: ["-z"],
                    destination: tempArchiveURL,
                    workingParent: workingParent,
                    dotSlashNames: safeDotSlashNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )

            case .tarXz:
                try await createWithBSDTar(
                    compressionFlags: ["-J"],
                    destination: tempArchiveURL,
                    workingParent: workingParent,
                    dotSlashNames: safeDotSlashNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )

            case .tarZst:
                try await createWithBSDTar(
                    compressionFlags: ["--zstd"],
                    destination: tempArchiveURL,
                    workingParent: workingParent,
                    dotSlashNames: safeDotSlashNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )

            case .sevenZip:
                var succeededWith7z = false
                if let sevenZipBin = Self.findWorking7zBinary() {
                    var args = ["a", "-y"]
                    if stripDSStore {
                        args += ["-xr!.DS_Store", "-xr!__MACOSX"]
                    }
                    args += ["--", tempArchiveURL.path] + safeDotSlashNames
                    if let out = try? await ProcessRunner.run(
                        executableURL: sevenZipBin,
                        arguments: args,
                        currentDirectoryURL: workingParent,
                        extraEnvironment: extraEnv
                    ), out.terminationStatus == 0, out.terminationReason == .exit {
                        succeededWith7z = true
                    } else {
                        _ = Darwin.unlink(tempArchiveURL.path)
                    }
                }
                if !succeededWith7z {
                    try await createWithBSDTar(
                        compressionFlags: ["--format=7zip"],
                        destination: tempArchiveURL,
                        workingParent: workingParent,
                        dotSlashNames: safeDotSlashNames,
                        stripDSStore: stripDSStore,
                        extraEnv: extraEnv
                    )
                }
            }
        }

        guard POSIXFileHelpers.existsNoFollow(at: tempArchiveURL) else {
            throw FinderPlusError.archiveOperationFailed("Archiver produced no output file")
        }

        // Atomically replace/publish `dstArchive` ONLY after archive creation succeeded cleanly!
        if Darwin.rename(tempArchiveURL.path, dstArchive.path) != 0 {
            let err = errno
            throw FinderPlusError.archiveOperationFailed(
                "Failed to finalize archive at \(dstArchive.lastPathComponent): \(String(cString: strerror(err)))"
            )
        }

        progressHandler?(1.0)
        return dstArchive
    }

    private func createWithBSDTar(
        compressionFlags: [String],
        destination: URL,
        workingParent: URL,
        dotSlashNames: [String],
        stripDSStore: Bool,
        extraEnv: [String: String]
    ) async throws {
        var args = compressionFlags
        if stripDSStore {
            args += [
                "--exclude=.DS_Store",
                "--exclude=./.DS_Store",
                "--exclude=*/.DS_Store",
                "--exclude=__MACOSX",
                "--exclude=._*",
                "--exclude=*/._*"
            ]
        }
        args += ["-cf", destination.path, "-C", workingParent.path, "--"] + dotSlashNames

        let out = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: args,
            extraEnvironment: extraEnv
        )
        guard out.terminationStatus == 0 else {
            throw FinderPlusError.archiveOperationFailed(out.stderrString)
        }
    }

    // MARK: - Output Parsers (`unzip -Z -l`, `tar -tvf`, `keka7zz l -slt`)

    static func parseUnzipListOutput(_ raw: String) -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []

        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.dateFormat = "yyyyMMdd.HHmmss"

        let shortFormatter = DateFormatter()
        shortFormatter.locale = Locale(identifier: "en_US_POSIX")
        shortFormatter.dateFormat = "yy-MMM-dd HH:mm"

        for lineSub in raw.split(whereSeparator: \.isNewline) {
            let line = String(lineSub)
            guard let firstChar = line.first,
                  firstChar == "-" || firstChar == "d" || firstChar == "l" || firstChar == "?" else {
                continue
            }

            let scanner = LightweightTokenScanner(line)
            guard let perms = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let uncompStr = scanner.nextToken(),
                  let uncompSize = Int64(uncompStr),
                  let _ = scanner.nextToken(),
                  let compStr = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let dateOrTimestamp = scanner.nextToken() else {
                continue
            }

            let compSize = Int64(compStr)
            let modDate: Date?
            var entryPath: String

            if dateOrTimestamp.contains(".") && dateOrTimestamp.count >= 15 {
                modDate = isoFormatter.date(from: dateOrTimestamp)
                entryPath = scanner.remainingAfterSingleSpace()
            } else {
                guard let timeTok = scanner.nextToken() else { continue }
                modDate = shortFormatter.date(from: "\(dateOrTimestamp) \(timeTok)")
                entryPath = scanner.remainingAfterSingleSpace()
            }

            if entryPath.hasPrefix("./") {
                entryPath = String(entryPath.dropFirst(2))
            }
            guard !entryPath.isEmpty,
                  entryPath != ".",
                  !entryPath.hasPrefix("__MACOSX/") else {
                continue
            }

            let isDir = perms.hasPrefix("d") || entryPath.hasSuffix("/")
            entries.append(ArchiveEntry(
                path: entryPath,
                uncompressedSize: uncompSize,
                compressedSize: compSize,
                modificationDate: modDate,
                isDirectory: isDir
            ))
        }
        return entries
    }

    static func parseTarListOutput(_ raw: String) -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []

        for lineSub in raw.split(whereSeparator: \.isNewline) {
            let line = String(lineSub)
            guard let firstChar = line.first,
                  firstChar == "-" || firstChar == "d" || firstChar == "l" else {
                continue
            }

            let scanner = LightweightTokenScanner(line)
            guard let perms = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let sizeStr = scanner.nextToken(),
                  let size = Int64(sizeStr),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken(),
                  let _ = scanner.nextToken()
            else {
                continue
            }

            var path = scanner.remainingAfterSingleSpace()
            if perms.hasPrefix("l"), let arrowRange = path.range(of: " -> ") {
                path = String(path[..<arrowRange.lowerBound])
            }
            if path.hasPrefix("./") {
                path = String(path.dropFirst(2))
            }
            guard !path.isEmpty, path != ".", !path.hasPrefix("__MACOSX/") else {
                continue
            }

            let isDir = perms.hasPrefix("d") || path.hasSuffix("/")
            entries.append(ArchiveEntry(
                path: path,
                uncompressedSize: size,
                compressedSize: nil,
                modificationDate: nil,
                isDirectory: isDir
            ))
        }
        return entries
    }

    static func parse7zSltOutput(_ raw: String) -> [ArchiveEntry] {
        var entries: [ArchiveEntry] = []
        var currentFields: [String: String] = [:]

        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        func flushCurrent() {
            defer { currentFields.removeAll(keepingCapacity: true) }
            guard var path = currentFields["Path"], !path.isEmpty else { return }
            if currentFields["Type"] != nil && currentFields["Folder"] == nil && currentFields["Attributes"] == nil {
                return
            }
            if path.hasPrefix("./") {
                path = String(path.dropFirst(2))
            }
            guard !path.isEmpty, path != ".", !path.hasPrefix("__MACOSX/") else { return }

            let size = currentFields["Size"].flatMap(Int64.init) ?? 0
            let packed = currentFields["Packed Size"].flatMap(Int64.init)
            let isFolder = (currentFields["Folder"] == "+")
                || (currentFields["Attributes"]?.hasPrefix("D") == true)
                || path.hasSuffix("/")
            let modifiedRaw = currentFields["Modified"].map { String($0.prefix(19)) }
            let modDate = modifiedRaw.flatMap { dateFormatter.date(from: $0) }

            entries.append(ArchiveEntry(
                path: path,
                uncompressedSize: size,
                compressedSize: packed,
                modificationDate: modDate,
                isDirectory: isFolder
            ))
        }

        for lineSub in raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = lineSub.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                flushCurrent()
                continue
            }
            if let eqRange = trimmed.range(of: " = ") {
                let key = String(trimmed[..<eqRange.lowerBound])
                let val = String(trimmed[eqRange.upperBound...])
                currentFields[key] = val
            }
        }
        flushCurrent()
        return entries
    }

    static func cleanArchiveStem(for archiveURL: URL) -> String {
        let name = archiveURL.lastPathComponent
        let lower = name.lowercased()
        let compoundSuffixes = [".tar.gz", ".tar.xz", ".tar.zst", ".tar.bz2"]
        var candidate: String?
        for suffix in compoundSuffixes where lower.hasSuffix(suffix) {
            candidate = String(name.dropLast(suffix.count))
            break
        }
        if candidate == nil, let dotIndex = name.lastIndex(of: ".") {
            candidate = String(name[..<dotIndex])
        }
        let rawStem = (candidate ?? name).trimmingCharacters(in: .whitespacesAndNewlines)
        if rawStem.isEmpty || rawStem == "." || rawStem == ".." || rawStem.contains("/") || rawStem.contains("\0") {
            return "Archive"
        }
        return rawStem
    }

    // MARK: - External Binary Discovery (Homebrew `7zz` / Non-Sandboxed Keka Helpers)

    private static func findWorking7zBinary() -> URL? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/7zz",
            "/usr/local/bin/7zz",
            "/opt/homebrew/bin/7z",
            "/Applications/Keka.app/Contents/MacOS/keka7zz"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            if path.contains("/Keka.app/") && hasInheritedAppSandboxEntitlement(atPath: path) {
                continue
            }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func findWorkingUnarBinary() -> URL? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/unar",
            "/usr/local/bin/unar",
            "/Applications/Keka.app/Contents/MacOS/kekaunar"
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            if path.contains("/Keka.app/") && hasInheritedAppSandboxEntitlement(atPath: path) {
                continue
            }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func hasInheritedAppSandboxEntitlement(atPath binaryPath: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: binaryPath), options: .mappedIfSafe) else {
            return false
        }
        let needle = Data("com.apple.security.inherit".utf8)
        return data.range(of: needle) != nil
    }
}

// MARK: - Fast Whitespace Token Scanner Preserving Trailing Filename Spaces

private final class LightweightTokenScanner {
    private let characters: [Character]
    private var index: Int = 0

    init(_ line: String) {
        self.characters = Array(line)
    }

    func nextToken() -> String? {
        while index < characters.count && characters[index].isWhitespace {
            index += 1
        }
        guard index < characters.count else { return nil }
        let start = index
        while index < characters.count && !characters[index].isWhitespace {
            index += 1
        }
        return String(characters[start..<index])
    }

    func remainingAfterSingleSpace() -> String {
        if index < characters.count && characters[index] == " " {
            index += 1
        } else {
            while index < characters.count && characters[index].isWhitespace {
                index += 1
            }
        }
        guard index < characters.count else { return "" }
        return String(characters[index...])
    }
}
