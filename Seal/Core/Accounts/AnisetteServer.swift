import Foundation

struct AnisetteServer: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let displayName: String
}

/// 只在当前客户端内记住短暂故障。降序到队尾仍可兜底，不改手选偏好或登录身份。
actor AnisetteServerHealth {
    private var retryAfter: [URL: ContinuousClock.Instant] = [:]

    func recordFailure(_ url: URL, now: ContinuousClock.Instant = .now) {
        retryAfter[url] = now.advanced(by: .seconds(60))
    }

    func recordSuccess(_ url: URL) {
        retryAfter[url] = nil
    }

    func ordered(
        _ configured: [AnisetteServer], preferred: AnisetteServer?, lastWorkingID: String?,
        now: ContinuousClock.Instant = .now
    ) -> [AnisetteServer] {
        guard configured.count > 1 else { return configured }
        retryAfter = retryAfter.filter { $0.value > now }
        let available = configured.filter { retryAfter[$0.url] == nil }
        var result = available.filter { $0 == preferred }
        result += available.filter { $0 != preferred && $0.id == lastWorkingID }
        result += available.filter { $0 != preferred && $0.id != lastWorkingID }
        return result + configured.filter { retryAfter[$0.url] != nil }
    }
}

enum AnisetteServerCatalog {
    private static func makeURL(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            fatalError("编译期固定 URL 无效: \(string)")
        }
        return url
    }

    static let official: [AnisetteServer] = [
        // ── 首选：**提供 Mac（akd）身份**的服务器 ────────────────────────────
        //
        // 2026-10-22 定论（跟随 iLoader 2.4.0 / isideload 现行实现）：
        // 此前的 Windows（iTunes）身份路线（2026-10-16 定论）已经失效——真机日志
        // Seal-log_45 实测：多个既有账号在 SRP 登录全程成功后，换 Xcode token 的
        // apptokens 步被 Apple 回 `ec=-80046 / hsc=400`；同一批账号在 iLoader
        // （默认 `mac-ani.jkcoxson.com` 的 Mac 身份）下登录、签名均正常。
        // iLoader 2.4.0 同时把默认服务器设为 Jkcoxson (Mac) 并移除了 legacy
        // Windows 服务器；isideload 也已删除 `client_info_to_use` 的 Windows
        // 归一化，改为原样采用服务器 `/v3/client_info`（见 `AnisetteClient`
        // 的 `authenticationClientInfo`）。Seal 按同路线对齐。
        //
        // iLoader 当前启用的四台服务均返回 Mac（akd）身份；Seal 按其列表和顺序回退：
        // `mac-ani.jkcoxson.com`、`ani.iloader.app`、`new.ani.sidestore.io`、
        // `ani3.stikstore.app`。不纳入 iLoader 注释为约 50% 成功率且不支持短信 2FA
        // 的 Windows 服务 `ani.jkcoxson.com` / `ani2.stikstore.app`。
        // `mac-ani.jkcoxson.com` 与 `new.ani.sidestore.io` 返回同一身份：
        //   `<MacBookPro13,3> <Mac OS X;10.12.6;16G29> …(com.apple.akd/1.0)>`
        //   user_agent `akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0`
        AnisetteServer(
            id: "jkcoxson-mac",
            url: makeURL("https://mac-ani.jkcoxson.com"),
            displayName: "jkcoxson (Mac)"
        ),
        AnisetteServer(
            id: "iloader",
            url: makeURL("https://ani.iloader.app"),
            displayName: "iLoader"
        ),
        AnisetteServer(
            id: "sidestore-new",
            url: makeURL("https://new.ani.sidestore.io"),
            displayName: "SideStore (New)"
        ),
        AnisetteServer(
            id: "stikstore3",
            url: makeURL("https://ani3.stikstore.app"),
            displayName: "StikStore"
        )
    ]

    /// 只有自动模式允许回退。手选服务若已移出目录，等待用户重新选择。
    static func candidates(selectedID: String?, among servers: [AnisetteServer] = official) -> [AnisetteServer] {
        guard let selectedID else { return servers }
        guard let selected = servers.first(where: { $0.id == selectedID }) else { return [] }
        return [selected]
    }
}
