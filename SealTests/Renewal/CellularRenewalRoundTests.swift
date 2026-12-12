import Foundation
import Testing
@testable import Seal

struct CellularRenewalRoundTests {
    @Test
    func sealOnlyPreparationNeverOvertakesUnfinishedOrdinaryApps() {
        #expect(CellularRenewalPhasePolicy.phase(hasPending: true, readyCount: 1,
            hasOrdinaryReady: false, needsRestoration: false, flushPrepared: true) == "prepare")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: true, readyCount: 1,
            hasOrdinaryReady: false, needsRestoration: true, flushPrepared: true) == "restore")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: true, readyCount: 2,
            hasOrdinaryReady: true, needsRestoration: false, flushPrepared: true) == "write")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: false, readyCount: 1,
            hasOrdinaryReady: false, needsRestoration: true, flushPrepared: false) == "write")
        #expect(CellularRenewalPhasePolicy.phase(hasPending: false, readyCount: 0,
            hasOrdinaryReady: false, needsRestoration: false, flushPrepared: false) == "done")
    }

    @Test
    func aNewRoundNeverAcceptsAnOlderRoundsCompletion() {
        let current = CellularRenewalRoundIdentity(token: "new-round", attemptToken: nil)
        #expect(current.accepts(current))
        #expect(!current.accepts(.init(token: "old-round", attemptToken: nil)))
        #expect(!current.accepts(.init(token: "new-round", attemptToken: "old-attempt")))
    }

    @Test
    func legacyJournalsWithoutAttemptTokenKeepTheirIdentity() throws {
        let data = Data(#"{"token":"legacy-round","prepared":[]}"#.utf8)
        let identity = try JSONDecoder().decode(CellularRenewalRoundIdentity.self, from: data)
        #expect(identity.activeToken == "legacy-round")
        #expect(identity.accepts(.init(token: "legacy-round", attemptToken: nil)))
    }
}
