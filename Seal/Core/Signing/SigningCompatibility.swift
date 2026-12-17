import Foundation

/// Pure per-target policy. Only the signer resolves identity and explicitly managed capabilities.
enum SigningCompatibility {
    typealias Value = ProvisioningEntitlementValue
    typealias Plist = [String: any Sendable]
    typealias Snapshot = [String: Value]

    static let optionalFeatures = [
        "com.apple.developer.siri": "siri",
        "com.apple.developer.associated-domains": "associatedDomains",
        "com.apple.developer.networking.wifi-info": "accessWiFiInformation"
    ]

    static func requestedFeatures(_ original: Snapshot, paid: Bool,
                                  advertised: Set<String>, enabled: Set<String>) -> [String] {
        guard paid else { return [] }
        return optionalFeatures.compactMap { key, feature -> String? in
            guard advertised.contains(feature), !enabled.contains(feature) else { return nil }
            if key == "com.apple.developer.associated-domains" {
                guard case let .array(values) = original[key], values.contains(where: {
                    if case let .string(domain) = $0 { return !domain.isEmpty && domain != "*" }
                    return false
                }) else { return nil }
            } else if original[key] != .bool(true) { return nil }
            return feature
        }.sorted()
    }

    static let groups = "com.apple.security.application-groups"
    static let keychain = "keychain-access-groups"
    private static let managed: Set<String> = [
        "application-identifier", "com.apple.developer.team-identifier", "get-task-allow",
        groups, keychain, "com.apple.developer.kernel.increased-memory-limit",
        "com.apple.developer.kernel.increased-debugging-memory-limit",
        "com.apple.developer.kernel.extended-virtual-addressing"
    ]

    static func snapshot(_ values: Plist) -> Snapshot {
        values.compactMapValues { Value.make(from: $0) }
    }

    static func coverage(_ original: Snapshot, profile: Snapshot) -> Int {
        original.filter { key, value in
            !managed.contains(key) && value != .bool(false) && value != .array([])
                && profile[key]?.permits(value) == true
        }.count
    }

    static func invalidKeys(_ actual: Snapshot, profile: Snapshot) -> [String] {
        actual.keys.filter { key in
            guard let value = actual[key], let allowed = profile[key] else { return true }
            return !allowed.permits(value)
        }.sorted()
    }

    static func approvedGroups(_ groups: [String], profile: Snapshot) -> [String] {
        let rule = profile[Self.groups]
        return Array(Set(groups.filter {
            !$0.isEmpty && !$0.contains("*") && rule?.permits(.array([.string($0)])) == true
        })).sorted()
    }

    struct Plan {
        var values: Plist
        var omitted: Set<String>
    }

