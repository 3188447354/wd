import Foundation

/// InstallationProxy returns the entitlements of the installed executable.
/// The profile is an allowance, and a pending IPA may not be installed yet.
enum JITEligibility {
    static let key = "get-task-allow"

    // System inventories may expose only a subset of a process's entitlements.
    // Only a complete executable signature can prove the key is absent.
    static func permission(in entitlements: [String: Any]?, completeSignature: Bool = false) -> Bool? {
        guard let entitlements else { return nil }
        guard let raw = entitlements[key] else { return completeSignature ? false : nil }
        guard let flag = raw as? NSNumber else { return false }
        return flag == 1
    }

    static func allows(_ value: ProvisioningEntitlementValue?) -> Bool {
        value == .bool(true) || value == .integer(1)
    }

    static func isTarget(_ id: String, runningID: String? = Bundle.main.bundleIdentifier) -> Bool {
        !id.isEmpty && !id.contains(where: \.isWhitespace) &&
            id.lowercased() != runningID?.lowercased()
    }

    /// A same-version reinstall may change permissions even if its app identifier is unchanged.
    struct Install: Hashable, Sendable {
        let recordID: UUID
        let bundleID: String
        let version: String
        let build: String
        let installedAt: Date?
        let signedAt: Date?
        // A profile-only renewal does not replace the executable. Keep the profile
        // as a discriminator only for legacy records without an installation date.
        let legacyProfileID: String?
        let team: String?
        let certificate: String?

        init(_ app: AppRecord) {
            recordID = app.id
            bundleID = (app.mappedBundleIdentifier ?? app.originalBundleIdentifier)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            version = app.version
            build = app.buildNumber
            installedAt = app.lastInstalledAt
            signedAt = app.lastSignedAt
            legacyProfileID = installedAt == nil ? app.provisioningProfileUUID : nil
            team = app.signingTeamID
            certificate = app.certificateSerialNumber
        }

        func matches(_ record: AppRecord, requestedID: String) -> Bool {
            recordID == record.id && bundleID == requestedID && self == Install(record)
        }

        func matchesMetadata(version: String?, build: String?, team: String?) -> Bool {
            func matches(_ value: String?, _ expected: String?) -> Bool {
                guard let value, !value.isEmpty, let expected, !expected.isEmpty else { return true }
                return value.caseInsensitiveCompare(expected) == .orderedSame
            }
            return matches(version, self.version) && matches(build, self.build) && matches(team, self.team)
        }
    }

    enum LocalObservation: Equatable, Sendable {
        case unavailable, placeholder, mismatch, incomplete, permission(Bool)

        static func status(installed: Bool?, placeholder: Bool?, matches: Bool) -> Self? {
            if placeholder == true { return .placeholder }
            // A single proxy can be empty while the application is still installed.
            // The installed list checks independent sources before removing a record.
            if installed == false { return .unavailable }
            return matches ? nil : .mismatch
        }
    }

    // Keep paired and local observations separate. A partial read cannot erase a
    // decision, and a newer local read can correct an earlier local denial.
    struct Evidence: Equatable, Sendable {
        var identityMismatch = false
        var paired: Bool?
        var local: Bool?
        var artifact: Bool?
        var localStatus: LocalObservation = .unavailable

        var permission: Bool? {
            if identityMismatch || localStatus == .mismatch || localStatus == .placeholder ||
                paired == false || local == false { return false }
            return paired ?? local ?? artifact
        }

        mutating func observeLocal(_ observation: LocalObservation) {
            guard observation != .unavailable else { return }
            localStatus = observation
            if case .permission(let value) = observation { local = value }
        }

        mutating func observeInventory(matches: Bool?, permission: Bool?) {
            // A successful enumeration can omit one row during an install or refresh.
            guard let matches else { return }
            guard matches else {
                self = Evidence(identityMismatch: true)
                return
            }
            identityMismatch = false
            if let permission { paired = permission }
        }
    }

    static func installedArtifact(_ app: AppRecord) -> (path: String, digest: String)? {
        guard app.belongsInInstalledList, !app.isSeal, app.replacesInstalledAppID == nil,
              app.pendingSignedSnapshot == nil, app.signedArtifactStatus == .installed,
              app.lastInstalledAt != nil, let path = app.signedIPARelativePath, !path.isEmpty,
              let digest = app.signedIPASHA256, !digest.isEmpty else { return nil }
        return (path, digest)
    }

    static func canOffer(_ app: AppRecord, devicePermission: Bool? = nil, now: Date = Date()) -> Bool {
        permission(for: app, devicePermission: devicePermission, now: now) == true
    }

    // Unknown evidence hides discovery affordances. Keep it distinct from an explicit
    // denial when an existing LiveContainer session requests the verified host.
    static func permission(for app: AppRecord, devicePermission: Bool? = nil, now: Date = Date()) -> Bool? {
        let id = Install(app).bundleID
        guard app.belongsInInstalledList, !app.isSeal, app.replacesInstalledAppID == nil,
              isTarget(id) else { return false }
        let main = app.signingTargets.first { $0.bundleIdentifier.caseInsensitiveCompare(id) == .orderedSame }
        if let expires = main?.profileExpirationDate ?? app.provisioningProfileExpirationDate ?? app.expiryDate,
           expires <= now { return false }
        if let policy = main?.entitlements[key], !allows(policy) { return false }
        if let devicePermission { return devicePermission }
        guard let main else { return nil }
        if let team = app.signingTeamID, team.caseInsensitiveCompare(main.teamIdentifier) != .orderedSame { return false }
        guard let actual = main.signedPermissions else { return nil }
        return allows(actual[key])
    }
}
