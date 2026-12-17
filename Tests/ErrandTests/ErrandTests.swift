import Testing
@testable import Errand

@Suite struct ErrandTests {
    @Test func versionIsSemVer() {
        let parts = ErrandInfo.version.split(separator: ".")
        #expect(parts.count == 3)
        #expect(parts.allSatisfy { Int($0) != nil })
    }
}
