import Foundation

protocol AppStore: Actor {
    func fetchAll() throws -> [AppRecord]
    func save(_ record: AppRecord) throws
    func replaceImportedApp(_ record: AppRecord) throws -> [AppRecord]
    func commitInstalledReplacement(_ record: AppRecord, replacing replacedID: UUID) throws
    func delete(id: UUID) throws
}

extension AppStore {
    /// 在同一个存储事务窗口内复核，防止确认期间刚安装的新版本被旧菜单移除。
    func removeInstalledRecord(
        _ expected: AppRecord, retaining pending: AppRecord?, tombstoneURL: URL? = nil
    ) throws -> Bool {
        guard expected.canRemoveFromInstalledList, try fetchAll().contains(expected) else { return false }
        if let pending {
            guard pending.id == expected.id, pending.belongsInUnsignedList || pending.belongsInSignedList else {
                return false
            }
        }
        let added = try DismissedInstalledRecordTombstones.persistRemoval(
            expected.installedRemovalIdentifiers, fileURL: tombstoneURL
        )
        do {
            if let pending {
                try save(pending)
            } else {
                try delete(id: expected.id)
            }
            return true
        } catch {
            DismissedInstalledRecordTombstones.remove(Array(added), fileURL: tombstoneURL)
            throw error
        }
    }

    /// 读设备清单和图标期间，用户可能已手动移除。与移除操作在同一个 actor 上串行复核。
    func saveRecoveredInstallation(_ record: AppRecord, bundleID: String, tombstoneURL: URL? = nil) throws -> Bool {
        guard !DismissedInstalledRecordTombstones.all(fileURL: tombstoneURL)
            .contains(InstalledRecordRecoveryPolicy.normalizedBundleIdentifier(bundleID)) else { return false }
        try save(record)
        return true
    }

    /// Background reconciliation must only change the records it actually inspected.
    func saveReconciled(_ record: AppRecord, ifCurrent expected: AppRecord, replacing duplicate: AppRecord? = nil) throws -> Bool {
        let current = try fetchAll()
        guard current.first(where: { $0.id == expected.id }) == expected else { return false }
        if let duplicate {
            guard current.contains(duplicate) else { return false }
            try commitInstalledReplacement(record, replacing: duplicate.id)
        } else {
            try save(record)
        }
        return true
    }
}
