import CryptoKit
import Foundation
@preconcurrency import AltSign

/// One background renewal round owns one failover search at a time. Callers
/// still receive fresh headers and share only server metadata and terminal failure.
actor BackgroundRenewalAnisette {
    @TaskLocal static var current: BackgroundRenewalAnisette?

    private var isFetching = false
    private var terminalFailure: (any Error)?
    private var hasRetriedNetworkFailure = false
    private(set) var preferredServer: (server: AnisetteServer, info: AnisetteV3ClientInfo)?

    func acquire() async throws {
        while isFetching {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        if let terminalFailure { throw terminalFailure }
        isFetching = true
    }

    func takeNetworkRetry() -> Bool {
        guard !hasRetriedNetworkFailure else { return false }
        hasRetriedNetworkFailure = true
        return true
    }

    func finish(
        preferred: (AnisetteServer, AnisetteV3ClientInfo)? = nil,
        failure: (any Error)? = nil
    ) {
        if let preferred { preferredServer = preferred }
        if let failure { terminalFailure = failure }
        isFetching = false
    }
}

struct AnisetteV3Client: AnisetteEnvironmentManaging {
    /// 与 isideload `grandslam.rs` 的 `base_headers` 逐字一致的两个指纹头，
    /// 也与 `upstream/AltSign` 的同名常量保持一致（那边作用于 SRP，这边作用于
    /// provisioning）。
    private static let grandSlamAuthenticationXcodeVersion = "27.0 (27A5218g)"
    private static let grandSlamAuthenticationAppInfo = "com.apple.gs.xcode.auth"

    /// 服务器没有给 `user_agent` 时的兜底（与 isideload 旧版硬编码值一致）。
    private static let akdUserAgent = "akd/1.0 CFNetwork/808.1.4"

    /// 在 ADI 比对、注册和登录之前统一客户端身份。旧身份戳保持原值，
    /// 让已有的缓存迁移逻辑在系统标记变更时重新注册。
    static func authenticationClientInfo(
        advertisedClientInfo: String,
        advertisedUserAgent: String
    ) -> AnisetteV3ClientInfo {
        let clientInfo = advertisedClientInfo
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
        let userAgent = advertisedUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        return AnisetteV3ClientInfo(
            clientInfo: clientInfo,
            userAgent: userAgent.isEmpty ? akdUserAgent : userAgent
        )
    }

    /// Anisette 时间格式（ISO8601 UTC），两处复用，避免每次新建 DateFormatter。
    private static let iso8601UTCFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private let servers: [AnisetteServer]
    private let session: URLSession
    /// SideInstaller 风格远程 v3 会话状态。与旧本机 ADI 状态隔离，不能互相覆盖。
    private let remoteStore: any AnisetteProvisioningStore
    /// 只保存稳定的设备 identifier；保留旧值以维持设备身份连续性。
    private let identityStore: any AnisetteProvisioningStore
    private let serverStore: any AnisetteServerStore
    private let serverHealth = AnisetteServerHealth()
    /// 全量操作日志：每个决策点（选服务器、取身份、ADI 命中/作废、provisioning
    /// 成败、get_headers 结果）都写一条，真机排障时能完整还原一次添加账号做了什么。
    private let logStore: SealLogStore?

    /// 远程降级的总时长预算：避免服务器逐个重试把添加账号拖到数分钟
    private static let remoteFallbackBudgetSeconds: TimeInterval = 120
    /// 后台续签只需在现有 ADI 上取新请求头。四台 iLoader 当前服务器各允许
    /// `client_info` 和 `get_headers` 最多 10 秒，90 秒总预算能覆盖完整的四站回退。
    private static let backgroundFallbackBudgetSeconds: Int64 = 90
    private static let backgroundRequestTimeout = Duration.seconds(10)

    init(
        servers: [AnisetteServer] = AnisetteServerCatalog.official,
        session: URLSession = .shared,
        store: (any AnisetteProvisioningStore)? = nil,
        identityStore: (any AnisetteProvisioningStore)? = nil,
        serverStore: any AnisetteServerStore = UserDefaultsAnisetteServerStore(),
        logStore: SealLogStore? = nil
    ) {
        self.servers = servers
        self.session = session
        let remoteStore = store ?? KeychainAnisetteProvisioningStore(
            service: SealKeychainServices.remoteAnisetteProvisioning
        )
        let identityStore = identityStore ?? KeychainAnisetteProvisioningStore(
            service: SealKeychainServices.anisetteProvisioning
        )
        self.remoteStore = remoteStore
        self.identityStore = identityStore
        self.serverStore = serverStore
        self.logStore = logStore
    }

    /// 写一条 anisette 操作日志（脱敏由 SealLogStore 保证）。
    /// 日志永不中断主流程：`try?` 吞掉写入失败，绝不能让记日志把登录搞崩。
    private func trace(
        _ message: String,
        level: SealLogEntry.Level = .info
    ) async {
        try? await logStore?.append(category: .account, level: level, message: "[anisette] \(message)")
    }

    /// SideInstaller 的默认策略：认证、验证码、认证后验证和门户请求始终用同一个
    /// 远程 v3 Anisette 会话。不能先用远程取得 authToken、随后切回本机 ADI。

    /// 认证路径的固定 locale：与身份串保持同一套声明，不取设备 locale
    /// （中文机取 `Locale.current` 会得到 zh_CN，与身份串自相矛盾）。
    private static let authenticationLocaleIdentifier = "en_US"

    func fetch() async throws -> ALTAnisetteData {
        let identity = try await loadIdentity()
        await trace("fetch 开始，声明身份将取自服务器")
        if let background = BackgroundRenewalAnisette.current {
            // Even a missing cache must pass through this round's gate. Otherwise parallel
            // app-renewal tasks can provision concurrently and overwrite each other's ADI.
            return try await fetchForBackgroundRenewal(identity: identity, round: background)
        }
        return try await fetchRemote(identity: identity)
    }

    func fetchForAuthentication() async throws -> ALTAnisetteData {
        await trace("fetchForAuthentication（认证专用，与后续门户请求同一会话）")
        return try await fetch()
    }

    func fetchForCompatibilityRetry(expectedDeviceID: String) async throws -> ALTAnisetteData {
        // 兼容尝试不得创建、删除或改写共享 identifier/ADI，也不触发服务器选择迁移。
        guard let encoded = try await identityStore.loadIdentifier(),
              let bytes = Data(base64Encoded: encoded),
              let state = try await remoteStore.load() else {
            throw AnisetteV3Error.staleProvisioning
        }
        let identity = try AnisetteV3Identity(bytes: bytes)
        guard identity.deviceIdentifier.caseInsensitiveCompare(expectedDeviceID) == .orderedSame,
              state.identifier == identity.encodedIdentifier else {
            throw AnisetteV3Error.staleProvisioning
        }
        var lastError: Error?
        let deadline = Date().addingTimeInterval(Self.remoteFallbackBudgetSeconds)
        let candidates = await candidateServers(readOnly: true)
        for server in candidates {
            try Task.checkCancellation()
            if Date() > deadline { break }
            do {
                let timeout = Self.probeTimeout(server, among: candidates)
                let clientInfo = try await fetchClientInfo(from: server.url, timeout: timeout)
                guard state.matches(clientInfo: clientInfo.clientInfo) else { continue }
                return try await fetchHeaders(from: server.url, state: state, clientInfo: clientInfo, identity: identity, timeout: timeout)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                lastError = error
            }
        }
        throw Self.allServersFailure(lastError: lastError)
    }

    func resetProvisioning() async {
        // 只重置远程 v3 provisioning 状态；稳定 identifier 和旧本机 ADI 都不删除。
        await trace("resetProvisioning：作废远程 ADI（identifier 保留）", level: .warning)
        try? await remoteStore.remove()
    }

    func resync(sim: String) async throws -> ALTAnisetteData {
        let identity = try await loadIdentity()
        await trace("resync 开始，sim 长度=\(sim.count)")
        guard let state = try await remoteStore.load(), state.identifier == identity.encodedIdentifier else {
            await trace("resync 失败：无远程 ADI，需先走 fetch() 重新 provisioning", level: .warning)
            throw AnisetteV3Error.staleProvisioning
        }
        var lastError: Error?
        let candidates = await candidateServers()
        for server in candidates {
            try Task.checkCancellation()
            do {
                let timeout = Self.probeTimeout(server, among: candidates)
                let clientInfo = try await fetchClientInfo(from: server.url, timeout: timeout)
                guard state.matches(clientInfo: clientInfo.clientInfo) else {
                    await trace("resync：服务器=\(server.displayName) 身份不匹配")
                    throw AnisetteV3Error.staleProvisioning
                }
                let data = try await fetchHeaders(from: server.url, state: state, clientInfo: clientInfo, identity: identity, sim: sim, timeout: timeout)
                try Task.checkCancellation()
                await rememberSuccess(server)
                await trace("resync 成功，服务器=\(server.displayName)")
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                await trace("resync 服务器=\(server.displayName) 失败：\(Self.describe(error))", level: .warning)
                lastError = error
            }
        }
        await trace("resync 失败，最后错误=\(lastError.map(Self.describe) ?? "无")", level: .error)
        throw Self.allServersFailure(lastError: lastError)
    }

    private func fetchForBackgroundRenewal(
        identity: AnisetteV3Identity,
        round: BackgroundRenewalAnisette
    ) async throws -> ALTAnisetteData {
        try await round.acquire()
        do {
            do {
                return try await fetchRemote(identity: identity, round: round)
            } catch where AppleServiceFailurePolicy.isAnisetteAllServersNetworkFailure(error) {
                guard await round.takeNetworkRetry() else { throw error }
                await trace("后台续签：Anisette 暂不可达，等待后在同一轮重新连接", level: .warning)
                try await Task.sleep(for: .seconds(2))
                return try await fetchRemote(identity: identity, round: round)
            }
        } catch {
            await round.finish(failure: error is CancellationError ? nil : error)
            throw error
        }
    }

    private func fetchRemote(
        identity: AnisetteV3Identity,
        round: BackgroundRenewalAnisette? = nil
    ) async throws -> ALTAnisetteData {
        // 后台只在拿到本轮执行权后读取，避免排队的请求重复注册。
        let preferred = await round?.preferredServer
        let candidates = await candidateServers(preferred: preferred?.server)
        let deadline = ContinuousClock.now.advanced(by: .seconds(Self.remoteFallbackBudgetSeconds))
        guard let state = try await remoteStore.load(),
              state.identifier == identity.encodedIdentifier,
              state.clientInfo != nil else {
            await trace("无匹配的 ADI，执行 provisioning")
            let data = try await fetchWithNewProvisioning(identity: identity, servers: candidates, deadline: deadline)
            await round?.finish()
            return data
        }

        // 复用和重新注册都限定在本次选择范围内，不能从缓存引入其他服务。
        let searchDeadline = round == nil
            ? deadline
            : ContinuousClock.now.advanced(by: .seconds(Self.backgroundFallbackBudgetSeconds))
        var lastNetworkError: Int?
        var lastError: Error?
        var identities: [String: AnisetteV3ClientInfo] = [:]
        var matchedStoredIdentity = false
        var staleProvisioning = false
        for server in candidates {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to: searchDeadline)
            guard remaining > .zero else { break }
            do {
                let info: AnisetteV3ClientInfo
                if let preferred, preferred.server == server,
                   state.matches(clientInfo: preferred.info.clientInfo) {
                    info = preferred.info
                } else {
                    let timeout = round == nil ? Self.probeTimeout(server, among: candidates) : min(remaining, Self.backgroundRequestTimeout)
                    info = try await fetchClientInfo(from: server.url, timeout: timeout)
                }
                identities[server.id] = info
                guard state.matches(clientInfo: info.clientInfo) else {
                    await trace("服务器=\(server.displayName) 身份不匹配，保留 ADI")
                    continue
                }
                matchedStoredIdentity = true
                let headerBudget = ContinuousClock.now.duration(to: searchDeadline)
                guard headerBudget > .zero else { break }
                let data = try await fetchHeaders(
                    from: server.url, state: state, clientInfo: info,
                    identity: identity, timeout: round == nil ? Self.probeTimeout(server, among: candidates) : min(headerBudget, Self.backgroundRequestTimeout)
                )
                try Task.checkCancellation()
                await rememberSuccess(server)
                await trace("复用 ADI 成功，服务器=\(server.displayName)")
                await round?.finish(preferred: (server, info))
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if (error as? AnisetteV3Error) == .staleProvisioning {
                    staleProvisioning = true
                }
                if round != nil, let network = Self.allServersFailure(lastError: error) as? AnisetteAllServersNetworkFailure {
                    lastNetworkError = network.lastURLErrorCode
                }
                await trace("服务器=\(server.displayName) 失败：\(Self.describe(error))", level: .warning)
                lastError = error
            }
        }
        // HTTP 错误或异常响应不能证明 ADI 失效。明确失效或没有匹配身份时才尝试迁移。
        if staleProvisioning || (!identities.isEmpty && !matchedStoredIdentity) {
            await trace("ADI 明确失效或可用服务均不匹配，尝试重新 provisioning", level: .warning)
            let data = try await fetchWithNewProvisioning(
                identity: identity, servers: candidates, deadline: deadline, knownIdentities: identities
            )
            await round?.finish()
            return data
        }
        if let lastNetworkError {
            throw AnisetteAllServersNetworkFailure(lastURLErrorCode: lastNetworkError)
        }
        throw Self.allServersFailure(lastError: lastError)
    }

    private func fetchWithNewProvisioning(
        identity: AnisetteV3Identity,
        servers: [AnisetteServer],
        deadline: ContinuousClock.Instant,
        knownIdentities: [String: AnisetteV3ClientInfo] = [:]
    ) async throws -> ALTAnisetteData {
        var lastError: Error?
        for server in servers {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw AnisetteAllServersNetworkFailure(lastURLErrorCode: URLError.timedOut.rawValue)
            }
            do {
                let info: AnisetteV3ClientInfo
                if let known = knownIdentities[server.id] {
                    info = known
                } else {
                    info = try await fetchClientInfo(from: server.url, timeout: Self.probeTimeout(server, among: servers))
                }
                await trace("开始 provisioning，服务器=\(server.displayName)")
                let state = try await provision(on: server.url, clientInfo: info, identity: identity)
                let data = try await fetchHeaders(from: server.url, state: state, clientInfo: info, identity: identity)
                // 新服务能返回有效请求头后才替换原缓存，失败或取消时仍可回到旧服务。
                try Task.checkCancellation()
                try await remoteStore.save(state)
                await rememberSuccess(server)
                await trace("新 ADI 取请求头成功，服务器=\(server.displayName)")
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if (error as? URLError)?.code == .cancelled { throw CancellationError() }
                await trace("provisioning 服务器=\(server.displayName) 失败：\(Self.describe(error))", level: .warning)
                lastError = error
            }
        }
        throw Self.allServersFailure(lastError: lastError)
    }

    /// 候选服务器**全灭终局**的错误整形：只有最后一个错误是网络错误（`URLError` /
    /// `NSURLErrorDomain`）时，才包上 `AnisetteAllServersNetworkFailure` 来源标记再抛。
    ///
    /// 只有自动模式允许在循环内部切换服务。非网络终局
    /// （如 `AnisetteV3Error.provisioningFailed`）原样上抛，保持原有归因。
    /// 没有任何错误时维持旧行为（`unavailable`）。
    private static func allServersFailure(lastError: Error?) -> Error {
        guard let lastError else { return AnisetteV3Error.unavailable }
        if let urlError = lastError as? URLError {
            return AnisetteAllServersNetworkFailure(lastURLErrorCode: urlError.code.rawValue)
        }
        let nsError = lastError as NSError
        if nsError.domain == NSURLErrorDomain {
            return AnisetteAllServersNetworkFailure(lastURLErrorCode: nsError.code)
        }
        return lastError
    }

    func availableServers() async -> [AnisetteServer] {
        servers
    }

    func selectedServerID() async -> String? {
        await serverStore.selectedServerID(readOnly: false)
    }

    func selectServer(id: String?) async {
        if let id, !servers.contains(where: { $0.id == id }) { return }
        await serverStore.saveSelectedServerID(id)
    }

    /// 把错误压缩成一行，便于日志归因（不要 dump 全量 userInfo，脱敏由 SealLogStore 兜底）。
    private static func describe(_ error: Error) -> String {
        if let e = error as? AnisetteV3Error {
            switch e {
            case .invalidIdentifier: return "invalidIdentifier"
            case .invalidServerResponse: return "invalidServerResponse"
            case .provisioningFailed: return "provisioningFailed"
            case .staleProvisioning: return "staleProvisioning"
            case .unavailable: return "unavailable"
            case .rejectedIdentity: return "rejectedIdentity(服务器身份会被 Apple 拒)"
            }
        }
        if let urlError = error as? URLError {
            return "URLError(\(urlError.code.rawValue))"
        }
        return String(describing: error)
    }

    private func loadIdentity() async throws -> AnisetteV3Identity {
        if let encoded = try await identityStore.loadIdentifier(),
           let bytes = Data(base64Encoded: encoded) {
            await trace("设备 identifier 复用已有值（与 authToken 绑定，不重置）")
            return try AnisetteV3Identity(bytes: bytes)
        }
        await trace("首次生成设备 identifier（随机 16 字节）")

        var generator = SystemRandomNumberGenerator()
        let bytes = Data((0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let encoded = bytes.base64EncodedString()
        try await identityStore.saveIdentifier(encoded)
        return try AnisetteV3Identity(bytes: bytes)
    }

    private func fetchClientInfo(from server: URL, timeout: Duration? = nil) async throws -> AnisetteV3ClientInfo {
        let url = server.appendingPathComponent("v3").appendingPathComponent("client_info")
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await requestData(request, server: server, timeout: timeout)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                await trace("client_info 非 2xx：\(server.host ?? "?") status=\((response as? HTTPURLResponse)?.statusCode ?? -1)", level: .warning)
                throw AnisetteV3Error.invalidServerResponse
            }
            return try Self.parseClientInfo(data: data)
        } catch let e as AnisetteV3Error {
            if case .rejectedIdentity = e {
                await trace("client_info 身份被拒（必被 Apple 拒），跳过 \(server.host ?? "?")", level: .warning)
            }
            throw e
        }
    }

    /// V3 服务不能通过重定向绕过手选或候选顺序。Apple 自身的请求不使用该代理。
    final class ServerRedirectPolicy: NSObject, URLSessionTaskDelegate {
        static let shared = ServerRedirectPolicy()

        static func allows(from source: URL?, to destination: URL?) -> Bool {
            guard let source, let destination, let host = source.host?.lowercased(),
                  let scheme = source.scheme?.lowercased(), ["https", "wss"].contains(scheme) else { return false }
            return destination.scheme?.lowercased() == scheme &&
                destination.host?.lowercased() == host && (destination.port ?? 443) == (source.port ?? 443)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(Self.allows(from: task.originalRequest?.url, to: request.url) ? request : nil)
        }
    }

    /// 只观察 V3 节点的 HTTP 请求。Apple、钥匙串、身份不匹配和本机离线都不计入节点故障。
    private func requestData(_ request: URLRequest, server: URL, timeout: Duration?) async throws -> (Data, URLResponse) {
        do {
            let result = try await performRequest(request, timeout: timeout)
            try Task.checkCancellation()
            if let status = (result.1 as? HTTPURLResponse)?.statusCode, (500...599).contains(status) {
                await serverHealth.recordFailure(server)
            }
            return result
        } catch let error as URLError {
            try Task.checkCancellation()
            switch error.code {
            case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost:
                await serverHealth.recordFailure(server)
            default: break
            }
            throw error
        }
    }

    private func performRequest(_ request: URLRequest, timeout: Duration?) async throws -> (Data, URLResponse) {
        guard let timeout else { return try await session.data(for: request, delegate: ServerRedirectPolicy.shared) }
        let components = timeout.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        do {
            return try await HardTimeout.run(seconds: seconds) { [session] in
                try await session.data(for: request, delegate: ServerRedirectPolicy.shared)
            }
        } catch is HardTimeout.TimeoutError {
            throw URLError(.timedOut)
        }
    }

    static func parseClientInfo(data: Data) throws -> AnisetteV3ClientInfo {
        let json: [String: Any]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AnisetteV3Error.invalidServerResponse
            }
            json = value
        } catch let error as AnisetteV3Error {
            throw error
        } catch {
            throw AnisetteV3Error.invalidServerResponse
        }
        guard let clientInfo = json["client_info"] as? String,
              !clientInfo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnisetteV3Error.invalidServerResponse
        }
        let userAgent = json["user_agent"] as? String ?? ""
        return Self.authenticationClientInfo(
            advertisedClientInfo: clientInfo,
            advertisedUserAgent: userAgent
        )
    }

    private func provision(
        on server: URL,
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity
    ) async throws -> AnisetteProvisioningState {
        let urls = try await provisioningURLs(clientInfo: clientInfo, identity: identity)
        var socketRequest = URLRequest(url: try websocketURL(for: server))
        socketRequest.timeoutInterval = 15
        let socket = session.webSocketTask(with: socketRequest)
        socket.delegate = ServerRedirectPolicy.shared
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }

        while true {
            let json = try await receiveJSON(from: socket)
            guard let result = json["result"] as? String else {
                await trace("provisioning WS 消息缺少 result 字段：\(Array(json.keys).sorted().joined(separator: ","))", level: .error)
                throw AnisetteV3Error.provisioningFailed
            }
            await trace("provisioning WS 消息：\(result)")

            switch result {
            case "GiveIdentifier":
                try await send(["identifier": identity.encodedIdentifier], through: socket)

            case "GiveStartProvisioningData":
                let spim = try await startProvisioning(
                    at: urls.start,
                    clientInfo: clientInfo,
                    identity: identity
                )
                await trace("startProvisioning 取到 spim（长度 \(spim.count)）")
                try await send(["spim": spim], through: socket)

            case "GiveEndProvisioningData":
                guard let cpim = json["cpim"] as? String, cpim.isEmpty == false else {
                    await trace("GiveEndProvisioningData 缺少 cpim", level: .error)
                    throw AnisetteV3Error.provisioningFailed
                }
                let endData = try await finishProvisioning(
                    at: urls.end,
                    cpim: cpim,
                    clientInfo: clientInfo,
                    identity: identity
                )
                await trace("finishProvisioning 成功，回送 \(endData.count) 字节")
                try await send(endData, through: socket)

            case "ProvisioningSuccess":
                guard let adiPB = json["adi_pb"] as? String,
                      let state = AnisetteProvisioningState(
                        identifier: identity.encodedIdentifier,
                        adiPB: adiPB,
                        clientInfo: clientInfo.clientInfo
                      ) else {
                    await trace("ProvisioningSuccess 缺少 adi_pb 或状态构造失败", level: .error)
                    throw AnisetteV3Error.provisioningFailed
                }
                await trace("provisioning 完成，adi_pb 长度 \(adiPB.count)")
                return state

            default:
                if result.contains("Error") || result.contains("Invalid") ||
                    result == "ClosingPerRequest" || result == "Timeout" || result == "TextOnly" {
                    await trace("provisioning WS 报错：\(result)，附带字段=\(json.filter { $0.key != "result" }.keys.sorted().joined(separator: ","))", level: .error)
                    throw AnisetteV3Error.provisioningFailed
                }
                await trace("provisioning WS 未知消息，忽略：\(result)", level: .warning)
            }
        }
    }

    private func provisioningURLs(
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity
    ) async throws -> (start: URL, end: URL) {
        guard let url = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup") else {
            throw AnisetteV3Error.provisioningFailed
        }
        let request = appleRequest(
            url: url,
            clientInfo: clientInfo,
            identity: identity
        )
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                format: nil
              ) as? [String: [String: Any]],
              let startString = plist["urls"]?["midStartProvisioning"] as? String,
              let endString = plist["urls"]?["midFinishProvisioning"] as? String,
              let start = URL(string: startString),
              let end = URL(string: endString) else {
            await trace("lookup 失败：status=\((response as? HTTPURLResponse)?.statusCode ?? -1)，body 长度=\(data.count)", level: .error)
            throw AnisetteV3Error.provisioningFailed
        }
        await trace("lookup 成功：midStartProvisioning=\(start.host ?? "?")，midFinishProvisioning=\(end.host ?? "?")")
        return (start, end)
    }

    private func startProvisioning(
        at url: URL,
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity
    ) async throws -> String {
        let body: [String: [String: Any]] = [
            "Header": [:],
            "Request": [:]
        ]
        let data = try await postApplePlist(
            url: url,
            body: body,
            clientInfo: clientInfo,
            identity: identity
        )
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            format: nil
        ) as? [String: [String: Any]],
        let spim = plist["Response"]?["spim"] as? String else {
            throw AnisetteV3Error.provisioningFailed
        }
        return spim
    }

    private func finishProvisioning(
        at url: URL,
        cpim: String,
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity
    ) async throws -> [String: String] {
        let body: [String: [String: Any]] = [
            "Header": [:],
            "Request": ["cpim": cpim]
        ]
        let data = try await postApplePlist(
            url: url,
            body: body,
            clientInfo: clientInfo,
            identity: identity
        )
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            format: nil
        ) as? [String: [String: Any]],
        let ptm = plist["Response"]?["ptm"] as? String,
        let tk = plist["Response"]?["tk"] as? String else {
            throw AnisetteV3Error.provisioningFailed
        }
        return ["ptm": ptm, "tk": tk]
    }

    private func postApplePlist(
        url: URL,
        body: [String: [String: Any]],
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity
    ) async throws -> Data {
        var request = appleRequest(
            url: url,
            clientInfo: clientInfo,
            identity: identity
        )
        request.httpMethod = "POST"
        request.httpBody = try PropertyListSerialization.data(
            fromPropertyList: body,
            format: .xml,
            options: 0
        )
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw AnisetteV3Error.provisioningFailed
        }
        return data
    }

    private func fetchHeaders(
        from server: URL,
        state: AnisetteProvisioningState,
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity,
        sim: String? = nil,
        timeout: Duration? = nil
    ) async throws -> ALTAnisetteData {
        let url = server.appendingPathComponent("v3").appendingPathComponent("get_headers")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: String] = [
            "identifier": state.identifier,
            "adi_pb": state.adiPB
        ]
        if let sim {
            payload["sim"] = sim
            // isideload 对应字段用 `Uuid::to_string` 与 `hex::encode`，均为小写。
            payload["device_id"] = identity.deviceIdentifier.lowercased()
            payload["md_lu"] = identity.localUserID.lowercased()
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await requestData(request, server: server, timeout: timeout)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            await trace("get_headers 非 2xx：\(server.host ?? "?") status=\((response as? HTTPURLResponse)?.statusCode ?? -1)，body 长度=\(data.count)", level: .warning)
            throw AnisetteV3Error.invalidServerResponse
        }
        let json: [String: String]
        do {
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                await trace("get_headers 响应不是 JSON 字符串字典", level: .warning)
                throw AnisetteV3Error.invalidServerResponse
            }
            json = value
        } catch let error as AnisetteV3Error {
            throw error
        } catch {
            throw AnisetteV3Error.invalidServerResponse
        }
        if json["result"] == "GetHeadersError" {
            let message = json["message"] ?? "无 message"
            if message.contains("-45061") {
                await trace("get_headers 返回 -45061（ADI 未 provision），判为 staleProvisioning", level: .warning)
                throw AnisetteV3Error.staleProvisioning
            }
            await trace("get_headers 返回 GetHeadersError：\(message)", level: .error)
            throw AnisetteV3Error.provisioningFailed
        }
        await trace("get_headers 成功：拿到 X-Apple-I-MD-M/\(json["X-Apple-I-MD"] != nil ? "MD✓" : "MD✗")/\(json["X-Apple-I-MD-RINFO"] != nil ? "RINFO✓" : "RINFO✗")")

        var formatted: [String: String] = [
            "deviceSerialNumber": "0",
            "deviceDescription": clientInfo.clientInfo,
            // 服务器声明的 User-Agent 随数据一起带走：GSA 请求头必须用它，
            // 与 `deviceDescription` 成对（isideload 的 `base_headers` 同形态），
            // 不能在认证侧另写一个固定值，否则身份与 UA 不是同一台「机器」。
            "userAgent": clientInfo.userAgent,
            // 与 header 值保持同一小写形态，Apple 看到的设备标识在两处一致。
            "localUserID": identity.localUserID.lowercased(),
            "deviceUniqueIdentifier": identity.deviceIdentifier.lowercased(),
            "date": Self.currentDateString(),
            // 固定 en_US：声明身份串本身以 en_US 为基准。
            // 取 Locale.current 会在中文机上得到 zh_CN，与身份串自相矛盾
            // （isideload 的 get_client_provided_data() 同样写死 en_US）。
            "locale": Self.authenticationLocaleIdentifier,
            "timeZone": TimeZone.current.abbreviation() ?? "PST"
        ]
        guard let machineID = json["X-Apple-I-MD-M"], !machineID.isEmpty,
              let oneTimePassword = json["X-Apple-I-MD"], !oneTimePassword.isEmpty,
              let routingInfo = json["X-Apple-I-MD-RINFO"], !routingInfo.isEmpty else {
            throw AnisetteV3Error.invalidServerResponse
        }
        formatted["machineID"] = machineID
        formatted["oneTimePassword"] = oneTimePassword
        formatted["routingInfo"] = routingInfo
        guard let anisette = ALTAnisetteData(json: formatted) else {
            throw AnisetteV3Error.invalidServerResponse
        }
        return anisette
    }

    private func appleRequest(
        url: URL,
        clientInfo: AnisetteV3ClientInfo,
        identity: AnisetteV3Identity
    ) -> URLRequest {
        var request = URLRequest(url: url)
        // 与 isideload `GrandSlam::base_headers` + `provisioning_headers` 逐项对齐：
        // provisioning 请求同样带 `X-Xcode-Version` / `X-Apple-App-Info`（此前漏发），
        // `Accept` 用 plist 而不是 `*/*`，并且**不发** `X-Apple-I-Client-Time` /
        // `X-Apple-Locale` / `X-Apple-I-TimeZone` —— isideload 把这三个显式注释掉了，
        // 说明刻意不发，Seal 不该多发。
        request.setValue(clientInfo.clientInfo,
                         forHTTPHeaderField: "X-Mme-Client-Info")
        request.setValue(clientInfo.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue(
            Self.grandSlamAuthenticationXcodeVersion,
            forHTTPHeaderField: "X-Xcode-Version"
        )
        request.setValue(
            Self.grandSlamAuthenticationAppInfo,
            forHTTPHeaderField: "X-Apple-App-Info"
        )
        request.timeoutInterval = 20
        // 对齐 AltSign 与 iloader(2.3.3)：gsa.apple.com 对复用上次失败留下的 idle
        // 连接敏感（代理/TUN 切换后残留连接再复用会被 Apple 回 503），关键 provisioning
        // 请求每次走新连接。
        request.setValue("close", forHTTPHeaderField: "Connection")
        // isideload 用 `hex::encode` 与 `Uuid::to_string`，两者都是小写；此前用大写
        // 导致与参考实现的 header 值逐字节不一致。
        request.setValue(
            identity.localUserID.lowercased(),
            forHTTPHeaderField: "X-Apple-I-MD-LU"
        )
        request.setValue(
            identity.deviceIdentifier.lowercased(),
            forHTTPHeaderField: "X-Mme-Device-Id"
        )
        return request
    }

    private func websocketURL(for server: URL) throws -> URL {
        guard var components = URLComponents(
            url: server,
            resolvingAgainstBaseURL: false
        ) else {
            throw AnisetteV3Error.invalidServerResponse
        }
        components.scheme = "wss"
        guard let baseURL = components.url else {
            throw AnisetteV3Error.invalidServerResponse
        }
        return baseURL
            .appendingPathComponent("v3")
            .appendingPathComponent("provisioning_session")
    }

    private func send(
        _ values: [String: String],
        through socket: URLSessionWebSocketTask
    ) async throws {
        let data = try JSONSerialization.data(withJSONObject: values)
        guard let string = String(data: data, encoding: .utf8) else {
            throw AnisetteV3Error.provisioningFailed
        }
        try await socket.send(.string(string))
    }

    /// 单次 WebSocket 接收超时并解析为 JSON。
    /// request.timeoutInterval 只约束建连，receive 本身可以无限期挂起；
    /// 挂起时按 provisioning 失败处理，换下一个服务器。
    private func receiveJSON(
        from socket: URLSessionWebSocketTask
    ) async throws -> [String: Any] {
        // URLSessionWebSocketTask 的 Sendable 标注随 SDK 版本不一，用 @unchecked 包装
        // 穿过竞速边界；URLSessionWebSocketTask 本身线程安全。
        final class SendableSocket: @unchecked Sendable {
            let task: URLSessionWebSocketTask
            init(_ task: URLSessionWebSocketTask) { self.task = task }
        }
        let boxed = SendableSocket(socket)
        let text: String
        do {
            text = try await HardTimeout.run(seconds: 20) {
                let message = try await boxed.task.receive()
                switch message {
                case .string(let string):
                    return string
                case .data(let data):
                    return String(decoding: data, as: UTF8.self)
                @unknown default:
                    return ""
                }
            }
        } catch is HardTimeout.TimeoutError {
            throw AnisetteV3Error.provisioningFailed
        }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw AnisetteV3Error.provisioningFailed
        }
        return json
    }

    private static func currentDateString() -> String {
        return iso8601UTCFormatter.string(from: Date())
    }

    private static func probeTimeout(_ server: AnisetteServer, among candidates: [AnisetteServer]) -> Duration? {
        // 仅自动模式且还有其他候选时加快切换。手选和最后一个节点沿用原请求时限。
        server == candidates.last ? nil : .seconds(6)
    }

    private func rememberSuccess(_ server: AnisetteServer) async {
        await serverHealth.recordSuccess(server.url)
        await serverStore.saveLastWorkingServerID(server.id)
    }

    private func candidateServers(readOnly: Bool = false, preferred: AnisetteServer? = nil) async -> [AnisetteServer] {
        let selectedID = await serverStore.selectedServerID(readOnly: readOnly)
        let configured = AnisetteServerCatalog.candidates(selectedID: selectedID, among: servers)
            .filter { $0.url.scheme == "https" }
        guard selectedID == nil, configured.count > 1 else { return configured }
        return await serverHealth.ordered(configured, preferred: preferred, lastWorkingID: serverStore.lastWorkingServerID())
    }
}

struct AnisetteV3ClientInfo: Equatable, Sendable {
    let clientInfo: String
    let userAgent: String
}

/// anisette 候选服务器全部以网络错误终局的**来源标记**（不是新的失败语义本身）。
///
/// 背景（2026-10-22 真机 log-46，20:06:48）：17 台候选服务器全部
/// `URLError(-1004)` 不可达，根源是本机网络；但全灭时抛出的裸 `URLError`
/// 没有任何 anisette 来源信息，上层只能按「Apple 开发者服务传输失败」
/// 归成 `SEAL-NET-102`，文案指错方向。故全灭终局改为抛这个标记，
/// 由 `AppleServiceFailurePolicy.transportAttribution(for:)` 分开归因
/// （新码 `SEAL-ANI-116`）；真正的 Apple 门户传输失败仍走 `SEAL-NET-102`。
struct AnisetteAllServersNetworkFailure: Error, Equatable, Sendable {
    /// 最后一台候选失败的网络错误码（如 -1004 = cannotConnectToHost）。
    let lastURLErrorCode: Int?
}

typealias AnisetteClient = AnisetteV3Client
