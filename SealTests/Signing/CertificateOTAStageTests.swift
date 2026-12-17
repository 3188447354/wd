import Foundation
import Testing
@testable import Seal

struct CertificateOTAStageTests {
    @Test
    func waitActionsFollowSystemHandoff() {
        #expect(!CertificateInstallWaitActions(paused: false, replacingSelf: false).showsCheck)
        #expect(CertificateInstallWaitActions(paused: true, replacingSelf: false).showsCheck)
        #expect(!CertificateInstallWaitActions(paused: false, replacingSelf: true).showsCheck)
        #expect(!CertificateInstallWaitActions(paused: true, replacingSelf: true).showsCheck)
    }

    @Test(arguments: [AppState.imported, .installed], [true, false])
    func freshCertificatePackageCanSubmitOnce(original: AppState, isSeal: Bool) {
        let draft = PendingSignedSnapshot(
            expiryDate: .distantFuture, provisioningProfileUUID: nil,
            provisioningProfileName: nil, provisioningProfileCreationDate: nil,
            provisioningProfileExpirationDate: nil, certificateSerialNumber: "CD",
            signingTargets: [], extensionSnapshots: []
        )
        var app = AppRecord(
            originalBundleIdentifier: "org.example.app", name: "Example",
            version: "2.0", buildNumber: "1", size: 42, state: original,
            certificateSerialNumber: "AB", capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
            ipaRelativePath: "Apps/Example.ipa",
            signedIPARelativePath: "Apps/Signed.ipa", signedIPASHA256: "old",
            signedIPAFileSize: 10, signedIPAModificationDate: .distantPast,
            signedArtifactStatus: .awaitingVerification,
            lastInstallFailureCode: "previous", lastInstallFailureReason: "previous",
            hasPendingSelfUpdateSource: isSeal, isSeal: isSeal, importedAt: Date(),
            pendingSignedSnapshot: draft
        )

        SignedArtifactSnapshot.stageCertificateIPA(in: &app, sha256: "new", originalState: original)

        #expect(app.signedArtifactStatus == .available)
        #expect(!SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app))
        #expect(app.state == (original == .installed ? AppState.installed : .signed))
        #expect(app.signedIPASHA256 == "new")
        #expect(app.signedIPAFileSize == nil)
        #expect(app.signedIPAModificationDate == nil)
        #expect(app.lastInstallFailureCode == nil)
        #expect(app.lastInstallFailureReason == nil)
        #expect(app.certificateSerialNumber == "AB")
        #expect(app.pendingSignedSnapshot == draft)

        // Older persisted submissions may not have an attempt ID.
        app.signedArtifactStatus = .awaitingVerification
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app))
        #expect(!SignedArtifactSnapshot.canRecheckUnconfirmedOTA(app, now: .distantFuture))
    }

    @Test(arguments: [false, true])
    func reopeningRequiresBothExpiryAndInstallationEvidence(publicOTA: Bool) throws {
        let submitted = Date()
        let attempt = UUID()
        var app = pendingApp()
        app.mappedBundleIdentifier = app.originalBundleIdentifier
        app.signedArtifactStatus = .awaitingVerification
        app.pendingSignedSnapshot?.installAttemptID = attempt
        app.pendingSignedSnapshot?.otaSubmittedAt = submitted
        app.pendingSignedSnapshot?.usesPublicOTA = publicOTA
        let entry = InstallRecoveryJournalEntry(
            attemptID: attempt, appRecordID: app.id, replacesInstalledRecordID: nil,
            bundleIdentifier: app.originalBundleIdentifier, relatedBundleIdentifiers: [],
            expectedVersion: app.version, expectedBuildNumber: app.buildNumber, teamIdentifier: nil,
            markerVersion: 2, artifactMarker: "target", canReconcileFromInventory: true,
            pendingSnapshot: app.pendingSignedSnapshot, expiryDate: nil,
            wasInstalledBeforeAttempt: false, startedAt: submitted
        )
        let deadline = submitted.addingTimeInterval(publicOTA ? 3600 : 180)
        let expected = app
        func checked(_ current: AppRecord, missing: Bool = false, marker: String? = nil,
                     receipt: InstallRecoveryJournalEntry? = nil, at time: Date? = nil) -> AppRecord? {
            SignedArtifactSnapshot.afterUnconfirmedOTACheck(
                current, expected: expected, entry: receipt ?? entry, confirmedMissing: missing,
                installedMarker: marker, now: time ?? deadline
            )
        }
        #expect(checked(app, missing: true, at: submitted.addingTimeInterval(-1)) == nil)
        #expect(checked(app, missing: true, at: deadline.addingTimeInterval(-1)) == nil)
        #expect(checked(app) == nil)
        #expect(checked(app, marker: "target") == nil)
        let ready = try #require(checked(app, missing: true))
        #expect(ready.signedArtifactStatus == .available)
        #expect(ready.pendingSignedSnapshot?.installAttemptID == nil)
        #expect(ready.pendingSignedSnapshot?.otaSubmittedAt == nil)
        #expect(ready.pendingSignedSnapshot?.usesPublicOTA == nil)
        #expect(ready.signedIPASHA256 == app.signedIPASHA256)
        #expect(ready.signedIPARelativePath == app.signedIPARelativePath)
        #expect(ready.pendingSignedSnapshot?.certificateSerialNumber == "CD")
        #expect(checked(app, marker: "old") == ready)
        var changed = entry
        changed.phase = .appRecordCommitted
        #expect(checked(app, missing: true, receipt: changed) == nil)
        changed = entry
        changed.selfOTASubmitter = InstallRecoveryJournalEntry.processToken
        #expect(checked(app, marker: "old", receipt: changed) == nil)
        changed.selfOTASubmitter = UUID()
        #expect(checked(app, missing: true, receipt: changed) == nil)
        #expect(checked(app, marker: "old", receipt: changed) == ready)
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(checked(app, missing: true) == nil)
        app = expected
        app.signedIPASHA256 = "another"
        #expect(checked(app, missing: true) == nil)
        app = expected
        app.signedArtifactStatus = .installed
        #expect(checked(app, missing: true) == nil)
    }

    @Test
    func cachedIPAHasAnAttemptSnapshotWithoutReplacingAnExistingDraft() throws {
        var app = pendingApp()
        app.certificateSerialNumber = "installed"
        let draft = app.pendingSignedSnapshot
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &app)
        #expect(app.pendingSignedSnapshot == draft)
        app.pendingSignedSnapshot = nil
        app.provisioningProfileUUID = "installed-profile"
        app.extensions = [.init(name: "Widget", originalBundleIdentifier: "org.example.widget",
                                mappedBundleIdentifier: "org.example.widget", provisioningProfileUUID: "widget-profile")]
        let previous = app
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &app)
        let snapshot = try #require(app.pendingSignedSnapshot)
        #expect(snapshot.certificateSerialNumber == "installed")
        #expect(snapshot.extensionSnapshots.first?.provisioningProfileUUID == "widget-profile")
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(app.pendingSignedSnapshot?.installAttemptID != nil)
        #expect(SignedArtifactSnapshot.installationValidationRecord(from: app) == previous)
    }

    @Test
    func verificationDeadlineDoesNotEnableAnotherSubmission() throws {
        let now = Date()
        var app = pendingApp()
        app.signedArtifactStatus = .awaitingVerification
        app.pendingSignedSnapshot?.otaSubmittedAt = now
        app.pendingSignedSnapshot?.usesPublicOTA = true
        let restored = try JSONDecoder().decode(AppRecord.self, from: JSONEncoder().encode(app))
        #expect(restored.pendingSignedSnapshot?.usesPublicOTA == true)
        #expect(restored.pendingSignedSnapshot?.otaSubmittedAt == now)
        #expect(SignedArtifactSnapshot.isWithinOTACheckWindow(now, now: now.addingTimeInterval(179)))
        #expect(!SignedArtifactSnapshot.isWithinOTACheckWindow(now, now: now.addingTimeInterval(180)))
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(restored))
        SignedArtifactSnapshot.markCustomizationChanged(in: &app)
        #expect(app == restored)
    }

    @Test
    func customizationSurvivesReopeningAndStopsCachedInstall() throws {
        var app = pendingApp()
        #expect(SignedArtifactSnapshot.canReuseCustomization(app))
        app.preferredDisplayName = "New"
        SignedArtifactSnapshot.markCustomizationChanged(in: &app)
        let restored = try JSONDecoder().decode(AppRecord.self, from: JSONEncoder().encode(app))
        #expect(!SignedArtifactSnapshot.canReuseCustomization(restored))
        #expect(restored.pendingSignedSnapshot?.certificateSerialNumber == "CD")
        #expect(restored.signedIPASHA256 == "old")
        app.pendingSignedSnapshot = nil
        SignedArtifactSnapshot.markCustomizationChanged(in: &app)
        #expect(!app.hasSignedArtifact)
        #expect(app.belongsInUnsignedList)
    }

    private func pendingApp() -> AppRecord {
        AppRecord(originalBundleIdentifier: "org.example", name: "Example", version: "1", buildNumber: "1",
                  size: 42, state: .signed, capabilityValidationStatus: AppRecord.importedCertificateValidationStatus,
                  ipaRelativePath: "Apps/source.ipa", signedIPARelativePath: "Apps/signed.ipa",
                  signedIPASHA256: "old", signedArtifactStatus: .available, isSeal: false, importedAt: Date(),
                  pendingSignedSnapshot: PendingSignedSnapshot(
                    expiryDate: nil, provisioningProfileUUID: nil, provisioningProfileName: nil,
                    provisioningProfileCreationDate: nil, provisioningProfileExpirationDate: nil,
                    certificateSerialNumber: "CD", signingTargets: [], extensionSnapshots: []
                  ))
    }
}
