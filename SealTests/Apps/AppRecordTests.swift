import Foundation
import Testing
@testable import Seal

struct AppRecordTests {
    @Test
    func importedRecordPreservesParsedMetadata() {
        let appID = UUID()
        let extensionID = UUID()
        let importedAt = Date(timeIntervalSince1970: 1_750_000_000)
        let appExtension = AppExtensionRecord(
            id: extensionID,
            name: "Share",
            originalBundleIdentifier: "com.example.demo.share",
            kind: .share
        )

        let record = AppRecord(
            id: appID,
            originalBundleIdentifier: "com.example.demo",
            name: "Demo",
            version: "1.2.3",
            buildNumber: "45",
            size: 12_345,
            state: .imported,
            ipaRelativePath: "Apps/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/Original.ipa",
            importedAt: importedAt,
            extensions: [appExtension]
        )

        #expect(record.id == appID)
        #expect(record.originalBundleIdentifier == "com.example.demo")
        #expect(record.name == "Demo")
        #expect(record.version == "1.2.3")
        #expect(record.buildNumber == "45")
        #expect(record.size == 12_345)
        #expect(record.state == .imported)
        #expect(record.importedAt == importedAt)
        #expect(record.extensions == [appExtension])
        #expect(record.isSeal == false)
        #expect(record.isPinned == false)
    }


    @Test
    func signedButNotInstalledRecordLocksSigningIdentity() {
        let expiration = Date(timeIntervalSinceNow: 86_400)
        let record = AppRecord(
            originalBundleIdentifier: "com.example.original",
            mappedBundleIdentifier: "com.example.signed",
            name: "Pending Install",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .failedRecoverable,
            accountID: UUID(),
            signingTeamID: "TEAM123",
            certificateSerialNumber: "ABCDEF123456",
            signedDeviceIdentifier: "UDID-123",
            provisioningProfileExpirationDate: expiration,
            ipaRelativePath: "Apps/pending/Original.ipa",
            signedIPARelativePath: "Apps/pending/Signed.ipa",
            importedAt: Date()
        )

        #expect(record.hasPersistedSigningIdentity)
        #expect(record.requiresLockedSigningIdentity)
    }

    @Test
    func previouslyInstalledRecordStaysInInstalledListDuringRenewal() {
        let record = AppRecord(
            originalBundleIdentifier: "com.example.installed",
            mappedBundleIdentifier: "com.example.installed.seal",
            name: "Installed",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .signing,
            lastInstalledAt: Date(timeIntervalSince1970: 1_800_000_000),
            ipaRelativePath: "Apps/installed/Original.ipa",
            signedIPARelativePath: "Apps/installed/Signed.ipa",
            signedIPASHA256: String(repeating: "a", count: 64),
            signedArtifactStatus: .installFailed,
            importedAt: Date()
        )

        #expect(record.belongsInInstalledList)
        #expect(record.belongsInSignedList == false)
        #expect(record.belongsInUnsignedList == false)
    }

    @Test
    func unmarkedDeviceRecoveryStaysOutOfAllAppLists() {
        var record = AppRecord(
            originalBundleIdentifier: "com.example.other",
            mappedBundleIdentifier: "com.example.other.TEAM123456",
            name: "Other App",
            version: "1.0",
            buildNumber: "1",
            size: 0,
            state: .installed,
            signingTeamID: "TEAM123456",
            ipaRelativePath: "Apps/other/Original.ipa",
            needsIPAImport: true,
            importedAt: Date(),
            importWarnings: [AppRecord.deviceRecoveryWarning]
        )

        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInSignedList == false)
        #expect(record.belongsInUnsignedList == false)
        #expect(record.isSealManagedRenewalCandidate == false)

        record.needsIPAImport = false
        record.importWarnings = []
        #expect(record.belongsInInstalledList == false)

