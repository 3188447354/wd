import Foundation
import Network
import NetworkExtension
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PairingSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @ObservedObject private var tunnel = SealPacketTunnelController.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sealFirstRunFocus) private var firstRunFocus
    /// 仅在安装或续签的恢复入口显示独立的诊断卡片。
    let runsConnectionDiagnosticOnAppear: Bool
    let onPauseFirstRun: (() -> Void)?
    @State private var isCheckingPairingConditions = false
    @State private var manualCheckRequest: UUID?
    @State private var isSuppressingOfflineHint = false
    @State private var isFileImporterPresented = false
    @State private var isPairingExportWarningPresented = false
    @State private var isPairingFileExporterPresented = false
    @State private var pairingExportDocument: PairingExportDocument?
    @State private var wifiAvailable: Bool?
    @State private var cellularAvailable: Bool?
    @State private var networkRevision = 0
    @State private var observedTunnelInterface: Bool?
    private var verifiedConnection: VerifiedDeviceConnection? {
        viewModel.pairingRecord?.isPaired == true ? viewModel.foregroundDeviceConnection : nil
    }
    @Environment(\.pairingTabActive) private var pairingTabActive
    @Environment(\.dynamicTypeSize) private var pairingTypeSize
    @State private var pairingPageVisible = false
    private var canPresentHint: Bool {
        PairingHintPolicy.shouldPresent(tabActive: pairingTabActive, pageVisible: pairingPageVisible,
                                        foreground: scenePhase == .active)
    }
    @State private var lastAutomaticConnectionHint: String?
    @State private var presentedConnectionHint: (message: String, deadline: ContinuousClock.Instant)?

    init(
        viewModel: SettingsViewModel,
        runsConnectionDiagnosticOnAppear: Bool = false,
        onPauseFirstRun: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.runsConnectionDiagnosticOnAppear = runsConnectionDiagnosticOnAppear
        self.onPauseFirstRun = onPauseFirstRun
    }

    var body: some View {
        pairingFilePresentation
            .sealScreenBackground()
            .onAppear { pairingPageVisible = true }
            .onChange(of: canPresentHint) { _, visible in
                if !visible { presentedConnectionHint = nil }
            }
            .task(id: automaticConnectionHint) { await presentAutomaticConnectionHint() }
            .task(id: scenePhase == .active && wifiAvailable == false && cellularAvailable == false) {
                await monitorOfflineHintSuppression()
            }
            .onChange(of: automaticConnectionHint) { _, message in
                if presentedConnectionHint?.message == lastAutomaticConnectionHint,
                   presentedConnectionHint?.message != message { presentedConnectionHint = nil }
                if canPresentHint && message == nil { lastAutomaticConnectionHint = nil }
            }
            .onDisappear {
                pairingPageVisible = false
                presentedConnectionHint = nil
            }
            .task { await tunnel.refreshStatus() }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await observeNetworkAvailability()
            }
            .task(id: networkRevision) { await checkAfterNetworkChange() }
            .task(id: manualCheckRequest) {
                guard manualCheckRequest != nil else { return }
                let result = await viewModel.testLocalDevVPN()
                guard !Task.isCancelled else { return }
                manualCheckRequest = nil
                switch result {
                case .ready:
                    presentConnectionHint("设备连接正常")
                case .failed(let failure):
                    presentConnectionHint(manualCheckFailureHint(failure))
                default:
                    break
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await monitorTunnelInterface()
            }
            .onReceive(NotificationCenter.default.publisher(for: .sealDeviceSessionWriterReleased)) { _ in
                guard scenePhase == .active else { return }
                networkRevision += 1
            }
            .task(id: scenePhase == .active ? viewModel.phonePairingConnectionRevision : nil) {
                await refreshPairingOnReturn()
            }
    }

    private var pairingScreen: some View {
        ScrollView(showsIndicators: false) {
            pairingContent
        }
        .navigationTitle("设备")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if firstRunFocus?.step == .pairing, let onPauseFirstRun {
                    Button("稍后配对", action: onPauseFirstRun)
                }
            }
        }
        // 配对终态轻反馈（2026-10-24 全 App 震动通道）：配对完成一下、失败一下。
        .sensoryFeedback(trigger: viewModel.phonePairingState) { _, new in
            if new == .completed { return .success }
            if case .failed = new { return .error }
            return nil
        }
    }

    private var pairingFilePresentation: some View {
        pairingScreen
            .background {
                SealLocalFilePicker(isPresented: isFileImporterPresented, contentTypes: [.item],
                                    stagesPickedFiles: false) { result in
                    isFileImporterPresented = false
                    switch result {
                    case .success(let selectedURL):
                        Task { await viewModel.importPairingFile(at: selectedURL) }
                    case .failure:
                        viewModel.alertFailure = ImportFailure(
                            title: "无法打开配对文件",
                            reason: "文件 App 未能交付所选文件。",
                            recovery: "在「我的 iPhone」中重新选择配对文件",
                            code: "SEAL-PAIR-208a"
                        )
                    case nil:
                        break
                    }
                }
            }
            .fileExporter(
                isPresented: $isPairingFileExporterPresented,
                document: pairingExportDocument,
                contentType: PairingExportDocument.contentType,
                defaultFilename: "Seal-Pairing.mobiledevicepairing"
            ) { result in
                pairingExportDocument = nil
                if case .failure(let error) = result,
                   (error as NSError).code != NSUserCancelledError {
                    viewModel.alertFailure = ImportFailure(
                        title: "无法导出配对文件",
                        reason: "文件没有保存成功：\(error.localizedDescription)",
                        recovery: "请更换保存位置后重试",
                        code: "SEAL-PAIR-306"
                    )
                }
            }
            .confirmationDialog(
                "导出设备配对凭据？",
                isPresented: $isPairingExportWarningPresented,
                titleVisibility: .visible
            ) {
                Button("导出配对文件") {
                    preparePairingFileExport()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("配对文件含设备连接密钥，请妥善保存，勿发给他人或上传公共网盘。")
            }
            .alert(item: $viewModel.alertFailure) { failure in
                Alert(
                    title: Text(failure.title),
                    message: Text(failure.userMessage),
                    dismissButton: .default(Text(failure.recovery))
                )
            }
    }

    private func checkAfterNetworkChange() async {
        guard networkRevision > 0 else { return }
        do { try await Task.sleep(for: .milliseconds(400)) }
        catch { return }
        guard !Task.isCancelled, scenePhase == .active,
              let pairing = viewModel.pairingRecord, !canUseCurrentConnection else { return }
        let hasWiFiAndLoopback = wifiAvailable == true && tunnelInterfacePresent == true
        // The shared foreground monitor already checks paired devices.
        guard !pairing.isPaired, pairing.validationStatus == .unverified, hasWiFiAndLoopback else { return }
        await viewModel.automaticallyCheckSavedDeviceConnection()
    }

    private func monitorTunnelInterface() async {
        while !Task.isCancelled {
            readTunnelInterface()
            do { try await Task.sleep(for: .seconds(3), tolerance: .seconds(1)) }
            catch { return }
        }
    }

    private func refreshPairingOnReturn() async {
        guard scenePhase == .active else { return }
        // The root handles newly completed phone pairing across view and scene changes.
        if viewModel.phonePairingState == .waitingForLocalDevVPN { return }
        if presentationPolicy.showsDesktopAssistant,
           await viewModel.importPairingAssistantInboxIfPresent() {
            return
        }
        if viewModel.pairingRecord == nil { await viewModel.refreshStoredPairing() }
        if viewModel.pairingRecord?.isPaired != true {
            await viewModel.automaticallyCheckSavedDeviceConnection()
        }
    }

    private var connectionDiagnostic: some View {
        let presentation = connectionDiagnosticPresentation
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: presentation.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(presentation.color)
                    .frame(width: 28, height: 28)
                    // 诊断运行中：运行箭头轻呼吸，停住即不再是「正在跑」。
                    .symbolEffect(.pulse, isActive: viewModel.diagnosticState == .running)
                VStack(alignment: .leading, spacing: 4) {
                    Text("设备连接诊断")
                        .font(.headline)
                        .singleLine()
                    Text(presentation.detail)
                        .font(.subheadline)
                        .foregroundStyle(Color.sealTextSecondary)
                        .singleLine()
                }
            }
            .accessibilityElement(children: .combine)

            if viewModel.pairingRecord?.isPaired == true, connectionRecovery == nil,
               viewModel.diagnosticState != .running {
                Button(viewModel.isWaitingForManualConnectionCheck ? "正在检查设备连接…" : "检查设备连接") {
                    manualCheckRequest = UUID()
                }
                .sealOutlineAction(cornerRadius: 12)
                .disabled(viewModel.isWaitingForManualConnectionCheck)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .sealContentCard(.standard)
    }

    private var connectionDiagnosticPresentation: (detail: String, icon: String, color: Color) {
        if manualCheckRequest != nil || viewModel.diagnosticState == .running {
            return ("正在检查设备连接…", "arrow.triangle.2.circlepath", .sealAccent)
        }
        switch viewModel.diagnosticState {
        case .ready:
            if canUseCurrentConnection {
                return ("设备连接正常", "checkmark.circle.fill", .sealSuccess)
            }
            return (connectionHintGuidance, "network", .sealAccent)
        case .failed(let failure):
            return (manualCheckFailureHint(failure), "exclamationmark.triangle.fill", .sealDanger)
        case .idle, .running:
            return (connectionHintGuidance, "network", .sealAccent)
        }
    }

    private enum ConnectionRecovery: Equatable {
        case retry, openTunnel, externalVPN, repair
    }

    private var connectionRecovery: ConnectionRecovery? {
        guard viewModel.pairingRecord != nil,
              viewModel.diagnosticState != .running,
              viewModel.phoneTunnelStatus != .checking else { return nil }
        if let status = viewModel.pairingRecord?.validationStatus,
           [.fileUnreadable, .deviceMismatch, .credentialsRejected].contains(status) {
            return .repair
        }
        if shouldSuggestPairingRecovery { return .repair }
        if case .failed(let failure) = viewModel.diagnosticState, failure.action == .repairPairing {
            return .repair
        }
        if canUseCurrentConnection || (canStartCellularWorkflow && !runsConnectionDiagnosticOnAppear) {
            return nil
        }
        if case .failed(let failure) = viewModel.diagnosticState {
            if tunnelInterfacePresent == true && (wifiAvailable == true || canStartCellularWorkflow) { return .retry }
            if !tunnel.isEnabled, SealVPNRoutePolicy.isEnableTunnelPrompt(failure) { return .openTunnel }
            if !SealVPNRoutePolicy.usesBuiltInTunnel,
               failure.action == .openLocalDevVPN || failure.code == "SEAL-INSTALL-701"
                || viewModel.phoneTunnelStatus == .unavailable {
                return .externalVPN
            }
            return .retry
        }
        guard viewModel.phoneTunnelStatus.needsConnectionCheck else { return nil }
        if !SealVPNRoutePolicy.usesBuiltInTunnel, viewModel.phoneTunnelStatus == .unavailable {
            return SealVPNRoutePolicy.promptsToEnableBuiltInVPN ? .openTunnel : .externalVPN
        }
        return .retry
    }

    @ViewBuilder
    private var connectionRecoveryAction: some View {
        switch connectionRecovery {
        case .retry:
            Button(viewModel.isWaitingForManualConnectionCheck ? "正在检查设备连接…" : (runsConnectionDiagnosticOnAppear ? "检查设备连接" : "重试连接")) {
                manualCheckRequest = UUID()
            }
            .sealPrimaryAction(cornerRadius: 12)
            .disabled(viewModel.isWaitingForManualConnectionCheck)
        case .openTunnel:
            Button(SealVPNRoutePolicy.enableTunnelTitle) {
                viewModel.setBuiltInVPNEnabled(true)
            }
            .sealPrimaryAction(cornerRadius: 12)
        case .externalVPN:
            VStack(spacing: 10) {
                Text("连接可用的设备隧道后，切回 Seal 会自动检查。")
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .multilineTextAlignment(.center)
                openExternalVPNButton
            }
        case .repair, nil:
            EmptyView()
        }
    }

    private var openExternalVPNButton: some View {
        Button("打开 LocalDevVPN") {
            openURL(LocalDevVPNLink.enableAndReturn) { opened in
                if !opened { openURL(LocalDevVPNLink.appStore) }
            }
        }
        .sealOutlineAction(cornerRadius: 12)
    }

    private var builtInVPNSetting: some View {
        Toggle(isOn: Binding(get: { tunnel.isEnabled }, set: { viewModel.setBuiltInVPNEnabled($0) })) {
            VStack(alignment: .leading, spacing: 4) {
                Text("内置回环")
                    .font(.body.weight(.medium))
                Text(tunnel.statusText)
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
            }
        }
        .tint(Color.sealAccent)
        .padding(.vertical, 12)
        .onChange(of: tunnel.connectionMessage) { _, message in
            guard let message else { return }
            Task {
                await viewModel.recordNetworkStep("Seal 内置回环 · \(message)",
                    wifi: wifiAvailable, cellular: cellularAvailable)
            }
        }
        .onChange(of: tunnel.status) { _, status in
            if let statusText = Self.builtInTunnelLogStatus(status) {
                Task {
                    await viewModel.recordNetworkStep("Seal 内置回环 · \(statusText)",
                        wifi: wifiAvailable, cellular: cellularAvailable)
                }
            }
            guard status == .connected, tunnel.isEnabled,
                  viewModel.pairingRecord?.validationStatus == .unverified else { return }
            Task {
                await viewModel.automaticallyCheckSavedDeviceConnection(prefersCellularLoopback: prefersCellularLoopback)
            }
        }
    }

    private static func builtInTunnelLogStatus(_ status: NEVPNStatus) -> String? {
        switch status {
        case .connecting: "正在连接"
        case .connected: "已连接"
        case .reasserting: "正在重连"
        case .disconnecting: "正在断开"
        case .disconnected: "已断开"
        case .invalid: "配置不可用"
        @unknown default: nil
        }
    }

    private var presentationPolicy: PhonePairingPresentationPolicy {
        PhonePairingPresentationPolicy(
            majorOSVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        )
    }

    private var pairingContent: some View {
        VStack(spacing: 16) {
            pairingHero
            pairingWorkflow
            if runsConnectionDiagnosticOnAppear { connectionDiagnostic }
            SealAdaptivePair(minimum: 300) {
                connectionDetails
            } secondary: {
                InstallDNSView(networkRevision: networkRevision, tunnelStatus: tunnel.status, viewModel: viewModel) {
                    builtInVPNSetting
                }
            }
            if !showsPairingSetup { pairingManagement }
        }
        .padding(20)
        .sealReadableWidth(SealLayoutMetrics.workspaceWidth)
    }

    private var awaitingFirstVerification: Bool {
        guard viewModel.pairingRecord != nil, viewModel.pairingRecord?.isPaired != true,
              connectionRecovery != .repair else { return false }
        switch viewModel.pairingRecord?.validationStatus {
        case .unverified, .validating: return true
        default: return false
        }
    }

    private var phoneHostIsActive: Bool {
        switch viewModel.phonePairingState {
        case .preparing, .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode: return true
        default: return false
        }
    }

    private var showsPairingSetup: Bool {
        phoneHostIsActive || viewModel.phonePairingState == .savingCredentials || viewModel.isImportingPairingFile
            || viewModel.pairingRecord?.isPaired != true || connectionRecovery == .repair
    }

    @ViewBuilder
    private var pairingWorkflow: some View {
        if showsPairingSetup {
            VStack(alignment: .leading, spacing: 16) {
                Text(presentationPolicy.usesPhonePairing
                     ? "在 iPhone 上配对" : "使用电脑配对")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                pairingProgress
                if presentationPolicy.usesPhonePairing && phoneHostIsActive {
                    phonePairingAction
                } else if viewModel.phonePairingState == .savingCredentials {
                    busyStep("正在保存配对信息…")
                } else if viewModel.isImportingPairingFile {
                    busyStep("正在导入配对文件…")
                } else if awaitingFirstVerification {
                    verifySavedPairing
                } else if presentationPolicy.usesPhonePairing {
                    phoneSetup
                } else {
                    acquisitionGuide
                    pairingFileImportButton(isPrimary: true)
                }
                if shouldSuggestPairingRecovery, !phoneHostIsActive,
                   viewModel.phonePairingState != .savingCredentials, !viewModel.isImportingPairingFile {
                    Button("再检查一次连接") { manualCheckRequest = UUID() }
                        .sealOutlineAction(cornerRadius: 12)
                        .disabled(isCheckingConnection)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .sealContentCard(.standard)
            if presentationPolicy.showsPairingFileImport, awaitingFirstVerification,
               !viewModel.isImportingPairingFile {
                pairingManagement
            }
        } else {
            if connectionRecovery != nil {
                connectionRecoveryAction
            } else if !canUseCurrentConnection, tunnelInterfacePresent == false,
                      wifiAvailable == true || cellularAvailable == true {
                setupTunnelAction
            }
        }
    }

    private var pairingManagement: some View {
        VStack(spacing: 10) {
            if presentationPolicy.usesPhonePairing {
                phoneStartButton("重新配对", isPrimary: false)
            } else {
                pairingFileImportButton(isPrimary: false)
                pairingFileExportButton
            }
        }
    }

    private var pairingHero: some View {
        let usesPhonePairing = presentationPolicy.usesPhonePairing
        let presentation: (title: String, detail: String, icon: String, color: Color)
        if usesPhonePairing {
            let status = phonePresentation
            presentation = (status.title, status.detail, status.icon, status.color)
        } else {
            presentation = (heroTitle, heroSubtitle, heroIcon, heroColor)
        }
        let isWaiting = usesPhonePairing ? isPhonePairingWaiting
            : viewModel.pairingRecord?.validationStatus == .validating
        let compact = !showsPairingSetup && !pairingTypeSize.isAccessibilitySize
        let layout = compact ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 10))
        return layout {
            Group {
                if presentation.icon == "custom.pairingCode" {
                    Image("PairingCodeIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 42, height: 42)
                } else {
                    Image(systemName: presentation.icon)
                        .font(.system(size: compact ? 30 : 42, weight: .medium))
                        // 配对等待态（准备／系统确认／验证中）：图标轻呼吸。
                        .symbolEffect(.pulse, isActive: isWaiting)
                }
            }
            .foregroundStyle(presentation.color)
            VStack(alignment: compact ? .leading : .center, spacing: 6) {
                Text(presentation.title)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(compact ? .leading : .center)
                    .accessibilityAddTraits(.isHeader)
                Text(presentation.detail)
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
                    .multilineTextAlignment(compact ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.trailing, compact ? 40 : 0)
        }
        .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
        .padding(compact ? 18 : 24)
        .sealContentCard(.prominent)
        .overlay(alignment: .topTrailing) {
            if canPresentHint {
                SealConnectionHint(
                    guidance: automaticConnectionHint ?? connectionHintGuidance,
                    warning: connectionWarning ?? missingConnectionHint,
                    entryDeadline: presentedConnectionHint?.deadline,
                    entryMessage: presentedConnectionHint?.message,
                    onDismissEntry: { presentedConnectionHint = nil },
                    automaticallyShowsWarning: false
                )
                .padding(.top, 4)
                .padding(.trailing, 14)
            }
        }
    }

    private var pairingProgress: some View {
        let usesPhonePairing = presentationPolicy.usesPhonePairing
        let current: Int
        if usesPhonePairing && phoneHostIsActive {
            switch viewModel.phonePairingState {
            case .waitingForSystemConfirmation, .showingCode: current = 1
            default: current = 0
            }
        } else if awaitingFirstVerification {
            current = 2
        } else if viewModel.phonePairingState == .savingCredentials || viewModel.isImportingPairingFile {
            current = 1
        } else {
            current = 0
        }
        return HStack(spacing: 8) {
            pairingStep(usesPhonePairing ? "准备" : "电脑导出", index: 0, current: current)
            pairingStep(usesPhonePairing ? "系统确认" : "导入文件", index: 1, current: current)
            pairingStep("验证连接", index: 2, current: current)
        }
        .accessibilityElement(children: .contain)
    }

    private func pairingStep(_ title: String, index: Int, current: Int) -> some View {
        VStack(spacing: 8) {
            Capsule()
                .fill(index < current ? Color.sealSuccess : index == current ? Color.sealAccent : Color.sealHairline)
                .frame(height: 4)
                .accessibilityHidden(true)
            Text("\(index + 1). \(title)")
                .font(.caption.weight(index == current ? .semibold : .regular))
                .foregroundStyle(index <= current ? Color.primary : Color.sealTextSecondary)
                .multilineTextAlignment(.center)
                .accessibilityValue(index == current ? "当前步骤" : (index < current ? "已完成" : "待完成"))
        }
        .frame(maxWidth: .infinity)
    }

    private func phoneDetailRow(_ title: String, _ value: String, isIdentifier: Bool = false, verified: Bool = false) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .sealBackgroundPrivacy(isIdentifier)
                .foregroundStyle(verified ? Color.sealSuccess : Color.sealTextSecondary)
                .monospaced(isIdentifier)
                .multilineTextAlignment(.trailing)
                .singleLine()
                .truncationMode(.middle)
        }
        .font(.subheadline)
        .frame(minHeight: 50)
    }

    private func pairingCode(_ code: String) -> some View {
        VStack(spacing: 8) {
            Text("配对码")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.sealTextSecondary)
            Text(code)
                .font(.largeTitle.weight(.semibold))
                .monospacedDigit()
                .accessibilityLabel("配对码 \(code.map(String.init).joined(separator: " "))")
            Text("在系统配对窗口按提示输入此配对码，然后返回 Seal。")
                .font(.footnote)
                .foregroundStyle(Color.sealTextSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var phonePairingAction: some View {
        switch viewModel.phonePairingState {
        case .waitingForSystemConfirmation, .showingCode:
            Text(PairingActivityAttributes.developerModePairingInstruction)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if case let .showingCode(code) = viewModel.phonePairingState {
                pairingCode(code)
            } else {
                Text("切换到系统设置完成确认。配对码出现后可在这里查看。")
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
            }
            cancelPhonePairingButton
        case .requestingLocalNetwork:
            busyStep("请在系统弹窗中允许 Seal 访问本地网络。")
            cancelPhonePairingButton
        case .preparing:
            busyStep("正在开启配对，请稍候。")
            cancelPhonePairingButton
        default:
            EmptyView()
        }
    }

    private var phoneSetup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SealPairingGuide.connectionRequirements)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if tunnelInterfacePresent == false, !isCheckingPairingConditions {
                setupTunnelAction
            }
            if case .failed(let failure) = viewModel.phonePairingState, failure.code == "SEAL-PAIR-217",
               let appSettings = URL(string: UIApplication.openSettingsURLString) {
                Button("打开 Seal 的系统设置") { openURL(appSettings) }
                    .sealOutlineAction(cornerRadius: 12)
            }
            phoneStartButton(
                viewModel.pairingRecord == nil && viewModel.phonePairingState == .idle ? "开始设备配对" : "重新配对",
                isPrimary: true
            )
        }
    }

    @ViewBuilder
    private func phoneStartButton(_ title: String, isPrimary: Bool) -> some View {
        let button = Button(isCheckingPairingConditions ? "正在检查配对条件…" : title) {
            Task { await startPhonePairingAfterCheckingConditions() }
        }
        .disabled(isCheckingPairingConditions || manualCheckRequest != nil || viewModel.isWaitingForManualConnectionCheck)
        if isPrimary {
            button.sealPrimaryAction(cornerRadius: 12)
                .sealFirstRunHighlight(firstRunFocus?.step == .pairing, step: .pairing)
        } else {
            button.sealOutlineAction(cornerRadius: 12)
        }
    }

    @ViewBuilder
    private var verifySavedPairing: some View {
        Text("验证通过后，设备连接可用于安装和续签。")
            .font(.subheadline)
            .foregroundStyle(Color.sealTextSecondary)
        if isCheckingConnection {
            busyStep("正在检查设备连接…")
        } else if let hint = SettingsViewModel.missingFirstPairingConditions(
            wifi: wifiAvailable, loopback: tunnelInterfacePresent
        ) {
            Text(hint)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if tunnelInterfacePresent == false { setupTunnelAction }
        } else if wifiAvailable == true && tunnelInterfacePresent == true {
            Button("检查设备连接") { manualCheckRequest = UUID() }
                .sealPrimaryAction(cornerRadius: 12)
                .sealFirstRunHighlight(firstRunFocus?.step == .pairing, step: .pairing)
        } else {
            busyStep("正在读取 Wi‑Fi 和回环状态…")
        }
    }

    private var isCheckingConnection: Bool {
        manualCheckRequest != nil || viewModel.isWaitingForManualConnectionCheck
            || viewModel.diagnosticState == .running || viewModel.phoneTunnelStatus == .checking
            || viewModel.pairingRecord?.validationStatus == .validating
    }

    @ViewBuilder
    private var setupTunnelAction: some View {
        if SealVPNRoutePolicy.promptsToEnableBuiltInVPN && !tunnel.isEnabled {
            Button(SealVPNRoutePolicy.enableTunnelTitle) { viewModel.setBuiltInVPNEnabled(true) }
                .sealOutlineAction(cornerRadius: 12)
        } else if !SealVPNRoutePolicy.usesBuiltInTunnel {
            openExternalVPNButton
        } else {
            Text("内置回环：\(tunnel.statusText)")
                .font(.footnote)
                .foregroundStyle(Color.sealTextSecondary)
        }
    }

    private func busyStep(_ title: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var cancelPhonePairingButton: some View {
        Button(viewModel.isCancellingPhonePairing ? "正在取消…" : "取消配对") {
            viewModel.cancelPhonePairing()
        }
        .sealOutlineAction(cornerRadius: 12)
        .disabled(viewModel.isCancellingPhonePairing)
    }

    private func startPhonePairingAfterCheckingConditions() async {
        guard !isCheckingPairingConditions else { return }
        isCheckingPairingConditions = true
        defer { isCheckingPairingConditions = false }
        let hasWiFi = await DeviceTunnelLink.hasUsableWiFi()
        let hasLoopback = DeviceTunnelLink.isInterfacePresent
        guard !Task.isCancelled else { return }
        if let hint = SettingsViewModel.missingFirstPairingConditions(wifi: hasWiFi, loopback: hasLoopback) {
            await viewModel.recordNetworkStep("暂不能开始配对，\(hint)",
                wifi: hasWiFi, cellular: cellularAvailable)
            showPairingConditionHint(hint)
            return
        }
        await viewModel.startPhonePairing(onMissingConnection: showPairingConditionHint)
    }

    private func showPairingConditionHint(_ message: String) {
        presentConnectionHint(message)
        lastAutomaticConnectionHint = message
    }

    private var phonePresentation: (title: String, detail: String, icon: String, color: Color) {
        let isSaving = viewModel.phonePairingState == .savingCredentials
        if !phoneHostIsActive, !isSaving, connectionRecovery == .repair {
            let detail = connectionWarning ?? "请重新配对这台 iPhone"
            if shouldSuggestPairingRecovery {
                return ("设备连接未就绪", detail, "exclamationmark.triangle.fill", .sealWarning)
            }
            return ("需要重新配对", detail, "exclamationmark.triangle.fill", .sealDanger)
        }
        if hasStablePairing {
            return ("已配对", connectionHintGuidance,
                    canUseCurrentConnection ? "checkmark.circle.fill" : "network",
                    canUseCurrentConnection ? .sealSuccess : .sealAccent)
        }
        if awaitingFirstVerification && !phoneHostIsActive && !isSaving {
            return ("配对信息已保存", "等待验证这台设备的连接。", "clock.badge.checkmark", .sealAccent)
        }
        switch viewModel.phonePairingState {
        case .idle:
            return ("准备配对", "在这台 iPhone 上完成系统确认。", "iphone.and.arrow.forward", .sealAccent)
        case .preparing:
            return ("正在准备配对", "请稍候", "iphone.and.arrow.forward", .sealAccent)
        case .requestingLocalNetwork:
            return ("等待本地网络权限", "配对需要访问本地网络。", "network", .sealAccent)
        case .waitingForSystemConfirmation:
            return ("等待系统确认", "按下方路径在系统设置中继续。", "gearshape.2", .sealAccent)
        case .showingCode:
            return ("确认配对码", "在系统设置完成确认后返回 Seal。", "custom.pairingCode", .sealAccent)
        case .savingCredentials:
            return ("系统确认已完成", "Seal 正在保存配对信息。", "arrow.triangle.2.circlepath", .sealAccent)
        case .waitingForLocalDevVPN:
            return ("配对信息已保存", "等待验证这台设备的连接。", "clock.badge.checkmark", .sealAccent)
        case .completed:
            return ("配对完成", connectionHintGuidance, "checkmark.circle.fill", .sealSuccess)
        case .failed(let failure):
            if connectionRecovery == .externalVPN || connectionRecovery == .retry || connectionRecovery == .openTunnel {
                return ("设备连接未就绪", failure.userReason, "network", .sealWarning)
            }
            return ("需要重新配对", failure.userReason, "exclamationmark.triangle.fill", .sealDanger)
        }
    }

    private var phonePairingStatusText: String {
        switch viewModel.pairingRecord?.validationStatus {
        case .verified: return "已配对"
        case .unverified, .validating: return "配对信息已保存"
        case .credentialsRejected, .deviceMismatch, .fileUnreadable: return "需重新配对"
        case nil:
            return isPhonePairingWaiting ? "配对中" : "待配对"
        }
    }

    /// 手机配对是否处于等待态（配对码确认／验证／等隧道期间图标呼吸）。
    private var isPhonePairingWaiting: Bool {
        guard hasStablePairing == false else { return false }
        switch viewModel.phonePairingState {
        case .preparing, .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode,
             .savingCredentials, .waitingForLocalDevVPN:
            return true
        case .idle, .completed, .failed:
            return false
        }
    }

    /// 正在重新配对时显示配对流程；其余状态保留已配对横幅。
    private var hasStablePairing: Bool {
        guard viewModel.pairingRecord?.isPaired == true else { return false }
        switch viewModel.phonePairingState {
        case .preparing, .requestingLocalNetwork, .waitingForSystemConfirmation, .showingCode, .savingCredentials:
            return false
        case .idle, .waitingForLocalDevVPN, .completed, .failed:
            return true
        }
    }

    private var connectionDetails: some View {
        VStack(spacing: 0) {
            if showsPairingSetup {
                phoneDetailRow("设备配对", phonePairingStatusText, verified: viewModel.pairingRecord?.isPaired == true)
                Divider()
            }
            phoneDetailRow("回环隧道", tunnelStatusText, verified: tunnelInterfacePresent == true || hasVerifiedLoopback)
            Divider()
            phoneDetailRow("Wi‑Fi", accessNetworkStatusText(wifiAvailable), verified: wifiAvailable == true)
            Divider()
            phoneDetailRow("蜂窝数据", accessNetworkStatusText(cellularAvailable), verified: cellularAvailable == true)
            Divider()
            let identifier = viewModel.pairingRecord?.effectiveDeviceIdentifier ?? ""
            phoneDetailRow("UDID", identifier.isEmpty ? "—" : identifier, isIdentifier: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .sealContentCard(.standard)
    }

    private var tunnelInterfacePresent: Bool? {
        if tunnel.status == .connected { return true }
        return observedTunnelInterface
    }

    private var isTunnelVerified: Bool {
        tunnelInterfacePresent == true && verifiedConnection?.usesTunnel == true
    }

    private var hasVerifiedLoopback: Bool {
        isTunnelVerified || verifiedConnection?.usesLocalLoopback == true
    }

    private var isWiFiVerified: Bool {
        wifiAvailable == true && (tunnelInterfacePresent == true || verifiedConnection?.usesLocalLoopback == true)
            && verifiedConnection?.usedCellularRoute == false
    }

    private var isCellularVerified: Bool {
        wifiAvailable == false && cellularAvailable == true
            && verifiedConnection?.usedCellularRoute == true && hasVerifiedLoopback
    }

    private var canUseCurrentConnection: Bool {
        isWiFiVerified || isCellularVerified
    }

    private var prefersCellularLoopback: Bool {
        wifiAvailable == false && cellularAvailable == true
    }

    private var canStartCellularWorkflow: Bool {
        // The workflow verifies the device after temporarily pausing cellular data.
        // A probe on the online route cannot decide whether that later step works.
        hasStablePairing && prefersCellularLoopback && (tunnelInterfacePresent == true || hasVerifiedLoopback)
    }

    private var shouldSuggestPairingRecovery: Bool {
        let isCheckingImportedFile = presentationPolicy.showsDesktopAssistant
            && viewModel.pairingRecord?.validationStatus == .unverified
        return (hasStablePairing || isCheckingImportedFile) && !canUseCurrentConnection
            && wifiAvailable == true && tunnelInterfacePresent == true && viewModel.suggestsPairingRecovery
    }

    private func networkStatusText(_ available: Bool?) -> String {
        guard let available else { return "检查中" }
        return available ? "已连接" : "未连接"
    }

    private func accessNetworkStatusText(_ available: Bool?) -> String {
        guard let available else { return "检查中" }
        return available ? "可用" : "暂未检测到可用路径"
    }

    private var tunnelStatusText: String {
        if verifiedConnection?.usesLocalLoopback == true, tunnelInterfacePresent != true {
            return "已连接"
        }
        return networkStatusText(tunnelInterfacePresent)
    }

    private var connectionHintGuidance: String {
        connectionResultHint ?? "等待验证设备连接"
    }

    private var connectionResultHint: String? {
        if let warning = connectionWarning { return warning }
        guard let wifi = wifiAvailable, let loopback = tunnelInterfacePresent else { return nil }
        if viewModel.pairingRecord?.isPaired != true {
            if let hint = SettingsViewModel.missingFirstPairingConditions(
                wifi: wifi, loopback: loopback
            ) {
                return hint
            }
            if viewModel.pairingRecord != nil {
                if presentationPolicy.showsDesktopAssistant,
                   case let .failed(failure) = viewModel.diagnosticState {
                    return manualCheckFailureHint(failure)
                }
                return "配对信息已保存，正在检查设备连接"
            }
            return presentationPolicy.usesPhonePairing
                ? "请点「开始设备配对」"
                : "请用电脑上的 iLoader 导出配对文件，再回到这里导入"
        }
        if let missingConnectionHint { return missingConnectionHint }
        if isWiFiVerified { return "可启动 Wi‑Fi 签名与续签" }
        if case let .failed(failure) = viewModel.diagnosticState,
           (wifi && loopback) || (runsConnectionDiagnosticOnAppear && canStartCellularWorkflow && !isCellularVerified) {
            return manualCheckFailureHint(failure)
        }
        if canStartCellularWorkflow { return "可启动蜂窝签名与续签" }
        if wifi && loopback {
            return "正在检查设备连接…"
        }
        return nil
    }

    private var missingConnectionHint: String? {
        guard viewModel.pairingRecord?.isPaired == true,
              let wifi = wifiAvailable, let loopback = tunnelInterfacePresent else { return nil }
        if wifi {
            return loopback || hasVerifiedLoopback
                ? nil : "Wi‑Fi 已连接，请开启回环工具"
        }
        guard let cellular = cellularAvailable else { return nil }
        if cellular {
            return loopback || hasVerifiedLoopback ? nil : "蜂窝已连接，请开启回环工具"
        }
        guard !isSuppressingOfflineHint else { return nil }
        return loopback
            ? "请连接 Wi‑Fi 或开启蜂窝数据"
            : "请连接 Wi‑Fi 或开启蜂窝数据，再开启回环工具"
    }

    private var automaticConnectionHint: String? {
        guard canPresentHint, viewModel.alertFailure == nil,
              manualCheckRequest == nil, !isCheckingPairingConditions, !viewModel.isWaitingForManualConnectionCheck,
              !isFileImporterPresented, !viewModel.isImportingPairingFile, !isPairingExportWarningPresented,
              !isPairingFileExporterPresented else { return nil }
        if isPhonePairingWaiting {
            switch viewModel.phonePairingState {
            case .waitingForSystemConfirmation, .showingCode, .preparing, .requestingLocalNetwork, .savingCredentials:
                return nil
            default: break
            }
        }
        return connectionWarning ?? missingConnectionHint
    }

    private func monitorOfflineHintSuppression() async {
        guard scenePhase == .active, wifiAvailable == false, cellularAvailable == false else {
            isSuppressingOfflineHint = false
            return
        }
        while !Task.isCancelled {
            let switching = await SealAppEnvironment.container?.appsViewModel.isTemporarilySwitchingCellularForDeviceWork() == true
            guard !Task.isCancelled else { return }
            isSuppressingOfflineHint = switching
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
        }
    }

    private func presentAutomaticConnectionHint() async {
        guard let message = automaticConnectionHint, message != lastAutomaticConnectionHint,
              presentedConnectionHint == nil else { return }
        do { try await Task.sleep(for: .milliseconds(550)) }
        catch { return }
        if wifiAvailable == false, cellularAvailable == false,
           await SealAppEnvironment.container?.appsViewModel.isTemporarilySwitchingCellularForDeviceWork() == true { return }
        guard !Task.isCancelled, automaticConnectionHint == message,
              message != lastAutomaticConnectionHint, presentedConnectionHint == nil else { return }
        lastAutomaticConnectionHint = message
        presentConnectionHint(message)
    }

    private func presentConnectionHint(_ message: String) {
        guard canPresentHint else { return }
        presentedConnectionHint = (message, .now.advanced(by: SealConnectionHint.displayDuration))
    }

    private var connectionWarning: String? {
        let pairingInstruction = presentationPolicy.usesPhonePairing
            ? "请重新配对这台 iPhone" : "请重新导入这台 iPhone 的配对文件"
        if shouldSuggestPairingRecovery { return pairingInstruction }
        switch viewModel.pairingRecord?.validationStatus {
        case .credentialsRejected, .fileUnreadable, .deviceMismatch:
            return pairingInstruction
        default:
            if case let .failed(failure) = viewModel.diagnosticState, failure.action == .repairPairing {
                return pairingInstruction
            }
            return nil
        }
    }

    private func manualCheckFailureHint(_ failure: ImportFailure) -> String {
        if let connectionWarning { return connectionWarning }
        if let missingConnectionHint { return missingConnectionHint }
        if tunnelInterfacePresent == true, presentationPolicy.showsDesktopAssistant,
           DeviceChannelTransientPolicy.isTransientChannelFailure(failure) {
            return "请解锁 iPhone，重连回环工具并检查隧道 IP 后重试"
        }
        if tunnelInterfacePresent == true, failure.condition == .tunnelUnavailable {
            return "回环已连接，请解锁 iPhone 后重试"
        }
        return failure.userReason
    }

    private func readTunnelInterface() {
        let present = DeviceTunnelLink.isInterfacePresent
        if present != observedTunnelInterface { observedTunnelInterface = present }
    }

    private func observeNetworkAvailability() async {
        wifiAvailable = nil
        cellularAvailable = nil
        var unrestricted: DeviceTunnelLink.PathUpdate?
        var wifi: Bool?
        var cellular: Bool?
        for await update in DeviceTunnelLink.pathUpdates(for: [.wifi, .cellular]) {
            guard !Task.isCancelled else { break }
            switch update.constrainedTo {
            case nil:
                unrestricted = update
            case .wifi:
                wifi = update.supports(.wifi)
            case .cellular:
                cellular = update.supports(.cellular)
            default: continue
            }
            let nextWiFi = DeviceNetworkPathPolicy.availability(
                unrestricted: unrestricted?.supports(.wifi), constrained: wifi
            )
            let nextCellular = DeviceNetworkPathPolicy.availability(
                unrestricted: unrestricted?.supports(.cellular), constrained: cellular
            )
            let changed = wifiAvailable != nextWiFi || cellularAvailable != nextCellular
            wifiAvailable = nextWiFi
            cellularAvailable = nextCellular
            readTunnelInterface()
            if changed {
                networkRevision += 1
                await viewModel.recordNetworkStep("设备页已读取 Wi‑Fi 与蜂窝路径状态",
                    wifi: wifiAvailable, cellular: cellularAvailable)
            }
        }
    }

    private var acquisitionGuide: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(SealPairingGuide.computerSteps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). \(step)")
                    .font(.subheadline)
                    .foregroundStyle(Color.sealTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Seal 仅支持 iOS 17.4 及以上。")
                .font(.caption)
                .foregroundStyle(Color.sealTextSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func pairingFileImportButton(isPrimary: Bool) -> some View {
        let title = viewModel.pairingRecord == nil ? "导入配对文件" : "重新导入配对文件"
        let button = Button {
            isFileImporterPresented = true
        } label: {
            Label(title, systemImage: "square.and.arrow.down")
        }
        .disabled(viewModel.isImportingPairingFile || isCheckingConnection)
        if isPrimary {
            button.sealPrimaryAction(cornerRadius: 12)
                .sealFirstRunHighlight(firstRunFocus?.step == .pairing, step: .pairing)
        } else {
            button.sealOutlineAction(cornerRadius: 12)
        }
    }

    private var pairingFileExportButton: some View {
        Button {
            isPairingExportWarningPresented = true
        } label: {
            Label("导出配对文件", systemImage: "square.and.arrow.up")
        }
        .sealOutlineAction(cornerRadius: 12)
    }

    private func preparePairingFileExport() {
        Task {
            guard let data = await viewModel.pairingFileDataForExport() else { return }
            pairingExportDocument = PairingExportDocument(data: data)
            isPairingFileExporterPresented = true
        }
    }

    private var heroIcon: String {
        if shouldSuggestPairingRecovery { return "exclamationmark.triangle.fill" }
        guard let status = viewModel.pairingRecord?.validationStatus else {
            return "iphone.badge.exclamationmark"
        }
        switch status {
        case .verified:
            return canUseCurrentConnection ? "checkmark.circle.fill" : "network"
        case .validating: return "arrow.triangle.2.circlepath"
        case .unverified: return "clock.badge.checkmark"
        case .deviceMismatch, .fileUnreadable, .credentialsRejected: return "exclamationmark.triangle.fill"
        }
    }

    private var heroColor: Color {
        if shouldSuggestPairingRecovery { return .sealWarning }
        guard let status = viewModel.pairingRecord?.validationStatus else { return .sealWarning }
        switch status {
        case .verified:
            return canUseCurrentConnection ? .sealSuccess : .sealAccent
        case .validating: return .sealAccent
        case .unverified: return .sealWarning
        case .deviceMismatch, .fileUnreadable, .credentialsRejected: return .sealDanger
        }
    }

    private var heroTitle: String {
        if viewModel.isImportingPairingFile { return "正在导入" }
        if shouldSuggestPairingRecovery { return "设备连接未就绪" }
        return phonePairingStatusText
    }

    private var heroSubtitle: String {
        if viewModel.isImportingPairingFile { return "Seal 正在读取配对文件。" }
        if viewModel.pairingRecord == nil { return "准备一份这台 iPhone 的配对文件。" }
        if awaitingFirstVerification { return "等待验证这台设备的连接。" }
        return connectionHintGuidance
    }

}

private struct PairingExportDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "mobiledevicepairing") ?? .propertyList
    static var readableContentTypes: [UTType] { [contentType, .propertyList] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// System DNS is independent of the packet tunnel. Users enable it in Settings.
private struct InstallDNSView<TunnelRow: View>: View {
    let networkRevision: Int
    let tunnelStatus: NEVPNStatus
    let viewModel: SettingsViewModel
    let tunnelRow: () -> TunnelRow

    private enum Status: String {
        case checking = "检测中"
        case missing = "未配置"
        case pending = "等待启用"
        case enabled = "已启用"
        case unavailable = "无法读取"
    }

    private enum Prompt: String, Identifiable {
        case guide = "启用安装 DNS"
        case remove = "移除安装 DNS？"
        case added = "已启用安装 DNS"
        case removed = "已移除安装 DNS"
        case addFailed = "无法添加 DNS 配置"
        case removeFailed = "无法移除 DNS 配置"
        case repair = "安装域名检测"

        var id: String { rawValue }
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var status = Status.checking
    @State private var resolution: SealInstallDNSResolution?
    @State private var prompt: Prompt?
    @State private var saving = false
    @State private var revision = 0

    private var needsAttention: Bool {
        status == .enabled && resolution != nil && resolution != .loopback
    }

    private var statusText: String {
        if status == .enabled { return status.rawValue }
        if resolution == .loopback { return "安装域名指向本机" }
        return status.rawValue
    }

    private var profile: URL? {
        Bundle.main.url(forResource: "SealCellularInstallDNS", withExtension: "mobileconfig")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("网络设置")
                .font(.subheadline)
                .foregroundStyle(Color.sealTextSecondary)
                .padding(.horizontal, 16)
            VStack(spacing: 0) {
                if SealVPNRoutePolicy.supportsBuiltInTunnel {
                    tunnelRow()
                    Divider()
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("安装 DNS").font(.body.weight(.medium))
                        Text(statusText).font(.footnote).foregroundStyle(Color.sealTextSecondary)
                    }
                    Spacer(minLength: 0)
                    action
                        .font(.body)
                        .tint(Color.sealAccent)
                        .disabled(saving)
                }
                .padding(.vertical, 12)
            }
            .padding(.horizontal, 16)
            .sealContentCard(.standard)
            if needsAttention, let resolution {
                Button { prompt = .repair } label: {
                    Text("\(resolution.summary)，查看建议")
                        .font(.footnote)
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 16)
                }
            } else if resolution != .loopback && (status == .missing || status == .pending || status == .unavailable) {
                Text("使用证书签名后，若未弹出安装提示，可尝试配置 DNS。")
                    .font(.footnote)
                    .foregroundStyle(Color.sealTextSecondary)
                    .padding(.horizontal, 16)
            }
        }
        .onChange(of: networkRevision) { revision += 1 }
        .onChange(of: tunnelStatus) { revision += 1 }
        .task(id: scenePhase == .active && !saving ? revision : nil) {
            guard scenePhase == .active, !saving else { return }
            await refresh()
        }
        .alert(prompt?.rawValue ?? "", isPresented: Binding(
            get: { prompt != nil }, set: { if !$0 { prompt = nil } }
        ), presenting: prompt) { item in
            if item == .remove {
                Button("移除", role: .destructive) { changeConfiguration(remove: true) }
                Button("取消", role: .cancel) {}
            } else if item == .repair {
                Button("重新检测") { revision += 1 }
                Button("取消", role: .cancel) {}
            } else {
                Button("知道了", role: .cancel) {}
            }
        } message: { item in
            switch item {
            case .guide:
                Text("前往「设置 → 通用 → VPN 与设备管理 → DNS」，选择「Seal 安装 DNS」，然后返回 Seal。")
            case .remove:
                Text("仅移除 Seal 添加的 DNS 配置。手动安装的描述文件需在系统设置中移除。")
            case .added:
                Text("仅对 Seal 安装域名使用 Google 加密 DNS。")
            case .removed:
                Text("Seal 添加的配置已移除。")
            case .addFailed:
                Text("请检查系统授权，或通过「配置 → 手动配置」导出描述文件。")
            case .removeFailed:
                Text("请在系统设置中检查 DNS 配置，然后重试。")
            case .repair:
                Text(resolution?.guidance ?? "正在检测安装域名。")
            }
        }
    }

    @ViewBuilder private var action: some View {
        switch status {
        case .checking:
            EmptyView()
        case .missing, .unavailable:
            Menu {
                if status == .missing {
                    Button("添加安装 DNS") { changeConfiguration(remove: false) }
                }
                Button("重新检测") { revision += 1 }
                manualConfiguration
            } label: { actionLabel("配置") }
        case .pending:
            Menu {
                Button("查看启用指引") { prompt = .guide }
                removeButton
            } label: { actionLabel("去启用") }
        case .enabled:
            Menu {
                if needsAttention {
                    Button("查看修复方法") { prompt = .repair }
                }
                Button("重新检测") { revision += 1 }
                manualConfiguration
                removeButton
            } label: { actionLabel("管理") }
        }
    }

    private func actionLabel(_ title: String) -> some View {
        Text(title).frame(minWidth: 44, minHeight: 44, alignment: .trailing).contentShape(Rectangle())
    }

    @ViewBuilder private var manualConfiguration: some View {
        if let profile { ShareLink("手动配置", item: profile) }
    }

    private var removeButton: some View {
        Button("移除配置", role: .destructive) { prompt = .remove }
    }

    private func refresh() async {
        // Coalesce the Wi-Fi and cellular callbacks during a network handoff.
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        let manager = NEDNSSettingsManager.shared()
        let configuration: Status
        var readError = ""
        do {
            try await manager.loadFromPreferences()
            configuration = manager.dnsSettings == nil ? .missing : (manager.isEnabled ? .enabled : .pending)
        } catch {
            configuration = .unavailable
            readError = "，读取错误码 \((error as NSError).code)"
        }
        guard !Task.isCancelled, !saving else { return }
        status = configuration
        resolution = nil
        // A manually installed profile or VPN may also resolve the host correctly.
        let result: SealInstallDNSResolution
        do {
            result = try await HardTimeout.run(seconds: 6) {
                let host = SealLocalOTAInstaller.installHostname
                let initial = SealInstallDNSResolution.lookup(host)
                guard initial != .loopback else { return initial }
                try await Task.sleep(for: .milliseconds(800))
                try Task.checkCancellation()
                return SealInstallDNSResolution.lookup(host)
            }
        } catch {
            result = .timeout
        }
        guard !Task.isCancelled, !saving else { return }
        resolution = result
        await viewModel.recordInstallDNS("应用配置 \(configuration.rawValue)\(readError) · \(result.diagnostic)")
    }

    private func changeConfiguration(remove: Bool) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false; revision += 1 }
            let manager = NEDNSSettingsManager.shared()
            do {
                try await manager.loadFromPreferences()
                if remove {
                    if manager.dnsSettings != nil { try await manager.removeFromPreferences() }
                    prompt = .removed
                } else {
                    if manager.dnsSettings == nil {
                        let dns = NEDNSOverHTTPSSettings(servers: ["8.8.8.8", "8.8.4.4", "2001:4860:4860::8888", "2001:4860:4860::8844"])
                        dns.serverURL = URL(string: "https://dns.google/dns-query")
                        dns.matchDomains = [SealLocalOTAInstaller.installHostname]
                        dns.matchDomainsNoSearch = true
                        manager.dnsSettings = dns
                        manager.localizedDescription = "Seal 安装 DNS"
                        manager.onDemandRules = nil
                        try await manager.saveToPreferences()
                    }
                    try await manager.loadFromPreferences()
                    prompt = manager.isEnabled ? .added : .guide
                }
            } catch {
                prompt = remove ? .removeFailed : .addFailed
                let operation = remove ? "移除" : "添加"
                await viewModel.recordInstallDNS("\(operation)失败，错误码 \((error as NSError).code)")
            }
        }
    }
}
