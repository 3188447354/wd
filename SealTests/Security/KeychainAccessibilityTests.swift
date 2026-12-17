import Foundation
import LocalAuthentication
import Security
import Testing
@testable import Seal

/// 钉住「锁屏下后台续签」的必要条件：钥匙串条目必须**锁屏可读**，且升级前写入的旧条目
/// 会被迁移过去。
///
/// 真机上的实际 OSStatus 取不到（日志里一度只剩 `Seal.KeychainError 1`），所以归类与
/// 「什么时候算迁完」这两条判据必须落成纯函数在这里钉死。
struct KeychainAccessibilityTests {
    @Test
    func accessibilityIsReadableWhileLocked() {
        // 只有「首次解锁后可读」在锁屏时仍可读；`WhenUnlocked` 会让后台续签直接失败。
        #expect(
            SealKeychainAccessibility.value as String
                == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        #expect(
            SealKeychainAccessibility.value as String
                != kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        #expect(
            SealKeychainAccessibility.value as String
                != kSecAttrAccessibleWhenUnlocked as String
        )
        // 保留 `ThisDeviceOnly`：口令与私钥不随 iCloud 钥匙串同步（AGENTS.md §4）。
        // ⚠️ 不能拿 `as String` 去 `contains("ThisDeviceOnly")` —— 这些常量的字符串值
        // 是 `cku` / `ck` 这类短码，不含长名。用「与不带 ThisDeviceOnly 的变体不相等」来钉。
        #expect(
            SealKeychainAccessibility.value as String
                != kSecAttrAccessibleAfterFirstUnlock as String
        )
    }

    @Test
    func servicesCoverAllKeychainStores() {
        #expect(SealKeychainServices.all == [
            "com.mjorb.seal.account",
            "com.mjorb.seal.anisette-v3",
            "com.mjorb.seal.anisette-v3.remote"
        ])
        // 迁移是按 service 逐个改的 —— 漏一个 service 就等于漏一个 store。
        #expect(SealKeychainServices.all.contains(SealKeychainServices.accountVault))
        #expect(SealKeychainServices.all.contains(SealKeychainServices.anisetteProvisioning))
        #expect(SealKeychainServices.all.contains(SealKeychainServices.remoteAnisetteProvisioning))
    }

    @Test
    func classifiesStatusIntoOutcomes() {
        #expect(KeychainAccessibilityMigrator.classify(errSecSuccess) == .updated)
        #expect(KeychainAccessibilityMigrator.classify(errSecItemNotFound) == .nothingToDo)
        #expect(KeychainAccessibilityMigrator.classify(errSecInteractionNotAllowed) == .deviceLocked)
        #expect(KeychainAccessibilityMigrator.classify(errSecAuthFailed) == .failed(errSecAuthFailed))
    }

    @Test
    func marksCompletedOnlyWhenSomethingChangedWithoutBlockOrFailure() {
        // 全新安装 / 用户还没加账号：什么都没改 ⇒ 不落标记（下次启动再看一眼，无副作用）。
        #expect(
            KeychainAccessibilityMigrationSummary(outcomes: [:]).shouldMarkCompleted == false
        )
        // 🔴 关键一条：设备锁着时 `SecItemUpdate` 有可能返回 `errSecItemNotFound`
        // （条目在锁屏下不可见）⇒ 全 `.nothingToDo`。若把它当「迁完了」，
        // 修复就会静默失效（永远不再重试）。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .nothingToDo,
                    SealKeychainServices.anisetteProvisioning: .nothingToDo
                ]
            ).shouldMarkCompleted == false
        )
        // 至少改过一项、且没有锁定/失败 ⇒ 完成。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .updated,
                    SealKeychainServices.anisetteProvisioning: .nothingToDo
                ]
            ).shouldMarkCompleted
        )
        // 有一项被锁定 ⇒ 不完成，等下次解锁后补做。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .updated,
                    SealKeychainServices.anisetteProvisioning: .deviceLocked
                ]
            ).shouldMarkCompleted == false
        )
        // 有一项失败 ⇒ 不完成。
        #expect(
            KeychainAccessibilityMigrationSummary(
                outcomes: [
                    SealKeychainServices.accountVault: .updated,
                    SealKeychainServices.anisetteProvisioning: .failed(errSecAuthFailed)
                ]
            ).shouldMarkCompleted == false
        )
    }

    @Test
    func summaryReportsBlockedAndFailureSeparately() {
        let locked = KeychainAccessibilityMigrationSummary(
            outcomes: [SealKeychainServices.accountVault: .deviceLocked]
        )
        #expect(locked.isBlocked)
        #expect(locked.hasFailure == false)

        let failed = KeychainAccessibilityMigrationSummary(
            outcomes: [SealKeychainServices.accountVault: .failed(errSecAuthFailed)]
        )
        #expect(failed.isBlocked == false)
        #expect(failed.hasFailure)
    }

    @Test
    func keychainErrorExposesRealStatusInsteadOfAlwaysOne() {
        let error = KeychainError(status: errSecInteractionNotAllowed)
        let nsError = error as NSError
        // 🔴 之前这里是 domain=`Seal.KeychainError`、code 恒为 1、文案是系统默认 ——
        // 真机日志只剩一句 `Seal.KeychainError 1`，分不清「设备锁定」和「条目不存在」。
        #expect(nsError.domain == "Seal.KeychainError")
        #expect(nsError.code == Int(errSecInteractionNotAllowed))
        #expect(nsError.localizedDescription.contains("锁定"))

        let missing = KeychainError(status: errSecItemNotFound) as NSError
        #expect(missing.code == Int(errSecItemNotFound))
        #expect(missing.localizedDescription.contains("没有这一项"))
    }
}