    static func plan(original: Plist, authorized: Plist, prepared: Plist,
                     requestedGroups: [String]?, keepPacketTunnel: Bool,
                     removedClip: Bool, importedKeychain: [String]? = nil,
                     additionalKeychain: [String] = [], preferredGroup: String? = nil) -> Plan {
        let profile = snapshot(authorized)
        var result = prepared.filter { managed.contains($0.key) }
        var omitted = Set<String>()
        var requests = original
        let network = "com.apple.developer.networking.networkextension"
        if keepPacketTunnel {
            if (authorized[network] as? [String])?.contains("packet-tunnel-provider") == true {
                requests[network] = ["packet-tunnel-provider"]
            } else {
                requests.removeValue(forKey: network)
                omitted.insert(network)
            }
        }
        for (key, raw) in requests where !managed.contains(key) {
            if removedClip && key == "com.apple.developer.associated-appclip-app-identifiers" { continue }
            guard let requested = Value.make(from: raw),
                  requested != .bool(false), requested != .array([]) else { continue }
            guard let allowed = profile[key] else { omitted.insert(key); continue }
            if let strings = raw as? [String] {
                let wanted = strings.filter {
                    !(removedClip && key == "com.apple.developer.associated-domains" && $0.hasPrefix("appclips:"))
                }
                let retained = wanted.filter { !$0.isEmpty && $0 != "*" && allowed.permits(.array([.string($0)])) }
                if !retained.isEmpty { result[key] = retained }
                if retained.count != wanted.count { omitted.insert(key) }
            } else if allowed.permits(requested), requested != .string("*") {
                result[key] = raw
            } else {
                omitted.insert(key)
            }
        }
        let wanted = requestedGroups ?? (original[groups] as? [String] ?? [])
        let approved = CertificateAppGroups.ordered(approvedGroups(wanted, profile: profile), first: preferredGroup)
        result[groups] = approved.isEmpty ? nil : approved
        if approved.count != Set(wanted).count { omitted.insert(groups) }

        // Never sign a wildcard authorization template. Preserve the existing default group order.
        if let importedKeychain {
            var candidates = importedKeychain
            if let identifier = prepared["application-identifier"] as? String,
               !candidates.contains(identifier) { candidates.append(identifier) }
            var seen = Set<String>()
            result[keychain] = (candidates + additionalKeychain).filter { seen.insert($0).inserted }
        }
        if let candidates = result[keychain] as? [String] {
            let retained = candidates.filter {
                !$0.isEmpty && !$0.contains("*") && profile[keychain]?.permits(.array([.string($0)])) == true
            }
            result[keychain] = retained.isEmpty ? nil : retained
            if candidates.contains(where: { $0 != prepared["application-identifier"] as? String && !retained.contains($0) }) {
                omitted.insert(keychain)
            }
        }
        // Ancillary memory limits are opt-in, never implicit profile defaults.
        for key in ["com.apple.developer.kernel.extended-virtual-addressing",
                    "com.apple.developer.kernel.increased-debugging-memory-limit"]
            where original[key] as? Bool != true && prepared["com.apple.developer.kernel.increased-memory-limit"] as? Bool != true {
            result.removeValue(forKey: key)
        }
        return Plan(values: result, omitted: omitted)
    }
}

/// One choice per executable. An omitted target always uses its own original permissions.
struct CertificateAppGroups: Equatable, Sendable {
    typealias Choices = [String: String]
    typealias Snapshot = SigningCompatibility.Snapshot

    let bundleID: String
    let original: [String]
    let retained: [String]
    let options: [String]

    static func identifiers(_ permissions: Snapshot) -> [String] {
        guard case let .array(values) = permissions[SigningCompatibility.groups] else { return [] }
        return Array(Set(values.compactMap { value -> String? in
            guard case let .string(id) = value, !id.isEmpty, !id.contains("*") else { return nil }
            return id
        })).sorted()
    }

    init(bundleID: String, original: [String], profile: Snapshot) {
        self.bundleID = bundleID
        self.original = Array(Set(original)).sorted()
        retained = SigningCompatibility.approvedGroups(original, profile: profile)
        // A wildcard may preserve an original claim, but is never a selectable container.
        options = Self.identifiers(profile).filter { $0.hasPrefix("group.") && $0.count > 6 }
    }

    // Some apps read only the first group. Keep the explicit selection first at both boundaries.
    static func ordered(_ approved: [String], first: String?) -> [String] {
        guard let first, approved.contains(first) else { return approved }
        return [first] + approved.filter { $0 != first }
    }

    func planned(selecting choice: String?) -> [String]? {
        guard let choice else { return retained }
        guard options.contains(choice) else { return nil }
        return [choice] + retained.filter { $0 != choice }
    }

    static func matchesSignature(_ actual: [String]?, expected: [String], preferred: String? = nil) -> Bool {
        if let preferred, actual?.first != preferred { return false }
        return (actual ?? []).sorted() == expected.sorted()
    }

    // Only update documented group references. No substitutions inside executable code.
    func updateMetadata(_ info: inout [String: Any], selected: String) {
        guard let planned = planned(selecting: selected) else { return }
        info["ALTAppGroups"] = planned
        if var ext = info["NSExtension"] as? [String: Any],
           let old = ext["NSExtensionFileProviderDocumentGroup"] as? String,
           original.contains(old), !retained.contains(old) {
            ext["NSExtensionFileProviderDocumentGroup"] = selected
            info["NSExtension"] = ext
        }
    }
}