        record.needsIPAImport = true
        record.importWarnings = [AppRecord.deviceRecoveryWarning]
        record.installedAppMarkerVersion = SealInstalledAppMarker.version
        #expect(record.belongsInInstalledList)
        #expect(record.isSealManagedRenewalCandidate)
    }

    @Test
    func originalIPAMissingFromSealInstallDoesNotHideItsRecord() {
        let record = AppRecord(
            originalBundleIdentifier: "com.example.managed",
            mappedBundleIdentifier: "com.example.managed.TEAM123456",
            name: "Managed App",
            version: "1.0",
            buildNumber: "1",
            size: 0,
            state: .installed,
            signingTeamID: "TEAM123456",
            lastInstalledAt: Date(),
            ipaRelativePath: "Apps/managed/Original.ipa",
            needsIPAImport: true,
            importedAt: Date(),
            importWarnings: [AppRecord.deviceRecoveryWarning]
        )

        #expect(record.belongsInInstalledList)
    }

    @Test
    func signedButNeverInstalledRemainsInPendingListUntilInstalled() {
        var record = AppRecord(
            originalBundleIdentifier: "com.example.pending",
            mappedBundleIdentifier: "com.example.pending.seal",
            name: "Pending",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .signed,
            ipaRelativePath: "Apps/pending/Original.ipa",
            signedIPARelativePath: "Apps/pending/Signed.ipa",
            signedIPASHA256: String(repeating: "b", count: 64),
            signedArtifactStatus: .available,
            importedAt: Date()
        )

        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInSignedList)
        #expect(record.belongsInUnsignedList == false)

        record.signedArtifactStatus = .expired
        #expect(record.belongsInSignedList == false)
        record.capabilityValidationStatus = AppRecord.importedCertificateValidationStatus
        #expect(record.belongsInSignedList)
    }

    @Test
    func importedRecordOnlyAppearsInUnsignedList() {
        let record = AppRecord(
            originalBundleIdentifier: "com.example.imported",
            name: "Imported",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .imported,
            ipaRelativePath: "Apps/imported/Original.ipa",
            importedAt: Date()
        )

        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInSignedList == false)
        #expect(record.belongsInUnsignedList)
    }

    @Test
    func damagedSignedArtifactReturnsToUnsignedListForResigning() {
        let record = AppRecord(
            originalBundleIdentifier: "com.example.damaged",
            name: "Damaged",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .signed,
            ipaRelativePath: "Apps/damaged/Original.ipa",
            signedIPARelativePath: "Apps/damaged/Signed.ipa",
            signedIPASHA256: String(repeating: "c", count: 64),
            signedArtifactStatus: .damaged,
            importedAt: Date()
        )

        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInSignedList == false)
        #expect(record.belongsInUnsignedList)
    }

    @Test
    func userIdentityKeysNormalizeBundleIdentifiersForDuplicateSuppression() {
        let record = AppRecord(
            originalBundleIdentifier: " COM.EXAMPLE.APP ",
            mappedBundleIdentifier: "com.example.app.seal.TEAM",
            name: "Demo",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            ipaRelativePath: "Apps/demo/Original.ipa",
            preferredBundleIdentifier: "com.example.app",
            importedAt: Date()
        )

        #expect(record.userIdentityKeys.contains("com.example.app"))
        #expect(record.userIdentityKeys.contains("com.example.app.seal.team"))
        #expect(record.userIdentityKeys.count == 2)
    }

    @Test(arguments: [
        (AppState.imported, "imported"),
        (AppState.preflightPassed, "preflightPassed"),
        (AppState.signed, "signed"),
        (AppState.installed, "installed"),
        (AppState.failedRecoverable, "failedRecoverable"),
        (AppState.failedFinal, "failedFinal")
    ])
    func appStateHasStablePersistenceValue(state: AppState, rawValue: String) {
        #expect(state.rawValue == rawValue)
        #expect(AppState(rawValue: rawValue) == state)
    }

    @Test
    func importFailureContainsOneRecoveryAction() {
        let failure = ImportFailure(
            title: "无法读取 IPA",
            reason: "未找到应用信息",
            recovery: "选择其他 IPA",
            code: "SEAL-IPA-101"
        )

        #expect(failure.title == "无法读取 IPA")
        #expect(failure.reason == "未找到应用信息")
        #expect(failure.recovery == "选择其他 IPA")
        #expect(failure.code == "SEAL-IPA-101")
    }

    // MARK: - 2026-10-09 覆盖更新重设计：列表互斥性

    @Test
    func pendingSealUpdateBelongsInUnsignedList() {
        // Seal 待签名更新包：不进已安装，只进待签名
        let oldID = UUID()
        var record = AppRecord(
            originalBundleIdentifier: "com.seal.app",
            name: "Seal",
            version: "1.0.0",
            buildNumber: "131",
            size: 10_000,
            state: .imported,
            ipaRelativePath: "Apps/NEW/Original.ipa",
            isSeal: true,
            importedAt: Date(),
            replacesInstalledAppID: oldID
        )
        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInUnsignedList == true)

        // 签名协调器会在安装完成前推进 transient state；该过程中不能让
        // 更新记录回到已安装页，和旧 Seal 并列。
        record.state = .signing
        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInUnsignedList == true)
    }

    @Test
    func installedSealBelongsInInstalledList() {
        // 正常已安装 Seal：进已安装，不进待签名
        let record = AppRecord(
            originalBundleIdentifier: "com.seal.app",
            name: "Seal",
            version: "1.0.0",
            buildNumber: "130",
            size: 10_000,
            state: .installed,
            ipaRelativePath: "Apps/OLD/Original.ipa",
            isSeal: true,
            importedAt: Date(),
            replacesInstalledAppID: nil
        )
        #expect(record.belongsInInstalledList == true)
        #expect(record.belongsInUnsignedList == false)
    }

    @Test
    func pendingNonSealUpdateBelongsInUnsignedList() {
        // 非 Seal 待签名更新包：不进已安装，只进待签名
        let oldID = UUID()
        let record = AppRecord(
            originalBundleIdentifier: "com.example.app",
            name: "Demo",
            version: "2.0",
            buildNumber: "20",
            size: 10_000,
            state: .imported,
            ipaRelativePath: "Apps/NEW/Original.ipa",
            isSeal: false,
            importedAt: Date(),
            replacesInstalledAppID: oldID
        )
        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInUnsignedList == true)
    }

    @Test
    func missingOnDeviceMovesSignedArtifactToPendingInstallWithoutDiscardingIt() {
        var record = AppRecord(
            originalBundleIdentifier: "com.example.installed",
            mappedBundleIdentifier: "com.example.installed.seal",
            name: "Installed",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            lastInstalledAt: Date(),
            ipaRelativePath: "Apps/installed/Original.ipa",
            signedIPARelativePath: "Apps/installed/Signed.ipa",
            signedIPASHA256: String(repeating: "a", count: 64),
            signedArtifactStatus: .installed,
            importedAt: Date()
        )

        record.markMissingOnDevice(preservingSignedArtifact: true)

        #expect(record.belongsInInstalledList == false)
        #expect(record.belongsInSignedList == true)
        #expect(record.belongsInUnsignedList == false)
        #expect(record.state == .signed)
        #expect(record.lastInstalledAt == nil)
        #expect(record.signedIPARelativePath == "Apps/installed/Signed.ipa")
        #expect(record.signedIPASHA256 == String(repeating: "a", count: 64))
        #expect(record.signedArtifactStatus == .available)
    }

    @Test
    func missingOnDeviceWithOriginalIPADropsTheOldSigningIdentity() throws {
        var record = AppRecord(
            originalBundleIdentifier: "com.example.installed",
            mappedBundleIdentifier: "com.example.installed.OLDTEAM",
            name: "Installed",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            accountID: UUID(),
            ipaRelativePath: "Apps/installed/Original.ipa",
            preferredBundleIdentifier: "com.example.installed.OLDTEAM",
            preferredDisplayName: "Custom Name",
            importedAt: Date()
        )

        record.markMissingOnDevice()

        #expect(BundleIDPolicy.isEditable(record))
        #expect(record.accountID == nil)
        #expect(record.mappedBundleIdentifier == nil)
        #expect(record.displayName == "Custom Name")
        #expect(try BundleIDPolicy.targetBundleIdentifier(for: record) == "com.example.installed")
    }

    @Test
    func clearingSignedArtifactKeepsInstalledRecordAndOriginalIPA() {
        var record = AppRecord(
            originalBundleIdentifier: "com.example.installed",
            mappedBundleIdentifier: "com.example.installed.seal",
            name: "Installed",
            version: "1.0",
            buildNumber: "1",
            size: 1,
            state: .installed,
            lastInstalledAt: Date(),
            ipaRelativePath: "Apps/installed/Original.ipa",
            signedIPARelativePath: "Apps/installed/Signed.ipa",
            signedIPASHA256: String(repeating: "a", count: 64),
            signedIPAFileSize: 4_096,
            signedIPAModificationDate: Date(),
            signedArtifactStatus: .installed,
            importedAt: Date()
        )

        record.clearSignedArtifact()

        #expect(record.ipaRelativePath == "Apps/installed/Original.ipa")
        #expect(record.belongsInInstalledList)
        #expect(record.signedIPARelativePath == nil)
        #expect(record.signedIPASHA256 == nil)
        #expect(record.signedIPAFileSize == nil)
        #expect(record.signedIPAModificationDate == nil)
        #expect(record.signedArtifactStatus == .missing)
    }
}