/// 仅用合成条目模拟 Security 返回值，不访问测试设备的真实钥匙串。
struct SelfUpdateKeychainTests {
    private final class Store {
        typealias Query = KeychainPasswordItems.Query
        let template = "TEAM000001.*"
        var service = SealKeychainServices.accountVault
        var account = "example"
        let target = SignedAppAccessIdentity(applicationIdentifier: "TEAM000001.com.example.seal",
                                             keychainAccessGroups: ["TEAM000001.com.example.seal", "TEAM000001.shared"])
        var rows: [Query] = []
        var original = Data([1, 2])
        var destination: Data?
        var reads = 0
        var adds = 0
        var fail: SelfAccessMismatch.KeychainStep?
        var alteredAccount = false
        var corruptWrite = false
        var sourceControl: SecAccessControl?
        var destinationAttributes: Query?
        var lastInsert: Query?
        var readStatus: OSStatus?

        func row(_ group: String, ref: UInt8 = 1) -> Query {
            [kSecAttrService as String: service, kSecAttrAccount as String: account,
             kSecAttrAccessGroup as String: group, kSecValuePersistentRef as String: Data([ref]),
             kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        }

        func run() throws {
            let items = KeychainPasswordItems(copyMatching: { query in
                #expect((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
                if query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
                    #expect(query[kSecReturnData as String] == nil)
                    #expect(query[kSecReturnAttributes as String] as? Bool == true)
                    #expect(query[kSecReturnPersistentRef as String] as? Bool == true)
                    if self.fail == .inventory { throw KeychainError(status: errSecParam) }
                    if self.rows.isEmpty { throw KeychainError(status: errSecItemNotFound) }
                    return self.rows
                }
                #expect(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
                #expect(query[kSecReturnData as String] as? Bool == true)
                #expect(query[kSecReturnAttributes as String] as? Bool == true)
                if let ref = query[kSecValuePersistentRef as String] as? Data {
                    self.reads += 1
                    if self.fail == .read { throw KeychainError(status: errSecItemNotFound) }
                    if let status = self.readStatus { throw KeychainError(status: status) }
                    var item = try #require(self.rows.first { $0[kSecValuePersistentRef as String] as? Data == ref })
                    if self.alteredAccount { item[kSecAttrAccount as String] = "other" }
                    if let control = self.sourceControl { item[kSecAttrAccessControl as String] = control }
                    item[kSecValueData as String] = self.original
                    return item
                }
                #expect(query[kSecAttrAccessGroup as String] as? String == self.target.applicationIdentifier)
                if self.fail == .verify { throw KeychainError(status: errSecInteractionNotAllowed) }
                var item = self.destinationAttributes ?? self.row(self.target.applicationIdentifier, ref: 2)
                let bytes = try #require(self.destination)
                item[kSecValueData as String] = bytes
                return item
            }, add: { insert in
                self.adds += 1
                self.lastInsert = insert
                #expect(insert[kSecAttrAccessGroup as String] as? String == self.target.applicationIdentifier)
                #expect((insert[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
                if insert[kSecAttrAccessControl as String] != nil {
                    #expect(insert[kSecAttrAccessible as String] == nil)
                } else {
                    #expect(insert[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
                }
                #expect(insert[kSecAttrSynchronizable as String] as? Bool == false)
                if self.fail == .add { return errSecMissingEntitlement }
                if self.destination != nil { return errSecDuplicateItem }
                if self.destinationAttributes == nil { self.destinationAttributes = insert }
                self.destination = self.corruptWrite ? Data([0]) : insert[kSecValueData as String] as? Data
                return errSecSuccess
            })
            try items.preserve(service: service, template: template, target: target)
        }
    }

