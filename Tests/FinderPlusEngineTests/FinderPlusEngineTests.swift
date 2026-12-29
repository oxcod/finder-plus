import Testing
import FinderPlusCore
@testable import FinderPlusEngine

@Suite("FinderPlusEngine Tests")
struct FinderPlusEngineTests {
    @Test("Engine factory constructs valid service bundle")
    func factorySmokeTest() async throws {
        let bundle = FinderPlusEngineFactory.makeServices()
        let volumes = await bundle.volumes.listVolumes()
        #expect(!volumes.isEmpty)
    }
}