struct InstalledListRemovalTests {
    private func installed(mapped: String = "com.example.app.copy", selfApp: Bool = false, copy: Bool = false) -> AppRecord {
        let id = UUID()
        return AppRecord(
            id: id, originalBundleIdentifier: "com.example.app", mappedBundleIdentifier: mapped,
            name: "Demo", version: "1", buildNumber: "1", size: 4,
            state: .installed, expiryDate: .distantFuture, accountID: UUID(), lastInstalledAt: Date(),
            ipaRelativePath: "Apps/\(id)/Original.ipa", signedIPARelativePath: "Apps/\(id)/Signed.ipa",
            signedIPASHA256: "abcd", signedArtifactStatus: .installed,
            isSeal: selfApp, isStandaloneSealCopy: copy, importedAt: Date()
        )
    }

    @Test
    func activeExpiredAndPaidRecordsAreRemovableExceptSelfAndInFlight() {
        var app = installed()
        #expect(app.canRemoveFromInstalledList)
        app.expiryDate = .distantPast
        app.accountID = nil
        app.capabilityValidationStatus = "使用导入的描述文件"
        #expect(app.canRemoveFromInstalledList)
        #expect(!installed(selfApp: true).canRemoveFromInstalledList)
        app = installed(copy: true)
        #expect(app.canRemoveFromInstalledList)
        app.pendingFileTransactionID = UUID()
        #expect(!app.canRemoveFromInstalledList)
        app.pendingFileTransactionID = nil
        SignedArtifactSnapshot.ensureInstallSnapshot(in: &app)
        #expect(!app.canRemoveFromInstalledList)
        app.pendingSignedSnapshot = nil
        app.signedArtifactStatus = .awaitingVerification
        #expect(!app.canRemoveFromInstalledList)
        app.signedArtifactStatus = .installed
        for state in [AppState.preparingCertificate, .preparingProfiles, .signing, .waitingForInstallChannel, .installing, .verifying] {
            app.state = state
            #expect(!app.canRemoveFromInstalledList)
        }
    }

