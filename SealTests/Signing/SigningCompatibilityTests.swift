import Foundation
import Testing
@testable import Seal

struct SigningCompatibilityTests {
    typealias Policy = SigningCompatibility
    let siri = "com.apple.developer.siri"
    let wifi = "com.apple.developer.networking.wifi-info"
    let domains = "com.apple.developer.associated-domains"
    let network = "com.apple.developer.networking.networkextension"

    @Test func portalOnlyRequestsAdvertisedMissingFeatures() {
        let input: Policy.Snapshot = [siri: .bool(true), wifi: .bool(true), domains: .array([.string("applinks:example.com")])]
        let all = Set(Policy.optionalFeatures.values)
        #expect(Policy.requestedFeatures(input, paid: false, advertised: all, enabled: []).isEmpty)
        #expect(Policy.requestedFeatures(input, paid: true, advertised: [], enabled: []).isEmpty)
        #expect(Policy.requestedFeatures(input, paid: true, advertised: all, enabled: all).isEmpty)
        #expect(Policy.requestedFeatures(input, paid: true, advertised: all, enabled: ["siri"]) == ["accessWiFiInformation", "associatedDomains"])
        #expect(Policy.requestedFeatures([siri: .bool(false), domains: .array([])], paid: true, advertised: all, enabled: []).isEmpty)
    }

    @Test func noDeclarationsDoNotInheritProfileCapabilities() {
        let profile: Policy.Plist = [siri: true, domains: ["*"], network: ["packet-tunnel-provider"], Policy.groups: ["group.test"]]
        let plan = Policy.plan(original: [:], authorized: profile, prepared: profile, requestedGroups: nil,
                               keepPacketTunnel: false, removedClip: false)
        #expect(plan.values.isEmpty)
        #expect(plan.omitted.isEmpty)
    }

    @Test func targetSpecificCapabilitiesAndRemovedClip() {
        let profile: Policy.Plist = [siri: true, domains: ["*"]]
        let request: Policy.Plist = [domains: ["appclips:example.com", "applinks:example.com"], wifi: true, siri: true]
        let plan = Policy.plan(original: request, authorized: profile, prepared: [:], requestedGroups: nil,
                               keepPacketTunnel: false, removedClip: true)
        #expect(plan.values[domains] as? [String] == ["applinks:example.com"])
        #expect(plan.values[siri] as? Bool == true)
        #expect(plan.omitted == [wifi])
        #expect(Policy.invalidKeys(Policy.snapshot(plan.values), profile: Policy.snapshot(profile)).isEmpty)
    }

    @Test func partialGroupAuthorizationAndKeychainOrder() {
        let groups = Policy.groups
        let keychain = Policy.keychain
        let rules: Policy.Plist = [groups: ["group.a", "group.b", "group.extra"], keychain: ["TEAM000001.*"]]
        let plan = Policy.plan(original: [:], authorized: rules, prepared: rules,
                               requestedGroups: ["group.b", "group.a", "group.no"], keepPacketTunnel: false,
                               removedClip: false, importedKeychain: ["TEAM000001.z", "TEAM000001.a", "OTHER.id"])
        #expect(plan.values[groups] as? [String] == ["group.a", "group.b"])
        #expect(plan.values[keychain] as? [String] == ["TEAM000001.z", "TEAM000001.a"])
        #expect(plan.omitted == [groups, keychain])
    }

    @Test func renewalRequiresEveryValueIncludingIdentity() {
        let old: Policy.Snapshot = [Policy.keychain: .array([.string("TEAM000001.app")]), siri: .bool(true),
            domains: .array([.string("applinks:example.com"), .string("applinks:example.org")])]
        let new: Policy.Snapshot = [Policy.keychain: .array([.string("TEAM000002.*")]),
            domains: .array([.string("applinks:example.com")])]
        #expect(Policy.invalidKeys(old, profile: new) == old.keys.sorted())
        #expect(Policy.invalidKeys(old, profile: old).isEmpty)
        #expect(Policy.coverage(old, profile: old) > Policy.coverage(old, profile: new))
    }

    @Test func sealTunnelNeedsAnExplicitGrant() {
        for granted in [true, false] {
            let profile: Policy.Plist = [network: granted ? ["packet-tunnel-provider", "other"] : ["other"]]
            let plan = Policy.plan(original: [:], authorized: profile, prepared: profile, requestedGroups: nil,
                                   keepPacketTunnel: true, removedClip: false)
            #expect((plan.values[network] as? [String]) == (granted ? ["packet-tunnel-provider"] : nil))
        }
    }

    @Test func widgetDoesNotReplaceDefaultKeychain() {
        let plan = Policy.plan(original: [:], authorized: [Policy.keychain: ["TEAM000001.*"]],
                               prepared: ["application-identifier": "TEAM000001.app"],
                               requestedGroups: nil, keepPacketTunnel: false, removedClip: false,
                               importedKeychain: [], additionalKeychain: ["TEAM000001.widget", "TEAM000001.app"])
        #expect(plan.values[Policy.keychain] as? [String] == ["TEAM000001.app", "TEAM000001.widget"])
    }

    @Test func tunnelRequiresExplicitAuthorization() {
        let plan = Policy.plan(original: [:], authorized: [network: ["*"]], prepared: [:],
                               requestedGroups: nil, keepPacketTunnel: true, removedClip: false)
        #expect(plan.values[network] == nil)
        #expect(plan.omitted == [network])
    }
}
