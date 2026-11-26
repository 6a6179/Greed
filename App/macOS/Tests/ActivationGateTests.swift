import Testing

@Suite struct ActivationGateTests {
    @Test func aTicketIsCurrentUntilSomethingElseIsAsked() {
        var gate = ActivationGate()
        let tunnel = gate.begin()
        #expect(gate.isCurrent(tunnel))
        gate.abandon()
        #expect(!gate.isCurrent(tunnel), "Off abandons a pending activation")
    }

    @Test func aLaterActivationSupersedesAnEarlierOne() {
        var gate = ActivationGate()
        let first = gate.begin()
        let second = gate.begin()
        #expect(!gate.isCurrent(first))
        #expect(gate.isCurrent(second))
    }

    @Test func abandoningWithNothingPendingChangesNothingForTheNextTicket() {
        var gate = ActivationGate()
        gate.abandon()
        let ticket = gate.begin()
        #expect(gate.isCurrent(ticket))
    }
}
