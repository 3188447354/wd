import Foundation
import Testing
@testable import Seal

struct CertificateOTAStageTests {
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
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app))
        let expected = app
        let ready = SignedArtifactSnapshot.afterUserConfirmedOTACancellation(app, expected: expected)
        #expect(ready?.signedArtifactStatus == .available)
        #expect(ready?.pendingSignedSnapshot?.installAttemptID == nil)
        #expect(ready?.signedIPASHA256 == "new")
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(SignedArtifactSnapshot.afterUserConfirmedOTACancellation(app, expected: expected) == nil)
        app = expected
        app.signedArtifactStatus = .installed
        #expect(SignedArtifactSnapshot.afterUserConfirmedOTACancellation(app, expected: expected) == nil)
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
