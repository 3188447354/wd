import Foundation
import os
import Testing
@testable import Seal

struct AnisetteV3ClientTests {
    @Test
    func cooldownPreservesFallbacksAndExpiresWithoutChangingManualSelection() async {
        let health = AnisetteServerHealth()
        let servers = AnisetteServerCatalog.official
        let primary = servers[0]
        let working = servers[2]
        let start = ContinuousClock.now
        await health.recordFailure(primary.url, now: start)
        let ordered = await health.ordered(servers, preferred: primary, lastWorkingID: working.id, now: start)
        #expect(ordered == [working, servers[1], servers[3], primary])
        #expect(await health.ordered([primary], preferred: working, lastWorkingID: working.id, now: start) == [primary])
        for server in servers { await health.recordFailure(server.url, now: start) }
        #expect(await health.ordered(servers, preferred: nil, lastWorkingID: nil, now: start) == servers)
        await health.recordSuccess(working.url)
        let recovered = await health.ordered(servers, preferred: primary, lastWorkingID: nil, now: start)
        #expect(recovered.first == working)
        let expired = await health.ordered(servers, preferred: primary, lastWorkingID: working.id, now: start.advanced(by: .seconds(60)))
        #expect(expired == [primary, working, servers[1], servers[3]])
    }

    @Test
    func automaticSelectionUsesLastSuccessAcrossLoginAndPortalRequests() async throws {
        let store = TestAnisetteProvisioningStore()
        let preferences = BackgroundAnisetteTestServerStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing", clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let servers = ["compatible", "preferred"].map {
            AnisetteServer(id: $0, url: URL(string: "https://\($0).example")!, displayName: $0)
        }
        let client = AnisetteV3Client(
            servers: servers, session: session, store: store, identityStore: store, serverStore: preferences
        )
        await preferences.saveLastWorkingServerID("preferred")
        let login = try await client.fetchForAuthentication()
        let portal = try await client.fetch()
        #expect(login.machineID == "preferred.example")
        #expect(portal.machineID == "preferred.example")
        #expect(login.oneTimePassword != portal.oneTimePassword)
        #expect(await client.selectedServerID() == nil)
        #expect(try await store.load() == state)
    }

    @Test
    func cancellationDoesNotFallThroughToAnotherServer() async throws {
        let store = TestAnisetteProvisioningStore()
        let preferences = BackgroundAnisetteTestServerStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing", clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let servers = ["cancelled", "compatible"].map {
            AnisetteServer(id: $0, url: URL(string: "https://\($0).example")!, displayName: $0)
        }
        let client = AnisetteV3Client(
            servers: servers, session: session, store: store, identityStore: store, serverStore: preferences
        )
        await #expect(throws: CancellationError.self) {
            _ = try await client.fetchForCompatibilityRetry(expectedDeviceID: identity.deviceIdentifier)
        }
        await #expect(throws: CancellationError.self) { _ = try await client.resync(sim: "fixture") }
        #expect(await preferences.lastWorkingServerID() == nil)
        #expect(try await store.load() == state)
    }

    @Test
    func serverSelectionPersistsAndAutomaticClearsOnlyThePreference() async throws {
        let store = TestAnisetteProvisioningStore()
        let preferences = BackgroundAnisetteTestServerStore()
        let client = AnisetteV3Client(store: store, identityStore: store, serverStore: preferences)
        let reopened = AnisetteV3Client(store: store, identityStore: store, serverStore: preferences)
        let servers = await client.availableServers()
        #expect(servers == AnisetteServerCatalog.official)
        #expect(await client.selectedServerID() == nil)
        await preferences.saveSelectedServerID("removed-server")
        #expect(await client.selectedServerID() == "removed-server")
        for server in servers {
            await client.selectServer(id: server.id)
            await client.selectServer(id: "not-in-catalog")
            #expect(await reopened.selectedServerID() == server.id)
        }
        await preferences.saveLastWorkingServerID("fallback")
        await client.selectServer(id: nil)
        #expect(await reopened.selectedServerID() == nil)
        #expect(await preferences.lastWorkingServerID() == "fallback")
        #expect(await store.mutationCount() == 0)
    }

    @Test(arguments: ["preferred", "gateway", "different", "stale", "empty-headers"])
    func automaticSelectionFallsBackWithoutLosingIdentity(first: String) async throws {
        let store = TestAnisetteProvisioningStore()
        let preferences = BackgroundAnisetteTestServerStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing",
            clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let before = await store.mutationCount()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let servers = [first, "compatible"].map {
            AnisetteServer(id: $0, url: URL(string: "https://\($0).example")!, displayName: $0)
        }
        let client = AnisetteV3Client(
            servers: servers, session: session, store: store, identityStore: store, serverStore: preferences
        )
        await client.selectServer(id: "compatible")
        await client.selectServer(id: nil)
        let expected = first == "preferred" ? "preferred.example" : "compatible.example"
        let signedIn = try await client.fetchForAuthentication()
        #expect(signedIn.machineID == expected)
        #expect(await client.selectedServerID() == nil)
        let retry = try await client.fetchForCompatibilityRetry(expectedDeviceID: identity.deviceIdentifier)
        #expect(retry.machineID == expected)
        #expect(await preferences.lastReadWasReadOnly)
        let resynced = try await client.resync(sim: "fixture")
        #expect(resynced.machineID == expected)
        let background = try await BackgroundRenewalAnisette.$current.withValue(BackgroundRenewalAnisette()) {
            try await client.fetch().machineID
        }
        #expect(background == expected)
        #expect(await client.selectedServerID() == nil)
        #expect(try await store.load() == state)
        #expect(await store.mutationCount() == before)
    }

    @Test(arguments: ["gateway", "different", "stale", "empty-headers"])
    func manualSelectionDoesNotUseAWorkingAlternative(first: String) async throws {
        let store = TestAnisetteProvisioningStore()
        let preferences = BackgroundAnisetteTestServerStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing", clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let before = await store.mutationCount()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = AnisetteServer(id: first, url: URL(string: "https://\(first).example")!, displayName: first)
        let other = AnisetteServer(
            id: "compatible", url: URL(string: "https://compatible.example")!, displayName: "compatible"
        )
        let client = AnisetteV3Client(
            servers: [other, server], session: session, store: store, identityStore: store, serverStore: preferences
        )
        await client.selectServer(id: first)
        do {
            _ = try await client.fetchForAuthentication()
            Issue.record("手选服务失败时不能使用其他可用服务")
        } catch {
            if first == "gateway" || first == "empty-headers" {
                #expect(error as? AnisetteV3Error == .invalidServerResponse)
            } else {
                // 身份均不匹配或 -45061 时仍尝试注册，模拟网络拒绝 lookup。
                #expect(error as? AnisetteAllServersNetworkFailure == AnisetteAllServersNetworkFailure(
                    lastURLErrorCode: URLError.cannotConnectToHost.rawValue
                ))
            }
        }
        let retry = try? await client.fetchForCompatibilityRetry(expectedDeviceID: identity.deviceIdentifier)
        #expect(retry == nil)
        #expect(await preferences.lastReadWasReadOnly)
        let resync = try? await client.resync(sim: "fixture")
        #expect(resync == nil)
        #expect(await preferences.lastWorkingServerID() == nil)
        #expect(await client.selectedServerID() == first)
        #expect(try await store.load() == state)
        #expect(await store.mutationCount() == before)

        await client.selectServer(id: nil)
        let recovered = try await client.fetchForAuthentication()
        #expect(recovered.machineID == "compatible.example")
        #expect(await store.mutationCount() == before)
    }

    @Test
    func manualServerOverridesLastSuccessAndBackgroundRoundCache() async throws {
        let store = TestAnisetteProvisioningStore()
        let preferences = BackgroundAnisetteTestServerStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing", clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let servers = ["compatible", "preferred", "gateway"].map {
            AnisetteServer(id: $0, url: URL(string: "https://\($0).example")!, displayName: $0)
        }
        let client = AnisetteV3Client(
            servers: servers, session: session, store: store, identityStore: store, serverStore: preferences
        )
        let round = BackgroundRenewalAnisette()
        try await BackgroundRenewalAnisette.$current.withValue(round) {
            let automatic = try await client.fetch()
            #expect(automatic.machineID == "compatible.example")
            await client.selectServer(id: "preferred")
            let selected = try await client.fetch()
            #expect(selected.machineID == "preferred.example")
            await client.selectServer(id: "gateway")
            do {
                _ = try await client.fetch()
                Issue.record("手选服务器返回 502 时不能使用本轮缓存的另一台服务器")
            } catch {
                #expect(error as? AnisetteV3Error == .invalidServerResponse)
            }
        }
        #expect(await client.selectedServerID() == "gateway")
        #expect(try await store.load() == state)
    }

    @Test
    func backgroundFailoverUsesCompatibleServerAndFreshHeaders() async throws {
        let store = TestAnisetteProvisioningStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing",
            clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let writesBefore = await store.mutationCount()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let servers = [
            AnisetteServer(id: "offline", url: URL(string: "https://offline.example")!, displayName: "offline"),
            AnisetteServer(id: "compatible", url: URL(string: "https://compatible.example")!, displayName: "compatible")
        ]
        let client = AnisetteV3Client(
            servers: servers, session: session, store: store, identityStore: store,
            serverStore: BackgroundAnisetteTestServerStore()
        )
        let round = BackgroundRenewalAnisette()
        let passwords = try await BackgroundRenewalAnisette.$current.withValue(round) {
            let first = try await client.fetch()
            let second = try await client.fetch()
            return [first.oneTimePassword, second.oneTimePassword]
        }
        #expect(passwords[0] != passwords[1])
        let preferred = await round.preferredServer
        #expect(preferred?.server.id == "compatible")
        #expect(await store.mutationCount() == writesBefore)
    }

    @Test
    func backgroundRenewalRetriesTemporaryNetworkFailureInTheSameRound() async throws {
        let store = TestAnisetteProvisioningStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(
            identifier: identity.encodedIdentifier, adiPB: "existing",
            clientInfo: BackgroundAnisetteURLProtocol.clientInfo
        ))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let writesBefore = await store.mutationCount()
        let host = "retry-\(UUID().uuidString.lowercased()).example"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BackgroundAnisetteURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = AnisetteV3Client(
            servers: [AnisetteServer(id: "retry", url: URL(string: "https://\(host)")!, displayName: "retry")],
            session: session, store: store, identityStore: store,
            serverStore: BackgroundAnisetteTestServerStore()
        )
        let round = BackgroundRenewalAnisette()
        let passwords = try await BackgroundRenewalAnisette.$current.withValue(round) {
            let first = try await client.fetch()
            let second = try await client.fetch()
            return [first.oneTimePassword, second.oneTimePassword]
        }
        #expect(passwords[0] != passwords[1])
        #expect(await store.mutationCount() == writesBefore)
        #expect(await round.takeNetworkRetry() == false)
    }

    @Test
    func backgroundRenewalSharesTerminalFailureAndNextRoundCanRetry() async throws {
        let round = BackgroundRenewalAnisette()
        try await round.acquire()
        let failure = AnisetteAllServersNetworkFailure(lastURLErrorCode: URLError.timedOut.rawValue)
        let waiting = Task { try await round.acquire() }
        await round.finish(failure: failure)
        do {
            try await waiting.value
            Issue.record("A second app must not restart failover after the shared failure")
        } catch {
            #expect(error as? AnisetteAllServersNetworkFailure == failure)
        }
        // 同轮共享失败，不阻止协调器在预算内重试网络错误。
        #expect(RenewalCoordinator.isRetryable(failure))
        let classified = AppleServiceFailurePolicy.anisetteServersUnreachableFailure(underlying: failure)
        #expect(RenewalCoordinator.isRetryable(classified))
        let nextRound = BackgroundRenewalAnisette()
        try await nextRound.acquire()
        await nextRound.finish()
    }

    @Test
    func compatibilityRetryFailsClosedWithoutChangingSharedEnvironment() async throws {
        let store = TestAnisetteProvisioningStore()
        let identity = try AnisetteV3Identity(bytes: Data((0..<16).map(UInt8.init)))
        let state = try #require(AnisetteProvisioningState(identifier: identity.encodedIdentifier, adiPB: "existing", clientInfo: "existing-identity"))
        try await store.saveIdentifier(identity.encodedIdentifier)
        try await store.save(state)
        let writesBefore = await store.mutationCount()
        let client = AnisetteV3Client(servers: [], store: store, identityStore: store)

        do {
            _ = try await client.fetchForCompatibilityRetry(expectedDeviceID: "different-device")
            Issue.record("不同设备身份必须安全失败")
        } catch {
            #expect(error as? AnisetteV3Error == .staleProvisioning)
        }
        do {
            _ = try await client.fetchForCompatibilityRetry(expectedDeviceID: identity.deviceIdentifier)
            Issue.record("没有匹配服务时必须安全失败")
        } catch {
            #expect(error as? AnisetteV3Error == .unavailable)
        }
        let writesAfter = await store.mutationCount()
        let identifierAfter = try await store.loadIdentifier()
        let stateAfter = try await store.load()
        #expect(writesAfter == writesBefore)
        #expect(identifierAfter == identity.encodedIdentifier)
        #expect(stateAfter == state)
    }

    @Test
    func compatibilityRetryNeverCreatesMissingSharedIdentity() async throws {
        let store = TestAnisetteProvisioningStore()
        let client = AnisetteV3Client(servers: [], store: store, identityStore: store)
        do {
            _ = try await client.fetchForCompatibilityRetry(expectedDeviceID: "missing")
            Issue.record("缺失身份时必须安全失败")
        } catch {
            #expect(error as? AnisetteV3Error == .staleProvisioning)
        }
        let writes = await store.mutationCount()
        let identifier = try await store.loadIdentifier()
        #expect(writes == 0)
        #expect(identifier == nil)
    }

    @Test
    func manualSelectionHasExactlyOneCandidate() {
        #expect(AnisetteServerCatalog.candidates(selectedID: nil) == AnisetteServerCatalog.official)
        for selected in AnisetteServerCatalog.official {
            #expect(AnisetteServerCatalog.candidates(selectedID: selected.id) == [selected])
        }
    }

    @Test
    func removedSelectionDoesNotSilentlyEnableAutomaticMode() {
        let servers = AnisetteServerCatalog.candidates(selectedID: "not-a-server")

        #expect(servers.isEmpty)
    }

    @Test(arguments: ["https", "wss"])
    func redirectsMustStayOnTheRequestedServer(scheme: String) {
        let source = URL(string: "\(scheme)://chosen.example/v3/client_info")
        let policy = AnisetteV3Client.ServerRedirectPolicy.self
        #expect(policy.allows(from: source, to: URL(string: "\(scheme)://chosen.example:443/new-path")))
        #expect(!policy.allows(from: source, to: URL(string: "\(scheme)://alternate.example/v3/client_info")))
        #expect(!policy.allows(from: source, to: URL(string: "\(scheme)://chosen.example:8443/")))
        #expect(!policy.allows(from: source, to: URL(string: "http://chosen.example/")))
    }

    /// **Mac（akd）身份的服务器排在第一位，Windows 身份服务器已退出目录**
    /// （2026-10-22，跟随 iLoader 2.4.0）。
    ///
    /// 这条断言此前守的是「`ani.jkcoxson.com`（Windows 身份）排第一」——那是
    /// 2026-10-16 跟随当时 isideload 的 Windows 归一化得出的结论。2026-10-22
    /// 真机实测推翻了它：多个既有账号 SRP 登录全程成功后，换 Xcode token 的
    /// apptokens 步被回 `-80046 / hsc=400`（Seal-log_45），同一批账号在
    /// iLoader（默认 `mac-ani.jkcoxson.com`）下登录、签名均正常；iLoader 2.4.0
    /// 已把默认服务器设为 Jkcoxson (Mac) 并移除 legacy Windows 服务器，
    /// isideload 也删除了 `client_info_to_use` 的 Windows 归一化。
    @Test
    func macIdentityServersComeFirstAndWindowsServersAreGone() throws {
        let servers = AnisetteServerCatalog.official
        let first = try #require(servers.first)

        #expect(first.url.absoluteString == "https://mac-ani.jkcoxson.com")
        #expect(Set(servers.map(\.id)).count == servers.count)
        #expect(servers.filter { $0.url.absoluteString == "https://mac-ani.jkcoxson.com" }.count == 1)
        // Windows 身份的两台已退出目录，不许悄悄加回来。
        #expect(servers.contains { $0.url.absoluteString == "https://ani.jkcoxson.com" } == false)
        #expect(servers.contains { $0.url.absoluteString == "https://win.ani.sidestore.io" } == false)
        #expect(servers.map { $0.url.absoluteString } == [
            "https://mac-ani.jkcoxson.com",
            "https://ani.iloader.app",
            "https://new.ani.sidestore.io",
            "https://ani3.stikstore.app",
        ])
        // iLoader 标为不稳定的 Windows 端点不进入候选表。
        #expect(servers.contains { $0.url.absoluteString == "https://ani.jkcoxson.com" } == false)
        #expect(servers.contains { $0.url.absoluteString == "https://ani2.stikstore.app" } == false)
    }

    @Test
    func provisioningStateRoundTripsAndRejectsEmptyValues() throws {
        let state = AnisetteProvisioningState(
            identifier: "identifier",
            adiPB: "adi-pb",
            clientInfo: "<MacBookPro13,2> <macOS;13.1;22C65> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        )
        let data = try JSONEncoder().encode(state)

        #expect(try JSONDecoder().decode(AnisetteProvisioningState.self, from: data) == state)
        #expect(AnisetteProvisioningState(identifier: "", adiPB: "adi-pb") == nil)
        #expect(AnisetteProvisioningState(identifier: "identifier", adiPB: "") == nil)

        // 旧版本写入的条目没有身份戳，必须仍能解码（解码为 nil），否则升级后读旧 ADI 会直接抛错。
        let legacy = Data(#"{"identifier":"identifier","adiPB":"adi-pb"}"#.utf8)
        #expect(try JSONDecoder().decode(AnisetteProvisioningState.self, from: legacy).clientInfo == nil)
    }

    /// ADI 只对「建它时声明的那个身份」有效：Apple 对「ADI 与声明系统不一致」的初始登录
    /// 回 `-80045`。身份现在随服务器变化（取自 `/v3/client_info` 并统一系统标记），所以身份戳不匹配
    /// （含旧版本写入的无戳条目）必须判为无效，进而作废重签。
    @Test
    func provisioningStateMatchesOnlyTheIdentityItWasBuiltWith() throws {
        let macIdentity = "<MacBookPro13,2> <macOS;13.1;22C65> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        let windowsIdentity = "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iTunes/12.12.4.1)>"

        let stamped = try #require(
            AnisetteProvisioningState(
                identifier: "identifier",
                adiPB: "adi-pb",
                clientInfo: macIdentity
            )
        )
        #expect(stamped.matches(clientInfo: macIdentity))
        #expect(stamped.matches(clientInfo: windowsIdentity) == false)
        #expect(stamped.matches(clientInfo: macIdentity.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")) == false)

        let legacy = try #require(AnisetteProvisioningState(identifier: "identifier", adiPB: "adi-pb"))
        #expect(legacy.clientInfo == nil)
        #expect(legacy.matches(clientInfo: macIdentity) == false)

        let staleXcode = try #require(
            AnisetteProvisioningState(
                identifier: "identifier",
                adiPB: "adi-pb",
                clientInfo: "<MacBookPro13,2> <macOS;13.1;22C65> <com.apple.AuthKit/1 (com.apple.dt.Xcode/3594.4.19)>"
            )
        )
        #expect(staleXcode.matches(clientInfo: macIdentity) == false)
    }

    @Test
    func identityDerivationIsStableForSixteenBytes() throws {
        let bytes = Data((0..<16).map(UInt8.init))
        let identity = try AnisetteV3Identity(bytes: bytes)

        #expect(identity.encodedIdentifier == "AAECAwQFBgcICQoLDA0ODw==")
        #expect(identity.localUserID == "BE45CB2605BF36BEBDE684841A28F0FD43C69850A3DCE5FEDBA69928EE3A8991")
        #expect(identity.deviceIdentifier == "00010203-0405-0607-0809-0A0B0C0D0E0F")
    }

    @Test
    func identityDerivationRejectsWrongByteCount() {
        #expect(throws: AnisetteV3Error.invalidIdentifier) {
            _ = try AnisetteV3Identity(bytes: Data([0]))
        }
    }

    @Test
    func clientInfoParsingUpdatesOnlyMacSystemLabel() throws {
        let serverValue = "<Mac14,2> <macOS;14.6;23G80> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        let data = try JSONSerialization.data(withJSONObject: [
            "client_info": serverValue,
            "user_agent": "akd/1.0 CFNetwork/808.1.4"
        ])

        #expect(
            try AnisetteV3Client.parseClientInfo(data: data) ==
                AnisetteV3ClientInfo(
                    clientInfo: "<Mac14,2> <Mac OS X;14.6;23G80> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
                    userAgent: "akd/1.0 CFNetwork/808.1.4"
                )
        )
    }

    @Test
    func clientInfoParsingPreservesOtherSystemLabelsAndUserAgent() throws {
        func parsed(_ clientInfo: String, userAgent: String = "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0") throws -> AnisetteV3ClientInfo {
            let data = try JSONSerialization.data(withJSONObject: [
                "client_info": clientInfo,
                "user_agent": userAgent
            ])
            return try AnisetteV3Client.parseClientInfo(data: data)
        }

        // 曾被改写成 Windows 身份的几类声明，现在都必须原样通过——
        // 包括默认服务器 mac-ani 的 MacBookPro13,3 身份（此前正中改写名单）。
        let verbatimInputs = [
            "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
            "<MacBookPro15,1> <Mac OS X;10.15.2;19C57> <com.apple.AuthKit/1 (com.apple.dt.Xcode/1.0)>",
            "<Pixel 7> <Android;14;UQ1A.240205.002> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
            "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iTunes/12.12.4.1)>"
        ]
        for value in verbatimInputs {
            #expect(try parsed(value).clientInfo == value)
            #expect(try parsed(value).userAgent == "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0")
        }

        let custom = "<Mac14,2> <macOS;14.6;23G80> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        #expect(try parsed(custom, userAgent: "").clientInfo == "<Mac14,2> <Mac OS X;14.6;23G80> <com.apple.AuthKit/1 (com.apple.akd/1.0)>")
        #expect(try parsed(custom, userAgent: "").userAgent == "akd/1.0 CFNetwork/808.1.4")
    }

    @Test
    func clientInfoParsingRejectsResponseWithoutClientIdentity() throws {
        let data = try JSONSerialization.data(withJSONObject: ["user_agent": "akd/1.0"])

        #expect(throws: AnisetteV3Error.invalidServerResponse) {
            _ = try AnisetteV3Client.parseClientInfo(data: data)
        }
        let empty = try JSONSerialization.data(withJSONObject: ["client_info": " \n"])
        #expect(throws: AnisetteV3Error.invalidServerResponse) {
            _ = try AnisetteV3Client.parseClientInfo(data: empty)
        }
    }

    @Test
    func clientInfoParsingNormalizesMalformedJSON() {
        let data = Data("not-json".utf8)

        #expect(throws: AnisetteV3Error.invalidServerResponse) {
            _ = try AnisetteV3Client.parseClientInfo(data: data)
        }
    }

    @Test
    func resetSigningEnvironmentRemovesProvisioningButPreservesIdentifier() async throws {
        let store = TestAnisetteProvisioningStore()
        try await store.saveIdentifier("identifier")
        try await store.save(AnisetteProvisioningState(identifier: "identifier", adiPB: "adi-pb")!)
        let client = AnisetteV3Client(store: store, identityStore: store)

        await client.resetProvisioning()

        let identifier = try await store.loadIdentifier()
        let state = try await store.load()
        // identifier 与 authToken 绑定，清除会令所有已登录 Apple ID 会话过期（1100）而强制重登+2FA，
        // 因此 reset 只清远程 provisioning state，必须保留本地 identifier
        #expect(identifier == "identifier")
        #expect(state == nil)
    }
}

