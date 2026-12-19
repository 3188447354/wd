import Foundation
import Testing
@testable import Seal

@Suite("描述文件原生调用：超时后继续持有设备租约")
struct ProfileOnlyOperationLeaseTests {
    @Test("只在已知设备的 Wi-Fi 单独续签 Seal 时并行探测")
    func overlapsOnlyForDeferredSingleSealOnWiFi() {
        func eligible(_ route: OperationNetworkRoute?, seal: Bool = true, deferred: Bool = true, batch: Bool = false) -> Bool {
            ProfileServiceWarmLease.canOverlapPortal(
                isSeal: seal, route: route, hasDeferredDevice: deferred, isBatch: batch
            )
        }
        #expect(eligible(.wifi))
        #expect(!eligible(nil))
        #expect(!eligible(.cellular))
        #expect(!eligible(.wifi, seal: false))
        #expect(!eligible(.wifi, deferred: false))
        #expect(!eligible(.wifi, batch: true))
    }

    @Test("更换设备、切换网络、重建连接或探测过期后必须重新检查")
    func warmLeaseIsScopedToVerifiedSession() {
        func session(_ id: String = "ABC", route: String = "wifi", revision: UInt64 = 0,
                     start: TimeInterval = 1, cellular: Bool = false) -> ProfileServiceSession {
            .init(deviceIdentifier: id, routeSignature: route, revision: revision,
                  startedAt: Date(timeIntervalSince1970: start), usedCellularRoute: cellular)
        }
        let lease = ProfileServiceWarmLease(session: session(), started: 5)
        #expect(lease.isValid(for: session(), expected: "abc", now: 24.9))
        #expect(!lease.isValid(for: session(), expected: "abc", now: 25))
        #expect(!lease.isValid(for: session(), expected: "abc", now: 4))
        #expect(!lease.isValid(for: session(), expected: "def", now: 6))
        #expect(!lease.isValid(for: session("DEF"), expected: "def", now: 6))
        #expect(!lease.isValid(for: session(route: "vpn"), expected: "abc", now: 6))
        #expect(!lease.isValid(for: session(revision: 1), expected: "abc", now: 6))
        #expect(!lease.isValid(for: session(start: 2), expected: "abc", now: 6))
        #expect(!lease.isValid(for: session(cellular: true), expected: "abc", now: 6))
        #expect(!lease.isValid(for: nil, expected: "abc", now: 6))
    }

    @Test("超时中的原生调用完成前必须保留忙碌租约")
    func lateNativeCompletionReleasesLease() {
        var lease = ProfileOnlyOperationLease()
        lease.beginNativeOperation()

        let shouldHold = lease.timedOut()
        #expect(shouldHold)
        #expect(lease.holdBusyUntilCompletion)

        let shouldRelease = lease.nativeOperationCompleted()
        #expect(shouldRelease)
        #expect(lease.nativeOperationInFlight == false)
        #expect(lease.holdBusyUntilCompletion == false)
    }

    @Test("原生调用已返回后才处理超时，不得留下永久租约")
    func completionBeforeTimeoutDoesNotHoldLease() {
        var lease = ProfileOnlyOperationLease()
        lease.beginNativeOperation()

        let lateRelease = lease.nativeOperationCompleted()
        let shouldHold = lease.timedOut()

        #expect(lateRelease == false)
        #expect(shouldHold == false)
        #expect(lease.holdBusyUntilCompletion == false)
    }
}