    @Test(arguments: ["original", "signed", "both", "neither"])
    func retainedPackageAndRecoveryAfterRemoval(files: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let markers = dir.appending(path: "Support/Removed.json")
        let fileStore = AppFileStore(documentsDirectory: dir, cacheDirectory: dir)
        var app = installed(mapped: "com.example.app.COPY")
        app.preferredBundleIdentifier = app.originalBundleIdentifier
        app.extensions = [AppExtensionRecord(name: "Share", originalBundleIdentifier: "com.example.app.share",
                                             mappedBundleIdentifier: "com.example.app.copy.share")]
        let other = installed(mapped: app.originalBundleIdentifier)
        let store = InMemoryAppStore(records: [app, other])
        let original = dir.appending(path: app.ipaRelativePath)
        let signed = dir.appending(path: try #require(app.signedIPARelativePath))
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files == "original" || files == "both" { try Data([1]).write(to: original) }
        if files == "signed" || files == "both" { try Data([2]).write(to: signed) }
        let updated = try await fileStore.recordAfterLeavingInstalledList(app)
        let retained = !updated.needsIPAImport || updated.hasSignedArtifact
        let removed = try await store.removeInstalledRecord(app, retaining: retained ? updated : nil, tombstoneURL: markers)
        #expect(removed)
        var oldCacheCheck = app
        oldCacheCheck.signedArtifactStatus = .missing
        let wroteOldState = try await store.saveReconciled(oldCacheCheck, ifCurrent: app)
        #expect(!wroteOldState)
        let records = await store.fetchAll()
        #expect(records.filter(\.belongsInInstalledList) == [other])
        let pending = records.first { $0.id == app.id }
        switch files {
        case "original", "both":
            #expect(pending?.belongsInUnsignedList == true)
            #expect(pending?.ipaRelativePath == app.ipaRelativePath)
            #expect(try Data(contentsOf: original) == Data([1]))
        case "signed":
            #expect(pending?.belongsInSignedList == true)
            #expect(pending?.signedIPARelativePath == app.signedIPARelativePath)
            #expect(try Data(contentsOf: signed) == Data([2]))
        default:
            #expect(pending == nil)
        }
        #expect(DismissedInstalledRecordTombstones.all(fileURL: markers) == ["com.example.app.copy", "com.example.app.copy.share"])
        let restarted = InMemoryAppStore(records: records)
        let stale = try await restarted.saveRecoveredInstallation(app, bundleID: "com.example.app.COPY", tombstoneURL: markers)
        #expect(!stale)
        #expect(await restarted.fetchAll() == records)
        #expect(DismissedInstalledRecordTombstones.remove(app.installedRemovalIdentifiers, fileURL: markers))
        let rediscovered = try await restarted.saveRecoveredInstallation(app, bundleID: "com.example.app.COPY", tombstoneURL: markers)
        #expect(rediscovered)
        #expect(await restarted.fetchAll().contains(app))
    }

    @Test
    func removalSurvivesReopeningTheLocalDatabase() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appending(path: "Apps.sqlite")
        let markers = dir.appending(path: "Removed.json")
        let app = installed()
        do {
            let store = try CoreDataAppStore(storeURL: db)
            try await store.save(app)
            let stored = try #require(try await store.fetchAll().first)
            var pending = stored
            pending.markMissingOnDevice()
            let removed = try await store.removeInstalledRecord(stored, retaining: pending, tombstoneURL: markers)
            #expect(removed)
        }
        let reopened = try CoreDataAppStore(storeURL: db)
        let stale = try await reopened.saveRecoveredInstallation(app, bundleID: "com.example.app.copy", tombstoneURL: markers)
        #expect(!stale)
        let records = try await reopened.fetchAll()
        #expect(records.count == 1)
        #expect(records.first?.id == app.id)
        #expect(records.first?.belongsInUnsignedList == true)
        #expect(records.first?.belongsInInstalledList == false)
    }

