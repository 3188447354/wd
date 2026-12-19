import Foundation
import XCTest
@testable import Seal

final class JITCompatibilityTests: XCTestCase {
    private let id = "org.example.host.team"
    private func target(_ bundleID: String, _ permission: Bool?, profile: Bool = true) -> SigningTargetRecord {
        SigningTargetRecord(bundleIdentifier: bundleID, profileUUID: nil, profileName: nil,
                            profileCreationDate: nil, profileExpirationDate: .distantFuture,
                            teamIdentifier: "TEAM", certificateSerialNumbers: [], deviceIdentifiers: [],
                            entitlements: ["get-task-allow": .bool(profile)],
                            signedPermissions: permission.map { ["get-task-allow": .bool($0)] })
    }

    private func app(_ target: SigningTargetRecord?, isSeal: Bool = false) -> AppRecord {
        AppRecord(originalBundleIdentifier: "org.example.host", mappedBundleIdentifier: id,
                  name: "Test", version: "1", buildNumber: "1", size: 1024, state: .installed,
                  signingTeamID: "TEAM", signingTargets: target.map { [$0] } ?? [],
                  ipaRelativePath: "test.ipa", isSeal: isSeal, importedAt: .distantPast)
    }

    func testDevicePermissionNeedsExplicitEntitlement() {
        XCTAssertNil(JITEligibility.permission(in: nil))
        XCTAssertNil(JITEligibility.permission(in: [:]))
        XCTAssertEqual(JITEligibility.permission(in: [:], completeSignature: true), false)
        XCTAssertNil(JITEligibility.permission(in: nil, completeSignature: true))
        XCTAssertEqual(JITEligibility.permission(in: ["get-task-allow": true]), true)
        XCTAssertEqual(JITEligibility.permission(in: ["get-task-allow": NSNumber(value: 1)]), true)
        XCTAssertEqual(JITEligibility.permission(in: ["get-task-allow": false]), false)
        XCTAssertEqual(JITEligibility.permission(in: ["get-task-allow": "true"]), false)
        XCTAssertEqual(JITEligibility.permission(in: ["get-task-allow": 2]), false)
    }

