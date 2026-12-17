import Testing
@testable import Errand

@Suite struct WorkStateTests {
    /// Every allowed transition. Anything not listed must be rejected.
    static let allowed: [WorkState: [WorkEvent: WorkState]] = [
        .enqueued: [.block: .blocked, .start: .running, .fail: .failed, .cancel: .cancelled],
        .blocked: [.unblock: .enqueued, .fail: .failed, .cancel: .cancelled],
        .running: [
            .succeed: .succeeded, .reschedule: .enqueued, .retry: .enqueued, .expire: .enqueued,
            .recover: .enqueued, .fail: .failed, .cancel: .cancelled,
        ],
    ]

    @Test(arguments: WorkState.allCases, WorkEvent.allCases)
    func transitionTable(state: WorkState, event: WorkEvent) throws {
        if let expected = Self.allowed[state]?[event] {
            #expect(try state.next(on: event) == expected)
        } else {
            #expect(throws: WorkStateError.invalidTransition(from: state, event: event)) {
                try state.next(on: event)
            }
        }
    }

    @Test func finishedStatesAcceptNoEvents() {
        for state in WorkState.allCases where state.isFinished {
            for event in WorkEvent.allCases {
                #expect(throws: WorkStateError.self) { try state.next(on: event) }
            }
        }
    }

    @Test func onlySucceededFailedCancelledAreFinished() {
        #expect(Set(WorkState.allCases.filter(\.isFinished)) == [.succeeded, .failed, .cancelled])
    }

    @Test func expiryIsNeverAFailure() throws {
        // FR-11: running out of background time sends work back to the queue.
        #expect(try WorkState.running.next(on: .expire) == .enqueued)
    }

    @Test func happyPathWithChainBlockAndRetry() throws {
        var state = WorkState.blocked
        for event: WorkEvent in [.unblock, .start, .retry, .start, .expire, .start, .succeed] {
            state = try state.next(on: event)
        }
        #expect(state == .succeeded)
    }
}
