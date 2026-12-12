import SwiftUI
import UIKit

/// SwiftUI still owns the window and handles non-file deep links.
@MainActor
final class SealFileSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        receive(connectionOptions.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        receive(contexts)
    }

    private func receive(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts where context.url.isFileURL {
            SealIncomingURLQueue.shared.enqueue(context.url)
        }
    }
}

final class SealAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication { configuration.delegateClass = SealFileSceneDelegate.self }
        return configuration
    }

    func application(
        _ application: UIApplication, open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL else { return false }
        SealIncomingURLQueue.shared.enqueue(url)
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        UpdateIPADownloader.setBackgroundSessionCompletionHandler(for: identifier, completionHandler)
    }
}

@main
@MainActor
struct SealApp: App {
    @UIApplicationDelegateAdaptor(SealAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    private let container: AppContainer
    private let notificationPresenter: SealNotificationPresenter
    private let pendingFirstLaunch: Bool
    private static let pendingFirstLaunchKey = "firstRun.pendingAgreement"

    init() {
        let defaults = UserDefaults.standard
        // The removed manual loopback override must not survive an upgrade.
        defaults.removeObject(forKey: "seal.device.customEndpoint")
        let firstLaunch = defaults.bool(forKey: Self.pendingFirstLaunchKey)
            || (!AppContainer.hasExistingAppStore()
                && defaults.integer(forKey: AgreementVersion.storageKey) == 0)
        pendingFirstLaunch = firstLaunch
        if firstLaunch {
            defaults.set(true, forKey: Self.pendingFirstLaunchKey)
        }
        let notificationPresenter = SealNotificationPresenter()
        notificationPresenter.install()
        self.notificationPresenter = notificationPresenter
        let container = AppContainer.live()
        self.container = container
        // App Intent / 后台回调不在 SwiftUI 的视图树里、拿不到 environment
        // ⇒ 把这份容器接出去给它们用（只读，见 `SealAppEnvironment`）。
        SealAppEnvironment.install(container)
        SealAppShortcuts.updateAppShortcutParameters()
        // 钥匙串可访问性迁移：**必须同步、且必须在任何钥匙串读取之前**。
        // 锁屏下的后台续签要现读账号密钥与 anisette，条目若还是 `WhenUnlocked` 就会失败
        // （真机表现：日志只剩一句 `Seal.KeychainError 1`）。见 `SealKeychainAccessibility`。
        container.migrateKeychainAccessibilityIfNeeded()
    }

    @StateObject private var incomingURLQueue = SealIncomingURLQueue.shared
    @State private var agreementAccepted = !needsAgreementOnboarding()

    private func acceptAgreement() {
        let defaults = UserDefaults.standard
        if pendingFirstLaunch, SealFirstRunEntry.shouldOfferAfterConsent(
            previousAgreementVersion: defaults.integer(forKey: AgreementVersion.storageKey),
            status: defaults.string(forKey: SealFirstRunEntry.storageKey) ?? ""
        ) {
            defaults.set(SealFirstRunEntry.welcome, forKey: SealFirstRunEntry.storageKey)
        }
        defaults.set(AgreementVersion.current, forKey: AgreementVersion.storageKey)
        defaults.removeObject(forKey: Self.pendingFirstLaunchKey)
        agreementAccepted = true
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if agreementAccepted {
                    RootTabView(
                        appsViewModel: container.appsViewModel,
                        settingsViewModel: container.settingsViewModel,
                        sourcesViewModel: container.sourcesViewModel,
                        certificateExportHandler: container.certificateExportHandler,
                        installChannel: container.installChannel,
                        incomingURLQueue: incomingURLQueue,
                        migrateKeychainAccessibility: {
                            container.migrateKeychainAccessibilityIfNeeded()
                        }
                    )
                } else {
                    NavigationStack {
                        AgreementOnboardingView(
                            onAgreed: acceptAgreement,
                            onDeclined: { /* 留在协议页，用户必须同意才能使用 */ }
                        )
                    }
                }
            }
            .onOpenURL { url in
                incomingURLQueue.enqueue(url)
            }
            .onAppear {
                incomingURLQueue.onFileReceived = { [log = container.logStore] in
                    Task { try? await log?.append(category: .ipaImport, message: "系统收到外部分享文件，已加入导入队列。") }
                }
                Task.detached(priority: .utility) { UpdateIPADownloader.restoreBackgroundSessions() }
                incomingURLQueue.recoverInbox()
                let isForeground = scenePhase == .active
                if isForeground { SealLocalOTAInstaller.shared.prefetchIdentityIfNeeded() }
                container.backgroundKeepAlive.setApplicationForeground(isForeground)
                container.appsViewModel.setApplicationForeground(isForeground)
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active:
                    SealLocalOTAInstaller.shared.prefetchIdentityIfNeeded()
                    Task { await container.widgetAppStore?.scheduleWidgetRefresh() }
                    incomingURLQueue.recoverInbox()
                    container.backgroundKeepAlive.setApplicationForeground(true)
                    container.appsViewModel.setApplicationForeground(true)
                case .background:
                    container.backgroundKeepAlive.setApplicationForeground(false)
                    container.appsViewModel.setApplicationForeground(false)
                case .inactive:
                    break
                @unknown default:
                    break
                }
            }
        }
    }
}