    @Test
    func sameAccountInDifferentGroupsIsReadByReference() throws {
        let store = Store()
        let original = store.row(store.template)
        let current = store.row(store.target.applicationIdentifier, ref: 2)
        let items = KeychainPasswordItems(copyMatching: { query in
            let ref = try #require(query[kSecValuePersistentRef as String] as? Data)
            var result = ref == Data([1]) ? original : current
            result[kSecValueData as String] = ref
            return result
        }, add: { _ in
            Issue.record("读取条目不应触发写入")
            return errSecParam
        })
        let currentValue = try items.read(current)
        let originalValue = try items.read(original)
        #expect(currentValue == Data([2]))
        #expect(originalValue == Data([1]))
    }

    @Test
    func onlyCopiesTemplateItemsAndCanRepeat() throws {
        let store = Store()
        try store.run()
        store.rows = [store.row(store.target.applicationIdentifier, ref: 2), store.row("TEAM000001.shared", ref: 3)]
        try store.run()
        #expect(store.reads == 0 && store.adds == 0)
        store.rows.append(store.row(store.template))
        try store.run()
        try store.run()
        #expect(store.reads == 2)
        #expect(store.destination == store.original)
    }

    @Test
    func distinguishesStatusAndRetriesAfterPartialCopy() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        for (step, status) in [(SelfAccessMismatch.KeychainStep.inventory, errSecParam),
                               (.read, errSecItemNotFound), (.add, errSecMissingEntitlement),
                               (.verify, errSecInteractionNotAllowed)] {
            store.fail = step
            #expect(throws: SelfAccessMismatch.keychain(step, status)) { try store.run() }
        }
        #expect(store.destination == store.original)
        store.fail = nil
        try store.run()
        #expect(store.destination == store.original)
    }

    @Test
    func rejectsChangedOrProtectedSourcesBeforeAdding() {
        let store = Store()
        store.rows = [store.row("TEAM000002.shared")]
        #expect(throws: SelfAccessMismatch.keychain(.unexpectedGroup)) { try store.run() }
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessControl as String] = "protected"
        #expect(throws: SelfAccessMismatch.keychain(.protectedItem)) { try store.run() }
        store.rows = [store.row(store.template)]
        store.alteredAccount = true
        #expect(throws: SelfAccessMismatch.keychain(.read, errSecDecode)) { try store.run() }
        #expect(store.adds == 0)
    }

    @Test
    func normalControlIsPreservedWithOrWithoutSeparateAccessibility() throws {
        for hasLevel in [true, false] {
            let store = Store()
            let level = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let original = try #require(SecAccessControlCreateWithFlags(nil, level, [], nil))
            let returned = try #require(SecAccessControlCreateWithFlags(nil, level, [], nil))
            var source = store.row(store.template)
            if !hasLevel { source[kSecAttrAccessible as String] = nil }
            source[kSecAttrAccessControl as String] = original
            store.rows = [source]
            var verified = store.row(store.target.applicationIdentifier, ref: 2)
            verified[kSecAttrAccessControl as String] = returned
            store.destinationAttributes = verified
            store.fail = .verify
            #expect(throws: SelfAccessMismatch.keychain(.verify, errSecInteractionNotAllowed)) { try store.run() }
            store.fail = nil
            let value = try #require(store.lastInsert?[kSecAttrAccessControl as String])
            #expect(CFEqual(value as CFTypeRef, original))
            #expect(store.lastInsert?[kSecAttrAccessible as String] == nil)
            #expect(store.destination == store.original)
            try store.run()
            #expect(store.destination == store.original)
        }
    }

    @Test
    func neverDowngradesOrSilentlySkipsAuthentication() throws {
        let store = Store()
        let control = try #require(SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .userPresence, nil
        ))
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessControl as String] = control
        store.readStatus = errSecInteractionNotAllowed
        #expect(throws: SelfAccessMismatch.keychain(.read, errSecInteractionNotAllowed)) { try store.run() }
        #expect(store.adds == 0)
        store.readStatus = nil
        store.fail = .add
        #expect(throws: SelfAccessMismatch.keychain(.add, errSecMissingEntitlement)) { try store.run() }
        #expect(store.adds == 1)
        #expect(store.lastInsert?[kSecAttrAccessible as String] == nil)
        #expect(store.destination == nil)
    }

    @Test
    func refusesChangedProtectionEvenForMatchingData() throws {
        let store = Store()
        let level = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let ordinary = try #require(SecAccessControlCreateWithFlags(nil, level, [], nil))
        let protected = try #require(SecAccessControlCreateWithFlags(nil, level, .userPresence, nil))
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessControl as String] = ordinary
        store.sourceControl = protected
        #expect(throws: SelfAccessMismatch.keychain(.sourceProtectionChanged)) { try store.run() }
        #expect(store.adds == 0)
        store.sourceControl = nil
        store.destination = store.original
        var destination = store.row(store.target.applicationIdentifier, ref: 2)
        for control in [protected, nil] {
            destination[kSecAttrAccessControl as String] = control
            store.destinationAttributes = destination
            #expect(throws: SelfAccessMismatch.keychain(.destinationProtectionChanged)) { try store.run() }
            #expect(store.destination == store.original)
        }
        store.rows[0][kSecAttrAccessControl as String] = nil
        destination[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        store.destinationAttributes = destination
        #expect(throws: SelfAccessMismatch.keychain(.destinationProtectionChanged)) { try store.run() }
    }

    @Test
    func rejectsUnverifiableMetadataAndWrongDestination() {
        let store = Store()
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccount as String] = nil
        #expect(throws: SelfAccessMismatch.keychain(.missingAccount)) { try store.run() }
        store.rows = [store.row(store.template)]
        store.rows[0][kSecAttrAccessible as String] = nil
        #expect(throws: SelfAccessMismatch.keychain(.missingProtection)) { try store.run() }
        #expect(store.reads == 0 && store.adds == 0)
        store.rows = [store.row(store.template)]
        store.destinationAttributes = store.row(store.template)
        #expect(throws: SelfAccessMismatch.keychain(.verify)) { try store.run() }
    }

    @Test
    func missingReferenceOrCorruptWriteDoesNotPass() {
        let store = Store()
        store.rows = [store.row(store.template)]
        store.rows[0].removeValue(forKey: kSecValuePersistentRef as String)
        #expect(throws: SelfAccessMismatch.keychain(.read, errSecDecode)) { try store.run() }
        #expect(store.reads == 0 && store.adds == 0)
        store.rows = [store.row(store.template)]
        store.corruptWrite = true
        #expect(throws: SelfAccessMismatch.keychain(.verify)) { try store.run() }
    }

    @Test
    func onlyAllowsReencodedProvisioningForItsOwnService() throws {
        let store = Store()
        store.account = "provisioning"
        store.service = SealKeychainServices.remoteAnisetteProvisioning
        store.rows = [store.row(store.template)]
        store.original = Data(#"{"identifier":"test","adiPB":"fixture"}"#.utf8)
        store.destination = Data(#"{"adiPB":"fixture","identifier":"test"}"#.utf8)
        try store.run()
        store.service = "test.opaque-key"
        store.rows = [store.row(store.template)]
        #expect(throws: SelfAccessMismatch.keychain(.conflict)) { try store.run() }
    }

    @Test
    func allowsOnlyOneFirstIssuanceBetweenPreflightAndInstall() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        let source = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                   authToken: "fixture", password: nil, certificateP12BySerial: ["1": Data([4])],
                                   certificateMachineIdentifierBySerial: ["1": "old"])
        store.original = try JSONEncoder().encode(source)
        try store.run()
        var issued = source
        issued.storeCertificateMaterial(p12: Data([5]), serialNumber: "02", machineIdentifier: "new")
        let saved = try JSONEncoder().encode(issued)
        store.destination = saved
        try store.run()
        #expect(store.destination == saved)

        var changed = issued
        changed.certificateP12BySerial["1"] = nil
        var incomplete = issued
        incomplete.certificateP12BySerial["2"] = nil
        var replaced = source
        replaced.storeCertificateMaterial(p12: Data([9]), serialNumber: "01", machineIdentifier: "new")
        var extra = issued
        extra.storeCertificateMaterial(p12: Data([7]), serialNumber: "03", machineIdentifier: nil)
        var newSession = AccountSecret(email: source.email, accountIdentifier: source.accountIdentifier,
                                       dsid: source.dsid, authToken: "changed", password: source.password,
                                       certificateP12BySerial: source.certificateP12BySerial,
                                       certificateMachineIdentifierBySerial: source.certificateMachineIdentifierBySerial)
        newSession.storeCertificateMaterial(p12: Data([5]), serialNumber: "02", machineIdentifier: "new")
        for conflict in [changed, incomplete, replaced, extra, newSession] {
            let existing = try JSONEncoder().encode(conflict)
            store.destination = existing
            #expect(throws: SelfAccessMismatch.keychain(.conflict)) { try store.run() }
            #expect(store.destination == existing)
        }
    }

    @Test
    func acceptsReencodedAccountButNeverReplacesConflictingPrivateMaterial() throws {
        let store = Store()
        store.rows = [store.row(store.template)]
        var account = AccountSecret(email: "user@example.invalid", accountIdentifier: "test", dsid: "0",
                                    authToken: "fixture", password: nil, certificateP12BySerial: ["01": Data([4])])
        store.original = try JSONEncoder().encode(account)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        store.destination = try encoder.encode(account)
        #expect(store.original != store.destination)
        try store.run()
        account.certificateP12BySerial["01"] = Data([5])
        let newer = try encoder.encode(account)
        store.destination = newer
        #expect(throws: SelfAccessMismatch.keychain(.conflict)) { try store.run() }
        #expect(store.destination == newer)
    }
}
