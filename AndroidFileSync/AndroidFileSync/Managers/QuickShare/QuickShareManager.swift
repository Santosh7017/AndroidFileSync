import Foundation
import SwiftUI
import AppKit
import Network
internal import Combine
import UniformTypeIdentifiers
import QuickShareCore

/// App-layer MainActor orchestrator bridging `QuickShareCore` to SwiftUI views, notifications, and app lifecycle.
@MainActor
final class QuickShareManager: ObservableObject {
    @Published var settings: QuickShareSettings
    @Published private(set) var advertiserState: QuickShareAdvertiserState = .disabled
    @Published private(set) var isScanning = false
    @Published private(set) var scannerError: String?
    @Published private(set) var discoveredPeers: [QuickSharePeer] = []
    @Published private(set) var qrState: QuickShareQRState = .inactive

    @Published private(set) var stagedFiles: [QuickShareStagedFile] = []
    @Published var stagingErrorMessage: String?
    @Published private(set) var pendingConsentQueue: [QuickShareConsentRequest] = []
    @Published private(set) var transferItems: [QuickShareTransferItem] = []
    @Published var errorAlertMessage: String?

    var activeConsentRequest: QuickShareConsentRequest? {
        pendingConsentQueue.first
    }

    var activeTransfersCount: Int {
        transferItems.filter { !$0.isComplete }.count
    }

    var stagedTotalBytes: Int64 {
        stagedFiles.reduce(Int64(0)) { $0 + $1.size }
    }

    var isReceivingActive: Bool {
        if case .advertising = advertiserState { return true }
        return false
    }

    private let diagnostics = QuickShareDiagnostics(isEnabled: { DiagnosticsControl.isEnabled })
    private let notificationCoordinator: QuickShareNotificationCoordinator
    private var service: QuickShareService?
    private var hasStarted = false
    private var isShuttingDown = false
    private var scanningUsersCount = 0
    private var diagnosticsSubscription: AnyCancellable?

    // Sleep/network recovery monitoring
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var lastPrimaryInterfaceName: String?
    private var lastNetworkPathDescription = "not yet observed"

    // Throttling & speed calculation per session
    private struct SpeedSample {
        var lastBytes: Int64 = 0
        var lastTimestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var smoothedBytesPerSecond: Double = 0
        var lastPublishedTime: CFAbsoluteTime = 0
    }
    private var speedSamples: [UUID: SpeedSample] = [:]

