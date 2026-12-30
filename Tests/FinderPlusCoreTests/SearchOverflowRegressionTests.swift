import Foundation
import Testing
@testable import FinderPlusCore

@Suite("Search Overflow & FolderSizeInfo Compatibility Regression Tests")
struct SearchOverflowRegressionTests {

    @Test("parseByteLiteral rejects NaN, Inf, negatives, and Int64 overflow without trapping")
    func parseByteLiteralHardening() {
        let invalidInputs: [String] = [
            "",
            "   ",
            "mb",
            "tb",
            "b",
            "-1",
            "-10mb",
            "-0.5kb",
            "+10kb",
            "nan",
            "NaN",
            "nanb",
            "nankb",
            "inf",
            "Inf",
            "infmb",
            "-infkb",
            "infinity",
            "infinitygb",
            "10000000tb",
            "1e308tb",
            "1e20b",
            "9223372036854775808",
            "9223372036854775808b",
            "9223372036854775808.0b",
            "9223372036854776000b",
            "-9223372036854775808"
        ]
        for raw in invalidInputs {
            #expect(SearchQuery.parseByteLiteral(raw) == nil, "Expected nil for invalid literal '\(raw)'")
        }

        // Valid literals including exact Int64.max and fractional units
        #expect(SearchQuery.parseByteLiteral("0") == 0)
        #expect(SearchQuery.parseByteLiteral("0b") == 0)
        #expect(SearchQuery.parseByteLiteral("0kb") == 0)
        #expect(SearchQuery.parseByteLiteral("1024") == 1_024)
        #expect(SearchQuery.parseByteLiteral("1.5kb") == 1_500)
        #expect(SearchQuery.parseByteLiteral("2.5MB") == 2_500_000)
        #expect(SearchQuery.parseByteLiteral("2tb") == 2_000_000_000_000)
        #expect(SearchQuery.parseByteLiteral("9223372036854775807") == Int64.max)
        #expect(SearchQuery.parseByteLiteral("9223372036854775807b") == Int64.max)
    }

    @Test("SearchQuery.parseEverythingSyntax prevents traps on size:> overflow and size:< underflow")
    func parseEverythingSyntaxOverflowBoundaries() {
        // Huge multiplier that previously trapped inside `Int64(v * mult)`
        let hugeTB = SearchQuery.parseEverythingSyntax("report size:>10000000tb")
        #expect(hugeTB.text == "report")
        #expect(hugeTB.minSizeBytes == nil)

        // Int64.max with strict `>` previously trapped in `b + 1`
        let gtMax = SearchQuery.parseEverythingSyntax("report size:>9223372036854775807")
        #expect(gtMax.text == "report")
        #expect(gtMax.minSizeBytes == nil)

        // Int64.max with `>=` is exact and valid
        let gteMax = SearchQuery.parseEverythingSyntax("report size:>=9223372036854775807")
        #expect(gteMax.minSizeBytes == Int64.max)

        // Int64.max - 1 with strict `>` reaches Int64.max cleanly
        let gtMaxMinusOne = SearchQuery.parseEverythingSyntax("report size:>9223372036854775806")
        #expect(gtMaxMinusOne.minSizeBytes == Int64.max)

        // NaN / Inf / negative specs do not trap and do not set bogus bounds
        let nanQuery = SearchQuery.parseEverythingSyntax("size:>nankb size:<infmb file")
        #expect(nanQuery.text == "file")
        #expect(nanQuery.minSizeBytes == nil)
        #expect(nanQuery.maxSizeBytes == nil)

        let negQuery = SearchQuery.parseEverythingSyntax("size:>-10mb size:<=-1kb file")
        #expect(negQuery.text == "file")
        #expect(negQuery.minSizeBytes == nil)
        #expect(negQuery.maxSizeBytes == nil)

        // Underflow / zero lower bounds for `<` and `<=`
        let ltZero = SearchQuery.parseEverythingSyntax("size:<0")
        #expect(ltZero.maxSizeBytes == nil)

        let lteZero = SearchQuery.parseEverythingSyntax("size:<=0")
        #expect(lteZero.maxSizeBytes == 0)

        let ltOne = SearchQuery.parseEverythingSyntax("size:<1")
        #expect(ltOne.maxSizeBytes == 0)

        // Normal valid range still works identically
        let validRange = SearchQuery.parseEverythingSyntax("size:>1kb size:<10mb swift")
        #expect(validRange.text == "swift")
        #expect(validRange.minSizeBytes == 1_001)
        #expect(validRange.maxSizeBytes == 9_999_999)
    }

    @Test("FolderSizeInfo preserves backward-compatible Codable decoding and tracks partial completeness")
    func folderSizeInfoPartialCompletenessAndCodable() throws {
        // Legacy JSON missing `isPartial` and `skippedSubdirectoryCount`
        let legacyJSON = """
        {
            "logicalBytes": 4096,
            "allocatedBytes": 8192,
            "fileCount": 3,
            "directoryCount": 1,
            "calculatedAt": 0,
            "isSkipped": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(FolderSizeInfo.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.logicalBytes == 4_096)
        #expect(decodedLegacy.allocatedBytes == 8_192)
        #expect(decodedLegacy.fileCount == 3)
        #expect(decodedLegacy.directoryCount == 1)
        #expect(!decodedLegacy.isSkipped)
        #expect(!decodedLegacy.isPartial)
        #expect(decodedLegacy.skippedSubdirectoryCount == 0)

        // New partial info round-trips cleanly
        let partial = FolderSizeInfo(
            logicalBytes: 100_000,
            allocatedBytes: 102_400,
            fileCount: 5,
            directoryCount: 2,
            isPartial: true,
            skippedSubdirectoryCount: 2
        )
        #expect(partial.isPartial)
        #expect(partial.skippedSubdirectoryCount == 2)

        let encoded = try JSONEncoder().encode(partial)
        let roundTripped = try JSONDecoder().decode(FolderSizeInfo.self, from: encoded)
        #expect(roundTripped.isPartial)
        #expect(roundTripped.skippedSubdirectoryCount == 2)
        #expect(roundTripped.logicalBytes == 100_000)

        // Providing skippedSubdirectoryCount > 0 implies isPartial == true
        let inferredPartial = FolderSizeInfo(logicalBytes: 512, skippedSubdirectoryCount: 1)
        #expect(inferredPartial.isPartial)
        #expect(inferredPartial.skippedSubdirectoryCount == 1)
    }
}
