import Foundation
import Darwin
import FinderPlusCore

/// Archive browsing, smart anti-tarbomb extraction, and zero-`.DS_Store` compression service.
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
                arguments: ["-Z", "-l", "-T", target.path]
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
                   arguments: ["l", "-slt", "-ba", target.path]
               ),
               out.terminationStatus == 0,
               out.terminationReason == .exit {
                let parsed = Self.parse7zSltOutput(out.stdoutString)
                if !parsed.isEmpty {
                    return parsed
                }
            }
            // Fallback to macOS BSD libarchive (`/usr/bin/tar -tvf`), which natively supports `.7z` and `.rar`
            // even when Keka is the Mac App Store build with `com.apple.security.inherit` sandbox trapping.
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

    // MARK: - Smart Anti-Tarbomb Extraction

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

        let fm = FileManager.default
        let stageDir = dstDir.appendingPathComponent(".fp-extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stageDir)
        }

        try await unpack(archiveURL: source, kind: kind, into: stageDir)
        progressHandler?(0.85)

        // Remove macOS AppleDouble/__MACOSX metadata folder if present inside extracted staging directory.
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
            // Single root entry: move directly into `destinationDirectory` without double-nesting!
            let singleItem = topEntries[0]
            let singleStat = POSIXFileHelpers.lstatInfo(at: singleItem)
            let isDir = singleStat?.isDirectory ?? false
            let candidateTarget = dstDir.appendingPathComponent(singleItem.lastPathComponent, isDirectory: isDir).standardizedFileURL
            let disambiguatedTarget = POSIXFileHelpers.disambiguatedKeepBothURL(for: candidateTarget)
            do {
                try fm.moveItem(at: singleItem, to: disambiguatedTarget)
            } catch {
                throw POSIXFileHelpers.mapCocoaOrPOSIXError(error, url: disambiguatedTarget)
            }
            finalURL = disambiguatedTarget
        } else {
            // >1 root entries (or empty archive): prevent tarbombing by placing contents into `<archiveStem>/`!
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

    private func unpack(archiveURL: URL, kind: DetectedKind, into stageDir: URL) async throws {
        switch kind {
        case .zip:
            let dittoOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: ["-x", "-k", archiveURL.path, stageDir.path]
            )
            if dittoOut.terminationStatus != 0 {
                let unzipOut = try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/usr/bin/unzip"),
                    arguments: ["-q", archiveURL.path, "-d", stageDir.path]
                )
                guard unzipOut.terminationStatus == 0 else {
                    throw FinderPlusError.archiveOperationFailed(unzipOut.stderrString)
                }
            }

        case .tar, .tarGz, .tarXz, .tarZst, .tarBz2:
            let tarOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xf", archiveURL.path, "-C", stageDir.path]
            )
            guard tarOut.terminationStatus == 0 else {
                throw FinderPlusError.archiveOperationFailed(tarOut.stderrString)
            }

        case .sevenZip, .rar:
            if let unarBin = Self.findWorkingUnarBinary(),
               let unarOut = try? await ProcessRunner.run(
                   executableURL: unarBin,
                   arguments: ["-quiet", "-force-overwrite", "-no-directory", "-output-directory", stageDir.path, archiveURL.path]
               ),
               unarOut.terminationStatus == 0,
               unarOut.terminationReason == .exit {
                return
            }

            if let sevenZipBin = Self.findWorking7zBinary(),
               let szOut = try? await ProcessRunner.run(
                   executableURL: sevenZipBin,
                   arguments: ["x", "-y", "-o\(stageDir.path)", archiveURL.path]
               ),
               szOut.terminationStatus == 0,
               szOut.terminationReason == .exit {
                return
            }

            let tarOut = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
                arguments: ["-xf", archiveURL.path, "-C", stageDir.path]
            )
            guard tarOut.terminationStatus == 0 else {
                throw FinderPlusError.archiveOperationFailed(
                    tarOut.stderrString.isEmpty
                        ? "Failed to extract \(archiveURL.lastPathComponent)"
                        : tarOut.stderrString
                )
            }
        }
    }

    // MARK: - Create Archive (Zero-.DS_Store)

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

        let standardizedSources = sourceURLs.map(\.standardizedFileURL)
        for src in standardizedSources {
            guard POSIXFileHelpers.existsNoFollow(at: src) else {
                throw FinderPlusError.itemNotFound(src)
            }
        }

        let dstArchive = destinationArchiveURL.standardizedFileURL
        try FileManager.default.createDirectory(
            at: dstArchive.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if POSIXFileHelpers.existsNoFollow(at: dstArchive) {
            try FileManager.default.removeItem(at: dstArchive)
        }

        progressHandler?(0.05)

        // Stage sources cleanly if they span multiple parent directories (using APFS CoW clones / symlinks),
        // or operate directly from their shared parent directory when all items live in the same folder!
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
                let candidate = stage.appendingPathComponent(src.lastPathComponent)
                let target = POSIXFileHelpers.disambiguatedKeepBothURL(for: candidate)
                if Darwin.copyfile(src.path, target.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE)) != 0 {
                    try fm.copyItem(at: src, to: target)
                }
                names.append(target.lastPathComponent)
            }
            workingParent = stage
            relativeNames = names
        }

        let extraEnv = stripDSStore ? ["COPYFILE_DISABLE": "1"] : [:]

        // Check if caller passed a raw `.tar` destination filename explicitly.
        let isPlainTarDestination = dstArchive.pathExtension.lowercased() == "tar"
            && DetectedKind.detect(from: dstArchive) == .tar

        if isPlainTarDestination {
            try await createWithBSDTar(
                compressionFlags: [],
                destination: dstArchive,
                workingParent: workingParent,
                names: relativeNames,
                stripDSStore: stripDSStore,
                extraEnv: extraEnv
            )
            progressHandler?(1.0)
            return dstArchive
        }

        switch format {
        case .zip:
            var args = ["-r", "-y", "-q", dstArchive.path] + relativeNames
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
                destination: dstArchive,
                workingParent: workingParent,
                names: relativeNames,
                stripDSStore: stripDSStore,
                extraEnv: extraEnv
            )

        case .tarXz:
            try await createWithBSDTar(
                compressionFlags: ["-J"],
                destination: dstArchive,
                workingParent: workingParent,
                names: relativeNames,
                stripDSStore: stripDSStore,
                extraEnv: extraEnv
            )

        case .tarZst:
            try await createWithBSDTar(
                compressionFlags: ["--zstd"],
                destination: dstArchive,
                workingParent: workingParent,
                names: relativeNames,
                stripDSStore: stripDSStore,
                extraEnv: extraEnv
            )

        case .sevenZip:
            var succeededWith7z = false
            if let sevenZipBin = Self.findWorking7zBinary() {
                var args = ["a", "-y", dstArchive.path] + relativeNames
                if stripDSStore {
                    args += ["-xr!.DS_Store", "-xr!__MACOSX"]
                }
                if let out = try? await ProcessRunner.run(
                    executableURL: sevenZipBin,
                    arguments: args,
                    currentDirectoryURL: workingParent,
                    extraEnvironment: extraEnv
                ), out.terminationStatus == 0, out.terminationReason == .exit {
                    succeededWith7z = true
                }
            }
            if !succeededWith7z {
                try await createWithBSDTar(
                    compressionFlags: ["--format=7zip"],
                    destination: dstArchive,
                    workingParent: workingParent,
                    names: relativeNames,
                    stripDSStore: stripDSStore,
                    extraEnv: extraEnv
                )
            }
        }

        progressHandler?(1.0)
        return dstArchive
    }

    private func createWithBSDTar(
        compressionFlags: [String],
        destination: URL,
        workingParent: URL,
        names: [String],
        stripDSStore: Bool,
        extraEnv: [String: String]
    ) async throws {
        var args = compressionFlags
        if stripDSStore {
            args += ["--exclude=.DS_Store", "--exclude=*/.DS_Store", "--exclude=__MACOSX", "--exclude=._*"]
        }
        args += ["-cf", destination.path, "-C", workingParent.path] + names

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

            // Format A (`unzip -Z -l -T`):
            // drwxr-xr-x  3.0 unx        0 bx        0 stor 20261229.155703 My Folder/
            // Format B (`unzip -Z -l`):
            // -rw-r--r--  3.0 unx        6 tx        6 stor 26-Dec-29 15:53 a.txt
            let scanner = LightweightTokenScanner(line)
            guard let perms = scanner.nextToken(),
                  let _ = scanner.nextToken(), // version
                  let _ = scanner.nextToken(), // os
                  let uncompStr = scanner.nextToken(),
                  let uncompSize = Int64(uncompStr),
                  let _ = scanner.nextToken(), // attr (tx/bx)
                  let compStr = scanner.nextToken(),
                  let _ = scanner.nextToken(), // method (stor/defN)
                  let dateOrTimestamp = scanner.nextToken() else {
                continue
            }

            let compSize = Int64(compStr)
            let modDate: Date?
            let entryPath: String

            if dateOrTimestamp.contains(".") && dateOrTimestamp.count >= 15 {
                modDate = isoFormatter.date(from: dateOrTimestamp)
                entryPath = scanner.remainingAfterSingleSpace()
            } else {
                guard let timeTok = scanner.nextToken() else { continue }
                modDate = shortFormatter.date(from: "\(dateOrTimestamp) \(timeTok)")
                entryPath = scanner.remainingAfterSingleSpace()
            }

            guard !entryPath.isEmpty,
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

            // BSD tar `-tvf`:
            // drwxr-xr-x  0 pkq    wheel       0 Dec 29 15:57 My Folder/
            // -rw-r--r--  0 pkq    wheel      11 Dec 29  2024 My Folder/file with spaces.txt
            let scanner = LightweightTokenScanner(line)
            guard let perms = scanner.nextToken(),
                  let _ = scanner.nextToken(), // links
                  let _ = scanner.nextToken(), // owner
                  let _ = scanner.nextToken(), // group
                  let sizeStr = scanner.nextToken(),
                  let size = Int64(sizeStr),
                  let _ = scanner.nextToken(), // month
                  let _ = scanner.nextToken(), // day
                  let _ = scanner.nextToken()  // time or year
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
            guard let path = currentFields["Path"], !path.isEmpty else { return }
            // Skip archive header block if `Type = 7z` / `Physical Size = ...` is present.
            if currentFields["Type"] != nil && currentFields["Folder"] == nil && currentFields["Attributes"] == nil {
                return
            }
            guard !path.hasPrefix("__MACOSX/") else { return }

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
        for suffix in compoundSuffixes where lower.hasSuffix(suffix) {
            let stem = String(name.dropLast(suffix.count))
            return stem.isEmpty ? "Extracted Archive" : stem
        }
        let stem = archiveURL.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? "Extracted Archive" : stem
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
                // Mac App Store Keka helper binaries carry `com.apple.security.inherit = true`,
                // which triggers `SIGTRAP` (exit 133) if spawned from an unsandboxed parent process.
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
        // Fast binary substring scan for embedded `com.apple.security.inherit` entitlement XML key
        // (<0.2ms, zero subprocess spawn!).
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
