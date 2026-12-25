import Testing
@testable import WeakupCore

@Suite("Single Instance Policy Tests")
struct SingleInstancePolicyTests {
    @Test
    func `A later process yields to an already running instance`() {
        #expect(SingleInstancePolicy.isSecondary(currentPID: 502, otherPIDs: [501]))
        #expect(!SingleInstancePolicy.isSecondary(currentPID: 501, otherPIDs: [502]))
    }

    @Test
    func `A simultaneous launch picks exactly the lower PID`() {
        #expect(SingleInstancePolicy.isSecondary(currentPID: 700, otherPIDs: [699]))
        #expect(!SingleInstancePolicy.isSecondary(currentPID: 699, otherPIDs: [700]))
        #expect(!SingleInstancePolicy.isSecondary(currentPID: 700, otherPIDs: [700]))
        #expect(!SingleInstancePolicy.isSecondary(currentPID: 700, otherPIDs: []))
    }
}