    @Test
    func onlyCommittedInstallOfTheSelectedCopyIsCleared() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = InstallRecoveryJournalStore(fileURL: url)
        var copy = installed()
        copy.preferredBundleIdentifier = copy.originalBundleIdentifier
        let main = installed(mapped: copy.originalBundleIdentifier)
        func entry(_ app: AppRecord, phase: InstallRecoveryJournalPhase) -> InstallRecoveryJournalEntry {
            InstallRecoveryJournalEntry(
                attemptID: UUID(), appRecordID: app.id, replacesInstalledRecordID: nil,
                bundleIdentifier: app.mappedBundleIdentifier ?? app.originalBundleIdentifier,
                relatedBundleIdentifiers: app.installedRemovalIdentifiers, expectedVersion: "2", expectedBuildNumber: "2",
                teamIdentifier: nil, markerVersion: nil, canReconcileFromInventory: true,
                pendingSnapshot: nil, phase: phase, expiryDate: nil, wasInstalledBeforeAttempt: true, startedAt: Date()
            )
        }
        let other = entry(main, phase: .appRecordCommitted)
        let pending = entry(copy, phase: .awaitingDeviceConfirmation)
        try await journal.begin(other)
        try await journal.begin(entry(copy, phase: .appRecordCommitted))
        try await journal.begin(pending)
        try await journal.removeEntriesAfterExplicitDeletion(of: copy)
        let remaining = try await journal.entries()
        #expect(Set(remaining.map(\.attemptID)) == [other.attemptID, pending.attemptID])
        copy.mappedBundleIdentifier = "  "
        copy.preferredBundleIdentifier = "com.example.app.another"
        #expect(copy.installedRemovalIdentifiers == ["com.example.app.another"])
        copy.preferredBundleIdentifier = nil
        #expect(copy.installedRemovalIdentifiers == [copy.originalBundleIdentifier])
    }

    @Test
    func staleConfirmationCannotRemoveAnUpdate() async throws {
        let app = installed()
        var newer = app
        newer.version = "2"
        let store = InMemoryAppStore(records: [newer])
        let markers = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: markers) }
        let removed = try await store.removeInstalledRecord(app, retaining: nil, tombstoneURL: markers)
        #expect(!removed)
        #expect(await store.fetchAll() == [newer])
        #expect(!FileManager.default.fileExists(atPath: markers.path))
    }

    @Test
    func failedPersistenceKeepsOriginalAndExistingDismissals() async throws {
        let app = installed()
        let markers = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: markers) }
        let store = FailOnceAppStore()
        _ = try await store.replaceImportedApp(app)
        var pending = app
        pending.markMissingOnDevice()
        try Data("invalid".utf8).write(to: markers)
        await #expect(throws: DecodingError.self) {
            try await store.removeInstalledRecord(app, retaining: pending, tombstoneURL: markers)
        }
        #expect(await store.fetchAll() == [app])
        try FileManager.default.removeItem(at: markers)
        DismissedInstalledRecordTombstones.insert(["com.example.previous"], fileURL: markers)
        await #expect(throws: AppStoreError.self) {
            try await store.removeInstalledRecord(app, retaining: pending, tombstoneURL: markers)
        }
        #expect(await store.fetchAll() == [app])
        #expect(DismissedInstalledRecordTombstones.all(fileURL: markers) == ["com.example.previous"])
    }
}