    func testPartialSystemPermissionsPreserveConfirmedMainAfterInstall() throws {
        var record = app(nil)
        let main = target(id, true)
        record.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: .distantFuture, provisioningProfileUUID: nil, provisioningProfileName: nil,
            provisioningProfileCreationDate: nil, provisioningProfileExpirationDate: nil,
            certificateSerialNumber: nil, signingTargets: [target(id + ".helper", false), main],
            extensionSnapshots: [])
        XCTAssertFalse(JITEligibility.canOffer(record))
        record.commitPendingSnapshot()
        let restored = try JSONDecoder().decode(AppRecord.self, from: JSONEncoder().encode(record))
        var evidence = JITEligibility.Evidence()
        let partial = JITEligibility.permission(in: ["application-identifier": "TEAM." + id])
        XCTAssertNil(partial)
        evidence.observeLocal(.incomplete)
        evidence.observeInventory(matches: true, permission: partial)
        XCTAssertTrue(JITEligibility.canOffer(restored, devicePermission: evidence.permission))
        XCTAssertFalse(JITEligibility.canOffer(app(target(id, nil)), devicePermission: evidence.permission))
    }

    func testExplicitDenialAndSubsequentRefreshAreSourceSpecific() {
        var evidence = JITEligibility.Evidence()
        evidence.observeLocal(.permission(false))
        evidence.observeLocal(.incomplete)
        XCTAssertEqual(evidence.permission, false)
        evidence.observeLocal(.permission(true))
        XCTAssertEqual(evidence.permission, true)
        evidence.observeInventory(matches: true, permission: false)
        evidence.observeLocal(.permission(true))
        evidence.observeInventory(matches: true, permission: nil)
        XCTAssertEqual(evidence.permission, false)
        evidence.observeInventory(matches: true, permission: true)
        XCTAssertEqual(evidence.permission, true)
        evidence.observeLocal(.permission(false))
        XCTAssertEqual(evidence.permission, false)
    }

    func testMissingTargetAndEmptyProxyDoNotVetoTheInstalledSignature() throws {
        var record = app(target(id, true))
        record.version = "2.7"
        record.buildNumber = "134"
        record.lastInstalledAt = Date()
        record.signedArtifactStatus = .installed
        record.signingTargets += [target(id + ".helper", true), target(id + ".widget", true)]
        var evidence = JITEligibility.Evidence()
        let unavailable = try XCTUnwrap(JITEligibility.LocalObservation.status(
            installed: false, placeholder: false, matches: true
        ))
        XCTAssertEqual(unavailable, .unavailable)
        evidence.observeLocal(unavailable)
        evidence.observeInventory(matches: nil, permission: nil)
        XCTAssertNil(evidence.permission)
        XCTAssertTrue(JITEligibility.canOffer(record, devicePermission: evidence.permission))
        record.signingTargets.removeFirst()
        XCTAssertFalse(JITEligibility.canOffer(record, devicePermission: evidence.permission))
        evidence.observeInventory(matches: true, permission: false)
        evidence.observeInventory(matches: nil, permission: nil)
        XCTAssertEqual(evidence.permission, false)
    }

    func testUnavailableIsDifferentFromPlaceholderOrMismatchedInstall() throws {
        typealias Observation = JITEligibility.LocalObservation
        let record = app(target(id, true))
        XCTAssertNil(Observation.status(installed: true, placeholder: false, matches: true))
        let placeholder = try XCTUnwrap(Observation.status(installed: false, placeholder: true, matches: true))
        let mismatch = try XCTUnwrap(Observation.status(installed: true, placeholder: false, matches: false))
        XCTAssertEqual(placeholder, .placeholder)
        XCTAssertEqual(mismatch, .mismatch)
        for status in [placeholder, mismatch] {
            var evidence = JITEligibility.Evidence()
            evidence.observeLocal(status)
            evidence.observeLocal(.unavailable)
            XCTAssertFalse(JITEligibility.canOffer(record, devicePermission: evidence.permission))
            evidence.observeLocal(.permission(true))
            XCTAssertTrue(JITEligibility.canOffer(record, devicePermission: evidence.permission))
        }
    }

    func testProfileRenewalKeepsSelectionAndRechecksCurrentPolicy() {
        var record = app(target(id, true))
        record.provisioningProfileUUID = UUID().uuidString
        record.lastInstalledAt = Date()
        let selection = JITEligibility.Install(record)
        record.provisioningProfileUUID = UUID().uuidString
        XCTAssertTrue(selection.matches(record, requestedID: id))
        XCTAssertTrue(JITEligibility.canOffer(record))
        record.signingTargets = [target(id, true, profile: false)]
        XCTAssertFalse(JITEligibility.canOffer(record, devicePermission: true))
        record.lastInstalledAt = record.lastInstalledAt?.addingTimeInterval(1)
        XCTAssertFalse(selection.matches(record, requestedID: id))
        record.lastInstalledAt = nil
        let legacy = JITEligibility.Install(record)
        record.provisioningProfileUUID = UUID().uuidString
        XCTAssertFalse(legacy.matches(record, requestedID: id))
    }

    func testAChangedInstallationCannotBorrowPermissionsFromEarlierScans() {
        let key = JITEligibility.Install(app(target(id, true)))
        XCTAssertTrue(key.matchesMetadata(version: "1", build: "1", team: "team"))
        XCTAssertTrue(key.matchesMetadata(version: nil, build: "", team: nil))
        XCTAssertFalse(key.matchesMetadata(version: "2", build: "1", team: "TEAM"))
        XCTAssertFalse(key.matchesMetadata(version: "1", build: "2", team: "TEAM"))
        XCTAssertFalse(key.matchesMetadata(version: "1", build: "1", team: "OTHER"))
        var evidence = JITEligibility.Evidence(local: true, artifact: true)
        evidence.observeInventory(matches: false, permission: true)
        XCTAssertEqual(evidence.permission, false)
        evidence.observeInventory(matches: true, permission: nil)
        XCTAssertNil(evidence.permission)
    }

    func testOnlyConfirmedSignedPackageCanRestoreMissingPermissions() {
        var record = app(target(id, nil))
        record.lastInstalledAt = Date()
        record.signedIPARelativePath = "signed.ipa"
        record.signedArtifactStatus = .installed
        XCTAssertNil(JITEligibility.installedArtifact(record))
        record.signedIPASHA256 = String(repeating: "a", count: 64)
        XCTAssertEqual(JITEligibility.installedArtifact(record)?.path, "signed.ipa")
        record.signedArtifactStatus = .available
        XCTAssertNil(JITEligibility.installedArtifact(record))
        record.signedArtifactStatus = .installed
        record.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: nil, provisioningProfileUUID: nil, provisioningProfileName: nil,
            provisioningProfileCreationDate: nil, provisioningProfileExpirationDate: nil,
            certificateSerialNumber: nil, signingTargets: [target(id, true)], extensionSnapshots: [])
        XCTAssertNil(JITEligibility.installedArtifact(record))
    }

    func testJITActionStaysBoundToTheSelectedInstallation() {
        var record = app(target(id, true))
        let selected = JITEligibility.Install(record)
        XCTAssertTrue(selected.matches(record, requestedID: id))
        XCTAssertFalse(selected.matches(record, requestedID: id + ".clone"))
        XCTAssertFalse(selected.matches(app(target(id, true)), requestedID: id))
        record.lastInstalledAt = Date()
        XCTAssertFalse(selected.matches(record, requestedID: id))
    }

    func testAnUpdateWaitingToReplaceTheInstalledAppCannotOfferJIT() {
        var update = app(target(id, true))
        update.replacesInstalledAppID = UUID()
        XCTAssertFalse(JITEligibility.canOffer(update, devicePermission: true))
    }

    func testUnknownAndDeniedEvidenceAreDistinct() {
        var record = app(target(id, nil))
        XCTAssertNil(JITEligibility.permission(for: record))
        XCTAssertEqual(JITEligibility.permission(for: record, devicePermission: false), false)
        record.signingTargets = [target(id, true)]
        record.signingTeamID = "DIFFERENT"
        XCTAssertEqual(JITEligibility.permission(for: record), false)
        record.signingTeamID = "TEAM"
        XCTAssertEqual(JITEligibility.permission(for: record), true)
    }

    func testMainBinaryAndDevicePrecedence() {
        var record = app(target(id, true))
        XCTAssertTrue(JITEligibility.canOffer(record))
        XCTAssertFalse(JITEligibility.canOffer(record, devicePermission: false))
        record.capabilityValidationStatus = AppRecord.importedCertificateValidationStatus
        XCTAssertTrue(JITEligibility.canOffer(record))
        record.signingTargets = [target(id, nil)]
        XCTAssertFalse(JITEligibility.canOffer(record))
        XCTAssertTrue(JITEligibility.canOffer(record, devicePermission: true))
        record.signingTargets = [target(id, true, profile: false)]
        XCTAssertFalse(JITEligibility.canOffer(record))
        record.signingTargets = [target(id + ".widget", true), target(id, false)]
        XCTAssertFalse(JITEligibility.canOffer(record))
        record.signingTargets = [target(id + ".widget", true)]
        XCTAssertFalse(JITEligibility.canOffer(record))
    }

    func testUnknownExpiredAndSelfAreHidden() {
        var record = app(nil)
        XCTAssertFalse(JITEligibility.canOffer(record))
        XCTAssertTrue(JITEligibility.canOffer(record, devicePermission: true))
        record.expiryDate = .distantPast
        XCTAssertFalse(JITEligibility.canOffer(record, devicePermission: true))
        XCTAssertFalse(JITEligibility.canOffer(app(target(id, true), isSeal: true), devicePermission: true))
        XCTAssertFalse(JITEligibility.isTarget(id, runningID: id.uppercased()))
        XCTAssertFalse(JITEligibility.isTarget(""))
    }

    func testPendingIPAAndDraftDoNotChangeInstalledIdentity() {
        var record = app(target(id, false))
        let key = JITEligibility.Install(record)
        record.preferredBundleIdentifier = "org.example.draft"
        record.pendingSignedSnapshot = PendingSignedSnapshot(
            expiryDate: nil, provisioningProfileUUID: nil, provisioningProfileName: nil,
            provisioningProfileCreationDate: nil, provisioningProfileExpirationDate: nil,
            certificateSerialNumber: nil, signingTargets: [target(id, true)], extensionSnapshots: [])
        XCTAssertEqual(key, JITEligibility.Install(record))
        XCTAssertFalse(JITEligibility.canOffer(record))
        record.lastInstalledAt = Date()
        XCTAssertNotEqual(key, JITEligibility.Install(record))
    }

    func testAssignmentIsolationAndAutomaticReset() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        JITScriptLibrary.assign(.bundled("legacy"), to: id, defaults: defaults)
        XCTAssertEqual(JITScriptLibrary.assignment(for: id.uppercased(), defaults: defaults), .bundled("legacy"))
        XCTAssertEqual(JITScriptLibrary.assignment(for: id + ".clone", defaults: defaults), .automatic)
        JITScriptLibrary.assign(.automatic, to: id, defaults: defaults)
        XCTAssertEqual(JITScriptLibrary.assignment(for: id, defaults: defaults), .automatic)
    }

    func testLinksCannotRequestCustomCodeOrOverrideLocalAssignment() {
        let custom = JITScriptLibrary.Choice.local(name: "custom.js", digest: "example")
        func resolve(_ selection: VerifiedJITScript.Selection?) -> JITScriptLibrary.Choice? {
            VerifiedJITScript.resolve(selection, assignment: custom, appName: "UTM", bundleID: id)
        }
        XCTAssertEqual(resolve(nil), custom)
        XCTAssertEqual(resolve(.automatic), .bundled("legacy"))
        XCTAssertEqual(resolve(.bundled("Geode")), .bundled("Geode"))
        XCTAssertNil(resolve(.unsupported))
        XCTAssertNil(resolve(.bundled("custom.js")))
    }

    func testNoPathsOrBuiltinShadowing() {
        for name in ["../example.js", "scripts/test.js", "sub\\test.js", "/a.js", ".js", ".bad.js",
                     "UniVersal.js", "legacy.JS", "Geode.js", "maciOS.js", "example.js ", "demo.txt"] {
            XCTAssertFalse(JITScriptLibrary.validName(name), name)
        }
        XCTAssertTrue(JITScriptLibrary.validName("示例.js"))
    }

    func testScriptImportIsBoundToContentsAndNeverAutoRuns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = JITScriptLibrary(directory: root.appendingPathComponent("private"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("example.js")
        try Data("throw new Error('not executed');".utf8).write(to: file)
        let name = try library.importFile(file)
        XCTAssertEqual(name, "example.js")
        XCTAssertEqual(try library.importFile(file), "example (2).js")
        XCTAssertEqual(JITScriptLibrary.assignment(for: id, defaults: defaults), .automatic)
        let choice = try library.selection(name)
        XCTAssertEqual(try library.trustedSource(for: choice), "throw new Error('not executed');")
        JITScriptLibrary.assign(choice, to: id, defaults: defaults)
        XCTAssertThrowsError(try library.save("function (", named: name, replacing: true, defaults: defaults))
        XCTAssertNoThrow(try library.trustedSource(for: choice))
        try library.save("1 + 1", named: name, replacing: true, defaults: defaults)
        XCTAssertEqual(JITScriptLibrary.assignment(for: id, defaults: defaults), .automatic)
        XCTAssertThrowsError(try library.trustedSource(for: choice))
        JITScriptLibrary.assign(try library.selection(name), to: id, defaults: defaults)
        try library.delete(name, defaults: defaults)
        XCTAssertEqual(JITScriptLibrary.assignment(for: id, defaults: defaults), .automatic)
        XCTAssertEqual(try library.scripts(), ["example (2).js"])
    }

    func testMalformedOrOversizeInputIsRejected() throws {
        XCTAssertThrowsError(try JITScriptLibrary.validate(""))
        XCTAssertThrowsError(try JITScriptLibrary.validate("1\0+1"))
        XCTAssertThrowsError(try JITScriptLibrary.validate(String(repeating: "a", count: 1_048_577)))
    }
}
