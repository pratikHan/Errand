import Errand
import Foundation
import SwiftUI
import Testing
@testable import ErrandUI

@MainActor @Suite struct ErrandInspectorTests {
    @Test func unfinishedStatesComeFirst() {
        #expect(ErrandInspector.stateOrder == [.running, .enqueued, .blocked, .failed, .succeeded, .cancelled])
        #expect(Set(ErrandInspector.stateOrder) == Set(WorkState.allCases))
    }

    @Test func dataIsShownAsJSON() throws {
        #expect(DataRow.text(for: nil) == "—")
        #expect(DataRow.text(for: .empty) == "—")
        #expect(DataRow.text(for: try WorkData(["done": 3])) == #"{"done":3}"#)
    }
}