    init(settings: QuickShareSettings? = nil) {
        self.settings = settings ?? QuickShareSettings()
        self.notificationCoordinator = QuickShareNotificationCoordinator(diagnostics: diagnostics)
        self.notificationCoordinator.onConsentAction = { [weak self] sessionID, token, accepted in
            self?.respondToConsent(sessionID: sessionID, token: token, accepted: accepted)
        }
        diagnosticsSubscription = DiagnosticsControl.shared.$isEnabled
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                Task { @MainActor [weak self] in
                    self?.diagnostics.resetPrivacySession()
                    if enabled { self?.logDiagnosticSnapshot() }
                }
            }
    }

    private func log(_ message: @autoclosure () -> String, level: LogLevel = .info) {
        diagnostics.log(message(), to: { AppLogger.log("📡 [QuickShare] \($0)", level: level) })
    }

    private func logDiagnosticSnapshot() {
        guard AppLogger.isEnabled else { return }
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let declaredServices = bundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        AppLogger.log("📡 [QuickShare] Diagnostics snapshot app=\(version) build=\(build) macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) bundle=\(bundle.bundleIdentifier ?? "unknown") Bonjour services=\(declaredServices)")
        AppLogger.log("📡 [QuickShare] \(AppCodeSigning.diagnosticDescription)")
        log("receiveEnabled=\(settings.isReceiveEnabled) receiverActive=\(isReceivingActive) scanning=\(isScanning) scannerErrorPresent=\(scannerError != nil) receivers=\(discoveredPeers.count) path=\(lastNetworkPathDescription)")
        service?.logDiagnosticSnapshot()
    }

    func startIfNeeded() {
        guard !hasStarted, !isShuttingDown else { return }
        hasStarted = true

        let bundle = Bundle.main
        let declaredServices = bundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        log("service starting Bonjour services=\(declaredServices)")

        let initialName = settings.effectiveDeviceName
        let coreService = QuickShareService(
            displayName: initialName,
            configuration: .default,
            diagnostics: diagnostics,
            destinationDirectoryProvider: {
                let customPath = UserDefaults.standard.string(forKey: "quickShareSaveDirectoryPath") ?? ""
                return try Self.validateSaveDirectory(customPath: customPath)
            },
            onEvent: { [weak self] event in
                // Write diagnostics at their source. UI scheduling and shutdown
                // must not discard transfer lifecycle records before persistence.
                if case .diagnosticLog(let message) = event {
                    AppLogger.log("📡 [QuickShare] \(message)")
                    return
                }
                Task { @MainActor [weak self] in
                    self?.handleCoreEvent(event)
                }
            }
        )
        self.service = coreService

        notificationCoordinator.configureIfNeeded(requestAuthorization: false)

        Task.detached(priority: .utility) { [coreService] in
            let cleaned = coreService.cleanupStaleTemporaryFiles()
            if cleaned > 0 {
                await MainActor.run {
                    AppLogger.log("🧹 [QuickShare] Cleaned \(cleaned) stale temporary Quick Share file(s) from previous launch.")
                }
            }
        }

        if settings.isReceiveEnabled {
            coreService.setReceiveEnabled(true, displayName: initialName)
        }

        installSystemLifecycleMonitors()
        logDiagnosticSnapshot()
    }

    func setReceiveEnabled(_ enabled: Bool) {
        AppLogger.log("📡 [QuickShare] Receive Files changed enabled=\(enabled)")
        settings.isReceiveEnabled = enabled
        startIfNeeded()
        service?.setReceiveEnabled(enabled, displayName: settings.effectiveDeviceName)
    }

    func updateDeviceName(_ newName: String) {
        log("receiver_name changed custom=\(!newName.isEmpty)")
        settings.customDeviceName = newName
        service?.updateDisplayName(settings.effectiveDeviceName)
    }

    func updateSaveDirectory(_ url: URL) {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
              isDir.boolValue,
              FileManager.default.isWritableFile(atPath: resolved.path) else {
            log("save_directory rejected reason=not_writable", level: .warning)
            errorAlertMessage = "The selected folder isn't writable. Please pick another save location."
            return
        }
        settings.saveDirectoryPath = resolved.path
        log("save_directory changed custom=true")
    }

    func resetSaveDirectoryToDownloads() {
        settings.saveDirectoryPath = ""
        log("save_directory reset_to_downloads")
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        log("notification_setting enabled=\(enabled)")
        settings.notificationsEnabled = enabled
        if enabled {
            notificationCoordinator.configureIfNeeded(requestAuthorization: true)
        }
    }

    func beginViewDiscovery() {
        startIfNeeded()
        scanningUsersCount += 1
        log("discovery_view opened users=\(scanningUsersCount)")
        service?.setScanningEnabled(true)
    }

    func endViewDiscovery() {
        scanningUsersCount = max(0, scanningUsersCount - 1)
        log("discovery_view closed users=\(scanningUsersCount)")
        if scanningUsersCount == 0 && !qrStateIsActive {
            service?.setScanningEnabled(false)
        }
    }

    func refreshDiscovery() {
        startIfNeeded()
        logDiagnosticSnapshot()
        AppLogger.log("📡 [QuickShare] User requested receiver scan refresh")
        service?.refreshReceivers()
    }

    func retryReceiver() {
        startIfNeeded()
        logDiagnosticSnapshot()
        AppLogger.log("📡 [QuickShare] User requested discovery restart")
        service?.restartDiscovery()
    }

    func stageOutgoingFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        log("file_staging requested files=\(urls.count)")
        stagingErrorMessage = nil

        let currentStaged = stagedFiles
        Task.detached(priority: .userInitiated) {
            let result = Self.validateLocalOutgoingURLs(urls)
            await MainActor.run {
                switch result {
                case .failure(let message):
                    self.log("file_staging rejected reason=invalid_local_files", level: .warning)
                    self.stagingErrorMessage = message
                case .success(let newFiles):
                    var merged = currentStaged
                    var seen = Set(merged.map(\.id))
                    for file in newFiles where seen.insert(file.id).inserted {
                        merged.append(file)
                    }
                    self.stagedFiles = merged
                    self.log("file_staging completed added=\(merged.count - currentStaged.count) staged=\(merged.count) bytes=\(self.stagedTotalBytes)")
                    if self.qrStateIsActive {
                        self.cancelQRCode()
                    }
                }
            }
        }
    }

    func removeStagedFile(_ file: QuickShareStagedFile) {
        stagedFiles.removeAll { $0.id == file.id }
        log("file_staging removed staged=\(stagedFiles.count)")
        if qrStateIsActive {
            cancelQRCode()
        }
    }

    func clearStagedFiles() {
        log("file_staging cleared files=\(stagedFiles.count)")
        stagedFiles.removeAll()
        stagingErrorMessage = nil
        if qrStateIsActive {
            cancelQRCode()
        }
    }

    func sendStagedFiles(to peer: QuickSharePeer) {
        startIfNeeded()
        let urls = stagedFiles.map(\.url)
        guard !urls.isEmpty else {
            log("send rejected reason=no_staged_files", level: .warning)
            stagingErrorMessage = "Add one or more files before sending."
            return
        }
        do {
            _ = try service?.sendFiles(urls, toPeerID: peer.id)
            stagedFiles.removeAll()
            stagingErrorMessage = nil
        } catch {
            log("send preflight_failed error=\(QuickShareDiagnostics.errorSummary(error))", level: .error)
            stagingErrorMessage = error.localizedDescription
        }
    }

    func generateQRCodeForStagedFiles() {
        startIfNeeded()
        let urls = stagedFiles.map(\.url)
        guard !urls.isEmpty else {
            log("qr creation_rejected reason=no_staged_files", level: .warning)
            stagingErrorMessage = "Add files first to generate a Quick Share QR code."
            return
        }
        stagingErrorMessage = nil
        do {
            _ = try service?.startQRSession(for: urls)
        } catch {
            log("qr setup_failed error=\(QuickShareDiagnostics.errorSummary(error))", level: .error)
            stagingErrorMessage = error.localizedDescription
        }
    }

    func cancelQRCode() {
        service?.cancelQRSession()
    }

    func respondToConsent(sessionID: UUID, token: UUID, accepted: Bool) {
        // Enforce single-use consent strictly on active queue entries
        guard let index = pendingConsentQueue.firstIndex(where: { $0.sessionID == sessionID && $0.consentToken == token }) else {
            log("consent ignored reason=stale_request", level: .warning)
            notificationCoordinator.dismissConsentNotification(for: sessionID)
            return
        }
        pendingConsentQueue.remove(at: index)
        AppLogger.log("📡 [QuickShare] Inbound session \(sessionID.uuidString.prefix(8)): local consent \(accepted ? "accepted" : "declined").")
        notificationCoordinator.dismissConsentNotification(for: sessionID)
        service?.submitInboundConsent(sessionID: sessionID, token: token, accepted: accepted)
    }

    func cancelTransfer(sessionID: UUID) {
        service?.cancelSession(sessionID: sessionID)
    }

    func clearCompletedHistory() {
        log("transfer_history cleared completed=\(transferItems.filter { $0.isComplete }.count)")
        transferItems.removeAll { $0.isComplete }
    }

    func openLocalNetworkSettings() {
        log("local_network_settings opened")
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Bounded synchronous termination cleanup invoked during `AppDelegate.beginTerminationCleanup`.
    func shutdownForTermination() {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        log("application shutdown_requested activeTransfers=\(activeTransfersCount)")

        if let wakeObserver {
            NotificationCenter.default.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let sleepObserver {
            NotificationCenter.default.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        diagnosticsSubscription?.cancel()
        diagnosticsSubscription = nil

        pendingConsentQueue.removeAll()
        notificationCoordinator.clearAllConsentNotifications()
        service?.shutdown()
    }

    // MARK: - Core Event Handling

    private func handleCoreEvent(_ event: QuickShareEvent) {
        guard !isShuttingDown else { return }

        switch event {
        case .advertiserStateChanged(let state):
            advertiserState = state
            if case .failed = state {
                log("receiver unavailable", level: .warning)
            } else if case .advertising(_, let port) = state {
                AppLogger.log("📡 [QuickShare] Receiver advertised on TCP port \(port).")
            }

        case .scannerStateChanged(let browsing, let error):
            isScanning = browsing
            scannerError = error
            if error != nil {
                log("discovery unavailable", level: .warning)
            }

        case .discoveredPeersChanged(let peers):
            if peers.count != discoveredPeers.count { log("discovery receivers_changed count=\(peers.count)") }
            discoveredPeers = peers

        case .qrStateChanged(let state):
            switch state {
            case .inactive: log("qr inactive")
            case .awaitingMatchingReceiver: log("qr waiting_for_receiver")
            case .matched: log("qr receiver_matched")
            case .finished: log("qr finished")
            case .failed: log("qr failed", level: .warning)
            case .cancelled: log("qr cancelled")
            }
            qrState = state
            if case .matched = state {
                stagedFiles.removeAll()
                stagingErrorMessage = nil
            }
            if case .failed(_, let reason) = state {
                stagingErrorMessage = reason
            }
            if !qrStateIsActive && scanningUsersCount == 0 {
                service?.setScanningEnabled(false)
            }

        case .inboundConsentRequired(let request):
            guard !pendingConsentQueue.contains(where: { $0.sessionID == request.sessionID }) else { return }
            pendingConsentQueue.append(request)
            AppLogger.log("📡 [QuickShare] Inbound session \(request.sessionID.uuidString.prefix(8)): waiting for local approval of \(request.attachments.count) file(s).")
            if settings.notificationsEnabled {
                notificationCoordinator.postConsentNotification(for: request)
            }

        case .consentDismissed(let sessionID):
            pendingConsentQueue.removeAll { $0.sessionID == sessionID }
            notificationCoordinator.dismissConsentNotification(for: sessionID)

        case .sessionUpdated(let snapshot):
            updateTransferItem(for: snapshot)

        case .diagnosticLog(let msg):
            log(msg)
        }
    }

    private func updateTransferItem(for snapshot: QuickShareTransferSnapshot) {
        let sid = snapshot.sessionID
        let now = CFAbsoluteTimeGetCurrent()
        var sample = speedSamples[sid] ?? SpeedSample(lastBytes: 0, lastTimestamp: now, smoothedBytesPerSecond: 0, lastPublishedTime: 0)

        let existingIndex = transferItems.firstIndex(where: { $0.id == sid })
        let previousPhase = existingIndex.map { transferItems[$0].snapshot.phase }
        let phaseChanged = previousPhase != snapshot.phase

        if phaseChanged {
            log("session=\(sid.uuidString) role=\(snapshot.role.rawValue) phase=\(snapshot.phase.rawValue) errorPresent=\(snapshot.errorMessage != nil)",
                          level: snapshot.phase == .failed ? .warning : .info)
        }

        if snapshot.phase == .transferring {
            let dt = now - sample.lastTimestamp
            if dt >= 0.25 {
                let dBytes = snapshot.bytesTransferred - sample.lastBytes
                if dBytes >= 0 {
                    let instantBPS = Double(dBytes) / dt
                    sample.smoothedBytesPerSecond = sample.smoothedBytesPerSecond > 0
                        ? (0.65 * sample.smoothedBytesPerSecond + 0.35 * instantBPS)
                        : instantBPS
                }
                sample.lastBytes = snapshot.bytesTransferred
                sample.lastTimestamp = now
            }
        }

        // Throttle frequent transferring byte ticks while always flushing phase transitions immediately
        if !phaseChanged && snapshot.phase == .transferring && (now - sample.lastPublishedTime) < 0.1 {
            speedSamples[sid] = sample
            return
        }
        sample.lastPublishedTime = now
        speedSamples[sid] = sample

        let item = QuickShareTransferItem(
            snapshot: snapshot,
            bytesPerSecond: snapshot.phase == .transferring ? sample.smoothedBytesPerSecond : 0
        )

        if let idx = existingIndex {
            transferItems[idx] = item
        } else {
            transferItems.insert(item, at: 0)
            // Cap visible history list cleanly
            if transferItems.count > 40 {
                transferItems.removeLast(transferItems.count - 40)
            }
        }

        if snapshot.phase.isTerminal {
            speedSamples.removeValue(forKey: sid)
            pendingConsentQueue.removeAll { $0.sessionID == sid }
            notificationCoordinator.dismissConsentNotification(for: sid)

            if phaseChanged && settings.notificationsEnabled {
                switch snapshot.phase {
                case .completed where snapshot.role == .inbound:
                    notificationCoordinator.postTransferOutcomeNotification(
                        title: "Quick Share Received",
                        body: "\(item.fileName) saved from \(snapshot.peerName)",
                        sessionID: sid
                    )
                case .failed where snapshot.role == .inbound:
                    notificationCoordinator.postTransferOutcomeNotification(
                        title: "Quick Share Failed",
                        body: snapshot.errorMessage ?? "Could not receive from \(snapshot.peerName)",
                        sessionID: sid
                    )
                default:
                    break
                }
            }
        }
    }

    private var qrStateIsActive: Bool {
        switch qrState {
        case .awaitingMatchingReceiver, .matched:
            return true
        case .inactive, .finished, .failed, .cancelled:
            return false
        }
    }

    // MARK: - Sleep & Network Recovery

    private func installSystemLifecycleMonitors() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isShuttingDown else { return }
                // Returning from the privacy pane must retry both roles, even
                // when enabling permission did not change the network path.
                if case .failed = self.advertiserState {
                    self.retryReceiver()
                } else if self.scannerError != nil {
                    self.refreshDiscovery()
                }
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restartEnabledDiscoveryAfterInterruption(reason: "Mac woke from sleep")
            }
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.qrStateIsActive {
                    self.cancelQRCode()
                }
            }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            let primaryIface = path.availableInterfaces.first?.name
            let description = "status=\(status) interfaces=\(path.availableInterfaces.map { "\($0.name):\($0.type)" }) supportsIPv4=\(path.supportsIPv4) supportsIPv6=\(path.supportsIPv6) expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
            Task { @MainActor [weak self] in
                self?.lastNetworkPathDescription = description
                AppLogger.log("📡 [QuickShare] Network path \(description)")
                self?.handleNetworkPathChange(status: status, primaryInterfaceName: primaryIface)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.androidfilesync.quickshare.pathmonitor", qos: .utility))
        self.pathMonitor = monitor
    }

    private func handleNetworkPathChange(status: NWPath.Status, primaryInterfaceName: String?) {
        defer {
            lastPathStatus = status
            lastPrimaryInterfaceName = primaryInterfaceName
        }
        guard let prevStatus = lastPathStatus else { return }

        if prevStatus == .satisfied && (status != .satisfied || primaryInterfaceName != lastPrimaryInterfaceName) {
            restartEnabledDiscoveryAfterInterruption(reason: "Network connection changed")
        } else if prevStatus != .satisfied && status == .satisfied {
            restartEnabledDiscoveryAfterInterruption(reason: "Network connectivity restored")
        }
    }

    private func restartEnabledDiscoveryAfterInterruption(reason: String) {
        guard !isShuttingDown, let service else { return }
        AppLogger.log("🔄 [QuickShare] \(reason); refreshing enabled Quick Share services.")
        service.restartDiscovery()
    }

    // MARK: - Nonisolated Path & Staging Helpers

    nonisolated private static func validateSaveDirectory(customPath: String) throws -> URL {
        let candidate: URL
        if !customPath.isEmpty {
            candidate = URL(fileURLWithPath: customPath, isDirectory: true)
        } else {
            candidate = try ReceivedFileStore.defaultDownloadsDirectory()
        }
        return try ReceivedFileStore.validateDestinationDirectory(candidate)
    }

    private enum ValidationResult: Sendable {
        case success([QuickShareStagedFile])
        case failure(String)
    }

    nonisolated private static func validateLocalOutgoingURLs(_ urls: [URL]) -> ValidationResult {
        var collected: [QuickShareStagedFile] = []
        var seen = Set<String>()

        for rawURL in urls {
            guard rawURL.isFileURL else {
                return .failure("Only local files can be sent via Quick Share in this version.")
            }
            let resolved = rawURL.resolvingSymlinksInPath()
            guard seen.insert(resolved.path).inserted else { continue }

            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
                return .failure("File not found: \(rawURL.lastPathComponent)")
            }
            if isDir.boolValue {
                return .failure("Folders aren't supported by Quick Share yet (\"\(rawURL.lastPathComponent)\"). Select regular files instead.")
            }

            do {
                let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .typeIdentifierKey])
                guard values.isRegularFile == true else {
                    return .failure("\"\(rawURL.lastPathComponent)\" is not a regular file.")
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? Int64(values.fileSize ?? 0)
                let mimeType: String = {
                    if let uti = values.typeIdentifier, let mime = UTType(uti)?.preferredMIMEType {
                        return mime
                    }
                    if let mime = UTType(filenameExtension: resolved.pathExtension)?.preferredMIMEType {
                        return mime
                    }
                    return "application/octet-stream"
                }()

                collected.append(QuickShareStagedFile(
                    url: resolved,
                    name: rawURL.lastPathComponent,
                    size: max(0, size),
                    mimeType: mimeType
                ))
            } catch {
                return .failure("Could not inspect \"\(rawURL.lastPathComponent)\": \(error.localizedDescription)")
            }
        }

        if collected.isEmpty {
            return .failure("No regular files selected.")
        }
        return .success(collected)
    }
}
