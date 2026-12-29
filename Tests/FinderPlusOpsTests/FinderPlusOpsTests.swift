import Testing
import FinderPlusCore
@testable import FinderPlusOps

@Suite("FinderPlusOps Tests")
struct FinderPlusOpsTests {
    @Test("Ops factory constructs valid service bundle")
    func factorySmokeTest() async {
        let bundle = FinderPlusOpsFactory.makeServices()
        let apps = await bundle.externalApps.detectInstalledApps()
        #expect(!apps.isEmpty)
    }
}
