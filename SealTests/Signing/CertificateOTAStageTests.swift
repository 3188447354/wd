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
            certificateSerialNumber: "AB", ipaRelativePath: "Apps/Example.ipa",
            signedIPARelativePath: "Apps/Signed.ipa", signedIPASHA256: "old",
            signedIPAFileSize: 10, signedIPAModificationDate: .distantPast,
            signedArtifactStatus: .awaitingVerification,
            lastInstallFailureCode: "previous", lastInstallFailureReason: "previous",
            hasPendingSelfUpdateSource: isSeal, isSeal: isSeal, importedAt: Date(),
            pendingSignedSnapshot: draft
        )

        SignedArtifactSnapshot.stageCertificateIPA(in: &app, sha256: "new", originalState: original)

        #expect(app.signedArtifactStatus == .available)
        #expect(!SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app, explicitRetry: false))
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
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app, explicitRetry: false))
        app.pendingSignedSnapshot?.installAttemptID = UUID()
        #expect(SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app, explicitRetry: false))
        #expect(!SignedArtifactSnapshot.shouldWaitForSubmittedOTA(app, explicitRetry: true))
    }
}
