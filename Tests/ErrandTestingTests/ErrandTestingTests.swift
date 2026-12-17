import Testing
import Errand
@testable import ErrandTesting

@Suite struct ErrandTestingTests {
    @Test func testKitMatchesLibraryVersion() {
        #expect(ErrandTestingInfo.errandVersion == ErrandInfo.version)
    }
}
