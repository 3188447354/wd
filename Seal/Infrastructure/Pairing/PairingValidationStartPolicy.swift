enum PairingValidationStartPolicy {
    /// First pairing requires Wi-Fi and an existing loopback interface.
    /// The device connection itself is verified separately.
    static func shouldStartAutomatically(wifiAvailable: Bool, loopbackAvailable: Bool) -> Bool {
        wifiAvailable && loopbackAvailable
    }

    /// A PIN handshake already checked the network before advertising. For new
    /// phone credentials the live peer check, not an installation lookup, is decisive.
    static func verifiesPhoneIdentity(completingPIN: Bool, unverified: Bool,
                                       remote: Bool, phonePairing: Bool) -> Bool {
        phonePairing && remote && (completingPIN || unverified)
    }

    static func needsNetworkSettling(identityOnly: Bool, remote: Bool, hasTunnel: Bool) -> Bool {
        !(identityOnly && remote && hasTunnel)
    }

    static func verifiedIdentifier(_ identifier: String?, matched: Bool, currentRoute: Bool) -> String? {
        guard matched, currentRoute, let identifier, identifier.contains(where: { !$0.isWhitespace }) else { return nil }
        return identifier
    }

    /// Reachability is only a route hint. No credential or identity is cached here.
    struct RouteHint: Sendable {
        let signature: String
        let port: UInt16
        let hosts: [String]
        let checkedAt: ContinuousClock.Instant

        func candidates(signature: String, port: UInt16, now: ContinuousClock.Instant = .now) -> [String]? {
            guard signature == self.signature, port == self.port, !hosts.isEmpty,
                  checkedAt.duration(to: now) < .seconds(15) else { return nil }
            return hosts
        }
    }
}
