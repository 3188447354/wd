import Foundation

protocol AnisetteServerStore: Sendable {
    func selectedServerID(readOnly: Bool) async -> String?
    func saveSelectedServerID(_ id: String?) async
    func lastWorkingServerID() async -> String?
    func saveLastWorkingServerID(_ id: String) async
}

extension AnisetteServerStore {
    func lastWorkingServerID() async -> String? { nil }
    func saveLastWorkingServerID(_ id: String) async {}
}

actor UserDefaultsAnisetteServerStore: AnisetteServerStore {
    private let key = "com.mjorb.seal.anisette-v3.selected-server"
    /// 旧版默认服务器的一次性迁移标记。
    private let migrationKey = "com.mjorb.seal.anisette-v3.selected-server.windows-migration"
    private let macMigrationKey = "com.mjorb.seal.anisette-v3.selected-server.mac-migration"

    /// 这些是旧版曾设为默认首选的服务器 ID。2026-10-22 已改用 iLoader 的
    /// `mac-ani.jkcoxson.com` 作为默认值；迁移只清掉这些历史默认值，避免旧选择
    /// 覆盖新默认，不删除 ADI 或设备标识。
    private static let supersededDefaultIDs: Set<String> = [
        "sidestore-io", "sidestore-app", "sidestore-zip", "sidestore-xyz",
    ]

    /// 这两台是 2026-10-16 起的首选（Windows 身份），已随 2026-10-22 的
    /// iLoader 对齐退出目录。只迁移旧版预设值，保留用户主动指定的服务。
    private static let removedWindowsServerIDs: Set<String> = [
        "jkcoxson", "sidestore-win",
    ]

    func selectedServerID(readOnly: Bool) async -> String? {
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: key)
        // 旧版会将默认值持久化。兼容重试只读取迁移结果，不改偏好。
        let migrate = !defaults.bool(forKey: migrationKey)
        let migrateMac = !defaults.bool(forKey: macMigrationKey)
        let wasDefault = id.map {
            (migrate && Self.supersededDefaultIDs.contains($0)) ||
            (migrateMac && Self.removedWindowsServerIDs.contains($0))
        } ?? false
        if !readOnly {
            if wasDefault { defaults.removeObject(forKey: key) }
            if migrate { defaults.set(true, forKey: migrationKey) }
            if migrateMac { defaults.set(true, forKey: macMigrationKey) }
        }
        return wasDefault ? nil : id
    }

    func saveSelectedServerID(_ id: String?) async {
        if let id {
            UserDefaults.standard.set(id, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func lastWorkingServerID() async -> String? {
        UserDefaults.standard.string(forKey: key + ".last-working")
    }

    func saveLastWorkingServerID(_ id: String) async {
        let workingKey = key + ".last-working"
        let defaults = UserDefaults.standard
        if defaults.string(forKey: workingKey) != id {
            defaults.set(id, forKey: workingKey)
        }
    }
}
