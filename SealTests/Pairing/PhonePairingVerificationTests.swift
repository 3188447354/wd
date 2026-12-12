import Testing
@testable import Seal

struct PhonePairingVerificationTests {
    typealias Policy = PairingValidationStartPolicy

    @Test func pinCompletionAndRetryVerifyIdentityOnly() {
        for completing in [true, false] {
            for unverified in [true, false] {
                let fast = Policy.verifiesPhoneIdentity(completingPIN: completing, unverified: unverified,
                                                        remote: true, phonePairing: true)
                #expect(fast == (completing || unverified))
            }
        }
        #expect(!Policy.verifiesPhoneIdentity(completingPIN: false, unverified: true, remote: true, phonePairing: false))
        #expect(!Policy.verifiesPhoneIdentity(completingPIN: false, unverified: true, remote: false, phonePairing: true))
    }

    @Test func stablePhoneTunnelDoesNotWaitForRefresh() {
        #expect(!Policy.needsNetworkSettling(identityOnly: true, remote: true, hasTunnel: true))
        #expect(Policy.needsNetworkSettling(identityOnly: true, remote: true, hasTunnel: false))
        #expect(Policy.needsNetworkSettling(identityOnly: false, remote: true, hasTunnel: true))
        #expect(Policy.needsNetworkSettling(identityOnly: true, remote: false, hasTunnel: true))
    }

    @Test func onlyLiveMatchingDeviceCanComplete() {
        #expect(Policy.verifiedIdentifier("device", matched: true, currentRoute: true) == "device")
        #expect(Policy.verifiedIdentifier(nil, matched: true, currentRoute: true) == nil)
        #expect(Policy.verifiedIdentifier(" ", matched: true, currentRoute: true) == nil)
        #expect(Policy.verifiedIdentifier("device", matched: false, currentRoute: true) == nil)
        #expect(Policy.verifiedIdentifier("device", matched: true, currentRoute: false) == nil)
    }

    @Test func preflightCannotSurviveEndpointChangesOrExpiry() {
        let start = ContinuousClock.now
        let hint = Policy.RouteHint(signature: "route", port: 1234, hosts: ["peer"], checkedAt: start)
        #expect(hint.candidates(signature: "route", port: 1234, now: start) == ["peer"])
        #expect(hint.candidates(signature: "changed", port: 1234, now: start) == nil)
        #expect(hint.candidates(signature: "route", port: 1235, now: start) == nil)
        #expect(hint.candidates(signature: "route", port: 1234, now: start.advanced(by: .seconds(15))) == nil)
        let none = Policy.RouteHint(signature: "route", port: 1234, hosts: [], checkedAt: start)
        #expect(none.candidates(signature: "route", port: 1234) == nil)
    }
}