private actor TestAnisetteProvisioningStore: AnisetteProvisioningStore {
    private var identifier: String?
    private var state: AnisetteProvisioningState?
    private var writes = 0

    func mutationCount() -> Int { writes }

    func loadIdentifier() async throws -> String? { identifier }

    func saveIdentifier(_ identifier: String) async throws {
        writes += 1
        self.identifier = identifier
    }

    func removeIdentifier() async throws {
        writes += 1
        identifier = nil
    }

    func load() async throws -> AnisetteProvisioningState? { state }

    func save(_ state: AnisetteProvisioningState) async throws {
        writes += 1
        self.state = state
    }

    func remove() async throws {
        writes += 1
        state = nil
    }
}


private final class BackgroundAnisetteURLProtocol: URLProtocol, @unchecked Sendable {
    private static let failedHosts = OSAllocatedUnfairLock(initialState: Set<String>())
    static let clientInfo = "<MacBookPro13,3> <Mac OS X;10.12.6;16G29> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if host == "cancelled.example" {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        let temporarilyUnavailable = host.hasPrefix("retry-")
            && Self.failedHosts.withLock { $0.insert(host).inserted }
        let supported = [
            "compatible.example", "preferred.example", "gateway.example",
            "different.example", "stale.example", "empty-headers.example"
        ]
        if temporarilyUnavailable || (!supported.contains(host) && !host.hasPrefix("retry-")) {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let payload: [String: String]
        if url.lastPathComponent == "client_info" {
            payload = ["client_info": host == "different.example" ? "other-identity" : Self.clientInfo, "user_agent": "akd/1.0"]
        } else if host == "stale.example" {
            payload = ["result": "GetHeadersError", "message": "-45061"]
        } else if host == "empty-headers.example" {
            payload = ["X-Apple-I-MD-M": host, "X-Apple-I-MD": "", "X-Apple-I-MD-RINFO": "1"]
        } else {
            payload = ["X-Apple-I-MD-M": host, "X-Apple-I-MD": UUID().uuidString, "X-Apple-I-MD-RINFO": "1"]
        }
        let status = host == "gateway.example" && url.lastPathComponent == "get_headers" ? 502 : 200
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}


private actor BackgroundAnisetteTestServerStore: AnisetteServerStore {
    private var selected: String?
    private var working: String?
    private(set) var lastReadWasReadOnly = false

    func selectedServerID(readOnly: Bool) async -> String? {
        lastReadWasReadOnly = readOnly
        return selected
    }
    func saveSelectedServerID(_ id: String?) async { selected = id }
    func lastWorkingServerID() async -> String? { working }
    func saveLastWorkingServerID(_ id: String) async { working = id }
}
