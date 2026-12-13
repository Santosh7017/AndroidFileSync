//
//  WirelessConnectView.swift
//  AndroidFileSync
//
//  Wireless ADB pairing and connection (Android 11+)
//  Supports QR code pairing and manual pairing
//

import SwiftUI
import AppKit
import Network
internal import Combine
import CoreImage.CIFilterBuiltins

// MARK: - mDNS Pairing Browser

enum AutoDiscoveryStatus: Equatable {
    case idle
    case searching
    case deviceFound
    case pairing
    case paired
    case failed(String)
}

struct DiscoveredDevice: Identifiable, Equatable {
    /// Stable identity: Bonjour service name (e.g. "adb-XXXX") when known, otherwise the IP.
    var id: String { serviceName ?? ip }
    let ip: String
    /// Bonjour service name, e.g. "adb-XXXX" — stable across IP changes (ADB 37+)
    let serviceName: String?
    /// mDNS hostname, e.g. "adb-XXXX.local" — preferred connect target (ADB 37+)
    let hostname: String?
    var pairingPort: UInt16?
    var connectPort: UInt16?
    var verifiedPaired: Bool?
    var isRecognized: Bool {
        if let serial = serviceName.flatMap(WirelessEndpoint.hardwareSerial(from:)),
           ADBManager.isForgottenWirelessDevice(hardwareSerial: serial) { return false }
        if let connectPort,
           ADBManager.isForgottenWirelessTarget(WirelessEndpoint.target(host: ip, port: connectPort)) { return false }
        return verifiedPaired == true
    }
}

/// Browses the local network for ADB pairing services via mDNS.
/// Uses NWBrowser and NWConnection for real-time resolution (bypasses mDNSResponder cache).
class ADBPairingBrowser: ObservableObject {
    @Published var status: AutoDiscoveryStatus = .idle
    /// Keyed by stable service name (e.g. "adb-XXXX") when available, otherwise by IP.
    @Published var discoveredDevices: [String: DiscoveredDevice] = [:]
    /// When true, skip all automatic `adb connect` calls (user explicitly disconnected)
    static var suppressAutoConnect = false
    /// Tracks IPs currently being auto-connected to prevent spamming adb commands
    @MainActor static var autoConnectingIPs = Set<String>()
    /// IPs where connection failed (authorization revoked) — need re-pairing.
    /// Prevents auto-reconnect and forces the pairing form in the UI.
    @MainActor static var needsRepairing = Set<String>()
    /// When true, suppress device removal from discoveredDevices (pairing in progress)
    @MainActor static var isPairingActive = false

    /// A network/port failure does not revoke an existing Android TLS pairing.
    func recordConnectionResult(success: Bool, message: String, deviceKey: String, ip: String) {
        if success {
            Self.needsRepairing.remove(ip)
            discoveredDevices[deviceKey]?.verifiedPaired = true
            status = .paired
        } else {
            if ADBManager.wirelessConnectionRequiresRepair(message) {
                Self.needsRepairing.insert(ip)
                discoveredDevices[deviceKey]?.verifiedPaired = false
            }
            status = .failed(message)
        }
    }
    /// Called when connect services change — refresh the ADB device list
    var onDeviceListChanged: (() -> Void)?
    
    private var pairingBrowser: NWBrowser?
    private var connectBrowser: NWBrowser?
    private var isBrowsing = false
    private var browseGeneration = UUID()
    private static var isBrowsingGlobally = false
    
    private var mdnsPollTimer: Timer?
    
    private let queue = DispatchQueue(label: "com.androidfilesync.adb.mdns")
    
    /// Tracks pending removal tasks for each service name to debounce transient network drops
    private var pendingRemovals: [String: Task<Void, Never>] = [:]
    
    func startBrowsing() {
        if Self.isBrowsingGlobally {
            return
        }
        // Avoid tearing down and recreating browsers repeatedly from repeated onAppear events.
        if isBrowsing, pairingBrowser != nil || connectBrowser != nil {
            return
        }
        // Cancel any stale browser instances before starting.
        pairingBrowser?.cancel()
        connectBrowser?.cancel()
        pairingBrowser = nil
        connectBrowser = nil
        mdnsPollTimer?.invalidate()
        mdnsPollTimer = nil
        isBrowsing = true
        browseGeneration = UUID()
        Self.isBrowsingGlobally = true
        
        AppLogger.log("📶 [NWBrowser] Browsing for _adb-tls-pairing._tcp + _adb-tls-connect._tcp...")

        // ── ADB 37 approach ──────────────────────────────────────────────
        // NWBrowser gives us INSTANT event notifications (device appeared/disappeared).
        // `adb mdns services` gives us the actual IP:port resolution.
        // We do NOT create TCP connections (NWConnection) to the device at all,
        // avoiding TCP RSTs, auth prompts, and flickering.

        // 1. Pairing Browser — instant notification when pairing dialog opens/closes
        let pairParams = NWParameters.tcp
        if let ipOpts = pairParams.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }
        pairParams.includePeerToPeer = true
        pairingBrowser = NWBrowser(for: .bonjour(type: "_adb-tls-pairing._tcp", domain: "local."), using: pairParams)

        pairingBrowser?.stateUpdateHandler = { state in
            Self.logBrowserState(state, serviceType: "_adb-tls-pairing._tcp")
        }

        pairingBrowser?.browseResultsChangedHandler = { [weak self] _, changes in
            // Any change (added/removed/changed) → rapid-poll adb mdns services
            // ADB's mDNS daemon may lag slightly behind NWBrowser, so poll multiple times
            if !changes.isEmpty {
                DispatchQueue.main.async {
                    self?.pollADBMdnsServices()
                }
                // Retry polls after short delays to catch services ADB hasn't indexed yet
                for delay in [1.0, 2.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.pollADBMdnsServices()
                    }
                }
            }
        }

        // 2. Connect Browser — instant notification when wireless debugging toggled
        let connectParams = NWParameters.tcp
        if let ipOpts = connectParams.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }
        connectParams.includePeerToPeer = true
        connectBrowser = NWBrowser(for: .bonjour(type: "_adb-tls-connect._tcp", domain: "local."), using: connectParams)

        connectBrowser?.stateUpdateHandler = { state in
            Self.logBrowserState(state, serviceType: "_adb-tls-connect._tcp")
        }

        connectBrowser?.browseResultsChangedHandler = { [weak self] _, changes in
            for change in changes {
                switch change {
                case .removed(let result):
                    // Device turned off wireless debugging — remove from list with debounce
                    if case let .service(name, _, _, _) = result.endpoint, name.hasPrefix("adb-") {
                        let ipToDisconnect = self?.discoveredDevices[name]?.ip
                        DispatchQueue.main.async {
                            // Cancel any existing removal task for this device
                            self?.pendingRemovals[name]?.cancel()
                            
                            // Schedule removal with a 5.0-second delay to filter out transient drops
                            let task = Task { [weak self] in
                                try? await Task.sleep(nanoseconds: 5_000_000_000) // 5.0s
                                guard !Task.isCancelled else { return }
                                // Don't remove devices while pairing is active — mDNS services
                                // briefly disappear during TLS key rotation.
                                if await ADBPairingBrowser.isPairingActive { return }
                                
                                await MainActor.run {
                                    guard let self = self else { return }
                                    self.pendingRemovals.removeValue(forKey: name)
                                    let keepForRepairing = ipToDisconnect.map { ADBPairingBrowser.needsRepairing.contains($0) } ?? false
                                    if !keepForRepairing {
                                        self.discoveredDevices.removeValue(forKey: name)
                                        // Force adb disconnect, but NOT for devices needing re-pair, and absolutely NOT if it is currently connected/active
                                        if let ip = ipToDisconnect,
                                           !ADBPairingBrowser.needsRepairing.contains(ip) {
                                            
                                            let isActiveIP = ADBManager.activeDeviceSerial.map { $0.contains(ip) || ip.contains($0) } ?? false
                                            let isActiveName = ADBManager.activeDeviceSerial.map { $0.contains(name) || name.contains($0) } ?? false
                                            let isActive = isActiveIP || isActiveName
                                            
                                            if !isActive {
                                                Task {
                                                    let adbPath = ADBManager.getADBPath()
                                                    if !adbPath.isEmpty {
                                                        AppLogger.log("📡 [NWBrowser] Device \(name) removed, forcing adb disconnect \(ip)")
                                                        _ = await Shell.runAsyncWithTimeout(adbPath, args: ["disconnect", ip], timeoutSeconds: 3.0)
                                                    }
                                                    self.onDeviceListChanged?()
                                                }
                                            } else {
                                                AppLogger.log("📡 [NWBrowser] Device \(name) (\(ip)) removed from mDNS, but skipping adb disconnect because it is currently connected and active.")
                                            }
                                        }
                                    }
                                    self.evaluateStatus()
                                    self.onDeviceListChanged?()
                                }
                            }
                            self?.pendingRemovals[name] = task
                        }

                    }
                default:
                    break
                }
            }
            // Any change → instant poll for details + refresh device list
            if !changes.isEmpty {
                DispatchQueue.main.async {
                    self?.pollADBMdnsServices()
                    self?.onDeviceListChanged?()
                }
            }
        }

        pairingBrowser?.start(queue: queue)
        connectBrowser?.start(queue: queue)

        ADBPairingBrowser.suppressAutoConnect = false
        status = .searching
        startMdnsPolling()
    }

    private static func logBrowserState(_ state: NWBrowser.State, serviceType: String) {
        switch state {
        case .setup:
            AppLogger.log("📶 [NWBrowser] \(serviceType) state=setup")
        case .ready:
            AppLogger.log("📶 [NWBrowser] \(serviceType) state=ready")
        case .waiting(let error):
            AppLogger.log("📶 [NWBrowser] \(serviceType) state=waiting error=\(error)", level: .warning)
        case .failed(let error):
            AppLogger.log("📶 [NWBrowser] \(serviceType) state=failed error=\(error)", level: .error)
        case .cancelled:
            AppLogger.log("📶 [NWBrowser] \(serviceType) state=cancelled")
        @unknown default:
            AppLogger.log("📶 [NWBrowser] \(serviceType) state=unknown", level: .warning)
        }
    }
    
    func stopBrowsing() {
        browseGeneration = UUID()
        pairingBrowser?.cancel()
        pairingBrowser = nil
        connectBrowser?.cancel()
        connectBrowser = nil
        mdnsPollTimer?.invalidate()
        mdnsPollTimer = nil
        isBrowsing = false
        Self.isBrowsingGlobally = false
        
        // Cancel all pending removals
        for task in pendingRemovals.values {
            task.cancel()
        }
        pendingRemovals.removeAll()

        if status == .searching { status = .idle }
        discoveredDevices.removeAll()
    }
    
    /// Pauses the periodic mDNS poll timer while a pairing handshake is in flight.
    /// Call `resumePolling()` once pairing completes (success or failure).
    func pausePolling() {
        mdnsPollTimer?.invalidate()
        mdnsPollTimer = nil
        AppLogger.log("📶 [NWBrowser] mDNS poll timer paused for pairing.")
    }
    
    /// Resumes the periodic mDNS poll timer after pairing finishes.
    func resumePolling() {
        guard isBrowsing, mdnsPollTimer == nil else { return }
        mdnsPollTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            self?.pollADBMdnsServices()
        }
        AppLogger.log("📶 [NWBrowser] mDNS poll timer resumed after pairing.")
    }
    
    private func startMdnsPolling() {
        mdnsPollTimer?.invalidate()
        // Rapid-fire polls in the first few seconds (catches devices that take time
        // to re-advertise after toggling wireless debugging off/on).
        // Schedule: t=0, t=1s, t=2s, t=4s, then every 6s.
        pollADBMdnsServices()  // immediate
        let delays: [TimeInterval] = [1, 2, 4]
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.pollADBMdnsServices()
            }
        }
        mdnsPollTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            self?.pollADBMdnsServices()
        }
    }
    
    /// Uses `adb mdns services` to discover devices directly, bypassing macOS mDNS cache.
    /// Finds BOTH:
    ///   - _adb-tls-pairing._tcp  → device with pairing dialog open (needs code)
    ///   - _adb-tls-connect._tcp  → device with wireless debugging on (can direct-connect if already paired)
    /// ADB 37+ output format:
    ///   adb-XXXX  _adb-tls-pairing._tcp  192.168.1.69:41583  adb-XXXX.local
    private func pollADBMdnsServices() {
        guard isBrowsing else { return }
        let generation = browseGeneration
        Task {
            guard self.isBrowsing, self.browseGeneration == generation else { return }
            // Skip polling entirely while a pairing handshake is in flight.
            // mdnsServicesWithRecovery() can trigger an ADB server restart, which kills
            // the TLS connection and causes:
            //   "protocol fault (couldn't read status message): Undefined error: 0"
            let pairingActive = await ADBPairingBrowser.isPairingActive
            guard !pairingActive else {
                AppLogger.log("📶 [NWBrowser] Skipping mDNS poll — pairing is in progress.")
                return
            }

            let adbPath = ADBManager.getADBPath()
            guard !adbPath.isEmpty else { return }

            // Read-only: get already-connected device IPs from adb devices
            let (_, devicesOutput, _) = await Shell.runAsyncWithTimeout(
                adbPath, args: ["devices"], timeoutSeconds: 3.0
            )
            guard self.isBrowsing, self.browseGeneration == generation else { return }
            let connectedSerials = devicesOutput.split(separator: "\n").compactMap { line -> String? in
                let s = String(line)
                guard s.contains("\tdevice") || s.contains(" device") else { return nil }
                return s.components(separatedBy: "\t").first?.trimmingCharacters(in: .whitespaces)
                    ?? s.components(separatedBy: " ").first?.trimmingCharacters(in: .whitespaces)
            }

            let (code, output, _) = await ADBManager.mdnsServicesWithRecovery()
            guard self.isBrowsing, self.browseGeneration == generation else { return }
            guard code == 0 else {
                AppLogger.log("📶 [NWBrowser] adb mdns services failed with code \(code)", level: .warning)
                return
            }
            let mdnsTrimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            AppLogger.log("📶 [NWBrowser] adb mdns services output:\n\(mdnsTrimmed.isEmpty ? "<empty>" : mdnsTrimmed)")

            var discoveredCount = 0
            for line in output.split(separator: "\n") {
                let str = String(line)
                let isPairingService = str.contains("_adb-tls-pairing._tcp")
                let isConnectService = str.contains("_adb-tls-connect._tcp")
                guard isPairingService || isConnectService else { continue }
                discoveredCount += 1

                let parts = str.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)

                let serviceName: String? = parts.first.flatMap { p in
                    p.hasPrefix("adb-") ? p : nil
                }

                guard let ipPortString = parts.first(where: { part in
                    let comps = part.split(separator: ":")
                    return comps.count >= 2 && UInt16(comps.last!) != nil
                }) else { continue }

                let ipPort = ipPortString.split(separator: ":")
                guard let portString = ipPort.last, let port = UInt16(portString) else { continue }
                let ip = ipPort.dropLast().joined(separator: ":")

                let hostname: String? = parts.last.flatMap { p in
                    p.hasSuffix(".local") ? p : nil
                }

                let dictKey = serviceName ?? ip

                // Check if this endpoint is already connected by matching against adb devices.
                let connectAddr = "\(ip):\(port)"
                let isActiveTarget: Bool = {
                    if let active = ADBManager.activeDeviceSerial {
                        if active == connectAddr || active == "\(hostname ?? ip):\(port)" { return true }
                        if let service = serviceName, !service.isEmpty {
                            return active.hasPrefix(service + ".") || active == service
                        }
                    }
                    return false
                }()
                let isPaired = isConnectService && (isActiveTarget || connectedSerials.contains(where: { serial in
                    if serial == connectAddr || serial == "\(hostname ?? ip):\(port)" || serial.contains(ip) { return true }
                    if let service = serviceName, !service.isEmpty {
                        return serial.hasPrefix(service + ".") || serial == service
                    }
                    return false
                }))
                let remembered = serviceName.flatMap(ADBManager.extractHardwareSerial(from:)).map { identity in
                    ADBManager.rememberedWirelessDevices.contains { $0.hardwareSerial == identity }
                } ?? false
                
                // DeviceManager owns automatic recovery, including stable identity checks.
                // The browser publishes discovery state and requests a device-list refresh.

                await MainActor.run {
                    guard self.isBrowsing, self.browseGeneration == generation else { return }
                    // Cancel any pending removal since the device is rediscovered/active
                    self.pendingRemovals[dictKey]?.cancel()
                    self.pendingRemovals.removeValue(forKey: dictKey)

                    let existing = self.discoveredDevices[dictKey]
                    // Don't mark as paired if this IP needs re-pairing
                    let forgotten = serviceName.flatMap(WirelessEndpoint.hardwareSerial(from:)).map {
                        ADBManager.isForgottenWirelessDevice(hardwareSerial: $0)
                    } ?? false
                    let blocked = ADBPairingBrowser.needsRepairing.contains(ip) || forgotten
                    let updatedDevice = DiscoveredDevice(
                        ip: ip,
                        serviceName: existing?.serviceName ?? serviceName,
                        hostname: existing?.hostname ?? hostname,
                        pairingPort: isPairingService ? port : existing?.pairingPort,
                        connectPort: isConnectService ? port : existing?.connectPort,
                        verifiedPaired: blocked ? false : (isPaired || remembered || existing?.verifiedPaired == true)
                    )
                    self.discoveredDevices[dictKey] = updatedDevice
                    self.evaluateStatus()
                }
            }
            AppLogger.log("📶 [NWBrowser] parsed \(discoveredCount) discoverable ADB service lines")
        }
    }
    
    private func evaluateStatus() {
        if discoveredDevices.isEmpty {
            if self.status == .deviceFound {
                self.status = .searching
            }
        } else {
            if self.status == .searching {
                self.status = .deviceFound
            }
        }
    }
}

// MARK: - QR Code Generator

struct QRCodeView: View {
    let data: String
    
    var body: some View {
        if let image = generateQRCode() {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .font(.system(size: 100))
                .foregroundColor(.secondary)
        }
    }
    
    private func generateQRCode() -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        
        guard let data = data.data(using: .utf8) else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        
        guard let ciImage = filter.outputImage else { return nil }
        
        // Scale up for sharp rendering
        let scale = 10.0
        let transformed = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else { return nil }
        
        return NSImage(cgImage: cgImage, size: NSSize(width: transformed.extent.width, height: transformed.extent.height))
    }
}

// MARK: - Main View

struct WirelessConnectView: View {
    @ObservedObject var deviceManager: DeviceManager
    var onConnected: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    
    // Tab selection
    @State private var selectedTab: PairingTab = .qrCode
    
    // QR Code pairing service
    @StateObject private var qrPairingService = QRPairingService()

    // Auto-Discovery pairing state
    @StateObject private var pairingBrowser = ADBPairingBrowser()
    @State private var autoPairingCode = ""
    @State private var visiblePairingPort = ""
    @State private var selectedDeviceIP = ""
    @AppStorage("hidePairingSteps") private var hidePairingSteps = false
    @AppStorage("hasSeenWifiSetup") private var hasSeenWifiSetup = false
    @State private var showSetupPopup = false
    
    // Manual pairing fields
    @State private var ipAddress = ""
    @State private var pairingPort = ""
    @State private var pairingCode = ""
    @State private var connectPort = ""
    
    // Shared state
    @State private var isPairing = false
    @State private var statusMessage = ""
    @State private var isError = false
    @State private var isSuccess = false
    @State private var showConnectOnly = false
    @State private var connectingDeviceKey = ""
    @State private var pairingDeviceKey = ""
    /// True when user taps "Re-scan" from the connected banner — shows scan UI below the card
    @State private var showRescanWhileConnected = false
    
    enum PairingTab: String, CaseIterable, Identifiable {
        case qrCode = "QR Code"
        case autoDiscovery = "Auto-Discovery"
        case manual = "Advanced"

        var id: String { rawValue }
    }

    init(deviceManager: DeviceManager, onConnected: (() -> Void)? = nil, initialTab: PairingTab = .qrCode) {
        self.deviceManager = deviceManager
        self.onConnected = onConnected
        _selectedTab = State(initialValue: initialTab)
    }

    /// Returns the display label for a tab, dynamically renaming Auto-Discovery
    /// to "Manage Devices" when a device is already connected.
    private func tabLabel(for tab: PairingTab) -> String {
        switch tab {
        case .autoDiscovery:
            return deviceManager.isConnected ? "Manage Devices" : tab.rawValue
        default:
            return tab.rawValue
        }
    }

    private static let wirelessDisplayNameByServiceIDKey = "wirelessDisplayNameByServiceID"

    private func cachedDisplayName(for serviceName: String?) -> String? {
        guard let serviceName, !serviceName.isEmpty else { return nil }
        let names = UserDefaults.standard.dictionary(forKey: Self.wirelessDisplayNameByServiceIDKey) as? [String: String] ?? [:]
        let name = names[serviceName]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    private func saveCachedDisplayName(_ name: String, for serviceName: String?) {
        guard let serviceName, !serviceName.isEmpty else { return }
        if let serial = WirelessEndpoint.hardwareSerial(from: serviceName),
           ADBManager.isForgottenWirelessDevice(hardwareSerial: serial) { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "No Device" else { return }
        var names = UserDefaults.standard.dictionary(forKey: Self.wirelessDisplayNameByServiceIDKey) as? [String: String] ?? [:]
        names[serviceName] = trimmed
        UserDefaults.standard.set(names, forKey: Self.wirelessDisplayNameByServiceIDKey)
    }

    private func hostMatches(serial: String, device: DiscoveredDevice) -> Bool {
        let hostPart = serial.components(separatedBy: ":").first?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        if hostPart.isEmpty { return false }
        if hostPart == device.ip { return true }
        if let devHost = device.hostname?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) {
            if hostPart.caseInsensitiveCompare(devHost) == .orderedSame { return true }
        }
        if let svc = device.serviceName {
            if hostPart.caseInsensitiveCompare(svc) == .orderedSame { return true }
            if serial.hasPrefix(svc) { return true }
        }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            header
            Divider()
            
            // Tab picker
            Picker("", selection: $selectedTab) {
                ForEach(PairingTab.allCases, id: \.self) { tab in
                    Text(tabLabel(for: tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 8)
            .onChange(of: selectedTab) { _ in
                // Stop browsing when switching away from each tab
                pairingBrowser.stopBrowsing()
                pairingBrowser.status = .idle
                statusMessage = ""
                isError = false
                isSuccess = false
                visiblePairingPort = ""
                autoPairingCode = ""
                if selectedTab != .qrCode {
                    qrPairingService.stop()
                }
                if selectedTab == .autoDiscovery {
                    startAutoDiscovery()
                }
            }
            
            // Tab content
            switch selectedTab {
            case .qrCode:
                qrCodeTab
            case .autoDiscovery:
                autoDiscoveryTab
            case .manual:
                manualTab
            }
        }
        .frame(width: 500, height: 660)
        .onAppear {
            // Refresh availableDevices when NWBrowser detects device changes
            let dm = deviceManager
            pairingBrowser.onDeviceListChanged = {
                Task { await dm.detectDevice() }
            }

            if selectedTab == .autoDiscovery {
                startAutoDiscovery()
            } else if !hasSeenWifiSetup {
                showSetupPopup = true
            }
        }
        .onChange(of: deviceManager.availableDevices) { _ in
            // When a device connects and WiFi devices are already visible, keep
            // the discovered list expanded so it doesn't disappear from view.
            if deviceManager.isConnected && !pairingBrowser.discoveredDevices.isEmpty {
                showRescanWhileConnected = true
            }
        }
        .onDisappear {
            pairingBrowser.stopBrowsing()
            qrPairingService.stop()
        }
        .sheet(isPresented: $showSetupPopup, onDismiss: {
            if selectedTab == .autoDiscovery && pairingBrowser.status == .idle {
                startAutoDiscovery()
            }
        }) {
            wifiSetupPopup
        }
    }
    
    // MARK: - Header
    
    private var header: some View {
        HStack {
            Image(systemName: "wifi")
                .font(.title2)
                .foregroundColor(.blue)
            
            VStack(alignment: .leading, spacing: 2) {
                Text("Connect via WiFi")
                    .font(.headline)
                Text("Android 11+ Wireless Debugging")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            Button(action: { dismiss() }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(.ultraThinMaterial)
    }
    
    // MARK: - QR Code Tab

    @ViewBuilder
    private var qrCodeTab: some View {
        let qrState = qrPairingService.state

        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 16) {

                // ── Status banner ─────────────────────────────────────────────
                qrStatusBanner(for: qrState)

                // ── QR code or result card ────────────────────────────────────
                Group {
                    switch qrState {
                    case .idle:
                        EmptyView()

                    case .advertising:
                        qrAdvertisingCard

                    case .pairing:
                        qrPairingCard

                    case .connected:
                        qrConnectedCard

                    case .failed(let msg):
                        qrFailedCard(message: msg)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .animation(.easeInOut(duration: 0.3), value: "\(qrState)")

                // ── Instructions ──────────────────────────────────────────────
                if qrState == .advertising || qrState == .idle {
                    qrInstructionsCard
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // ── Action row ────────────────────────────────────────────────
                HStack(spacing: 12) {
                    Button(action: { dismiss() }) {
                        Text("Cancel")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    if qrState == .advertising {
                        Button(action: { qrPairingService.regenerate() }) {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.caption)
                                Text("Regenerate")
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.blue)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(Color.blue.opacity(0.1))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    if case .failed = qrState {
                        Button(action: { qrPairingService.start() }) {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption)
                                Text("Try Again")
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.blue)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(Color.blue.opacity(0.1))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
            }
            .padding(.top, 14)
        }
        .onAppear {
            // Wire up the onConnected callback
            qrPairingService.onConnected = {
                onConnected?()
                Task { await deviceManager.detectDevice() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { dismiss() }
            }
            // Start advertising automatically when tab appears
            if qrPairingService.state == .idle {
                // Do not let the launch reconnect hunt issue `adb connect` while
                // the QR TLS handshake is being established.
                deviceManager.cancelWirelessReconnectHunt()
                qrPairingService.start()
            }
        }
    }

    // MARK: QR sub-views

    @ViewBuilder
    private func qrStatusBanner(for state: QRPairingState) -> some View {
        switch state {
        case .advertising:
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .shadow(color: Color.green.opacity(0.6), radius: 4, x: 0, y: 0)
                Text("Ready to pair — waiting for phone to scan")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(Color.green.opacity(0.08))
                    .overlay(
                        Capsule()
                            .stroke(Color.green.opacity(0.18), lineWidth: 0.5)
                    )
            )

        default:
            EmptyView()
        }
    }

    private var qrAdvertisingCard: some View {
        VStack(spacing: 18) {
            // QR code with clean white container
            QRCodeView(data: qrPairingService.qrPayload)
                .frame(width: 170, height: 170)
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
                        .shadow(color: .black.opacity(0.02), radius: 2, x: 0, y: 1)
                )

            VStack(spacing: 5) {
                Text("Scan with your phone")
                    .font(.subheadline.weight(.semibold))
                Text("Open Wireless Debugging → Pair device with QR code")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            // Service name chip
            HStack(spacing: 5) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary.opacity(0.7))
                Text(qrPairingService.serviceName)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary.opacity(0.7))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color(NSColor.separatorColor).opacity(0.12))
            )
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 20)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(
                            LinearGradient(
                                colors: [Color.blue.opacity(0.2), Color.purple.opacity(0.1)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.8
                        )
                )
        )
        .padding(.horizontal, 20)
    }

    private var qrPairingCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.blue.opacity(0.12), Color.blue.opacity(0.04)],
                            center: .center,
                            startRadius: 0,
                            endRadius: 40
                        )
                    )
                    .frame(width: 72, height: 72)
                ProgressView()
                    .scaleEffect(1.2)
                    .tint(.blue)
            }
            VStack(spacing: 5) {
                Text("Pairing with your device…")
                    .font(.headline)
                Text("Keep Wireless Debugging open on your phone.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Text("If macOS asks, allow Local Network access.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.blue.opacity(0.15), lineWidth: 0.8)
                )
        )
        .padding(.horizontal, 20)
    }

    private var qrConnectedCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.green.opacity(0.15), Color.green.opacity(0.04)],
                            center: .center,
                            startRadius: 0,
                            endRadius: 38
                        )
                    )
                    .frame(width: 72, height: 72)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.green, Color.green.opacity(0.8)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
            Text("Connected!")
                .font(.headline)
            Text("Your device is paired and connected wirelessly.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.green.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.green.opacity(0.18), lineWidth: 0.8)
                )
        )
        .padding(.horizontal, 20)
    }

    private func qrFailedCard(message: String) -> some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.orange.opacity(0.12), Color.orange.opacity(0.03)],
                            center: .center,
                            startRadius: 0,
                            endRadius: 34
                        )
                    )
                    .frame(width: 64, height: 64)
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30))
                    .foregroundColor(.orange)
            }
            Text(message.hasPrefix("Paired but could not connect") ? "Paired, but not connected" : "Pairing Failed")
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if message.contains("Local Network"),
               let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                Link("Open Local Network Settings", destination: settingsURL)
                    .font(.caption.weight(.medium))
            }
            if shouldShowPairingRecoveryGuide(for: message) {
                pairingRecoveryGuide
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.orange.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.orange.opacity(0.18), lineWidth: 0.8)
                )
        )
        .padding(.horizontal, 20)
    }

    private func shouldShowPairingRecoveryGuide(for message: String) -> Bool {
        message.localizedCaseInsensitiveContains("Local Network")
            || message.localizedCaseInsensitiveContains("Paired but could not connect")
            || message.localizedCaseInsensitiveContains("saved pairing was retained")
    }

    private var pairingRecoveryGuide: some View {
        DisclosureGroup("Troubleshoot this connection") {
            VStack(alignment: .leading, spacing: 10) {
                Text("If Local Network access is already enabled, macOS permissions or an existing ADB server may need a reset.")
                Text("1. Open System Settings → Privacy & Security → Local Network. Turn AndroidFileSync off, then on again. If two entries appear, do this for both and restart the application.")
                if let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                    Link("Open Local Network Settings", destination: settingsURL)
                }
                Text("2. If the issue persist then copy the commands below, quit AndroidFileSync, then paste and run them in Terminal. This disconnects active ADB sessions, including those used by other apps.")
                Text("adb kill-server\nadb -P 56037 kill-server")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy reset commands") {
                    let path = ADBManager.getADBPath()
                    let executable = path.isEmpty ? "adb" : "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
                    let commands = "\(executable) kill-server\n\(executable) -P 56037 kill-server"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commands, forType: .string)
                }
                Text("The copy button uses this app's bundled ADB, so a separate ADB installation is not required.")
                Text("3. Relaunch AndroidFileSync. On your phone, open Developer options → Wireless debugging and pair again using a fresh QR code or pairing code.")
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
        .font(.caption.weight(.medium))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var qrInstructionsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "info.circle.fill")
                    .font(.caption)
                    .foregroundColor(.blue.opacity(0.7))
                Text("How to pair with QR code")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary.opacity(0.85))
            }

            VStack(alignment: .leading, spacing: 7) {
                qrStepRow(number: 1, text: "Settings → Developer Options → Wireless Debugging")
                qrStepRow(number: 2, text: "Tap \"Pair device with QR code\"")
                qrStepRow(number: 3, text: "Point your camera at the QR code above")
            }

            Divider()
                .opacity(0.4)

            HStack(spacing: 5) {
                Image(systemName: "wifi")
                    .font(.system(size: 9))
                    .foregroundColor(.orange.opacity(0.8))
                Text("Both devices must be on the same Wi-Fi network")
                    .font(.caption2)
                    .foregroundColor(.orange.opacity(0.8))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color(NSColor.separatorColor).opacity(0.3), lineWidth: 0.5)
                )
        )
        .padding(.horizontal, 20)
    }

    // MARK: - Auto-Discovery Tab

    private var autoDiscoveryTab: some View {
        let wirelessDeviceAvailable = deviceManager.availableDevices.contains(where: { $0.isWireless })
        // Show the connected banner whenever any device is connected (USB or wireless).
        // The banner itself handles both cases and shows the appropriate switch options.
        let alreadyConnected = deviceManager.isConnected
        let status = pairingBrowser.status
        let isSearching = status == .searching
        let deviceFound = status != .idle && status != .searching && status != .pairing && status != .paired

        return ScrollView {
            VStack(spacing: 0) {

                // ╔══════════════════════════════════════════════════════╗
                // ║  STATE 1 — Already connected                         ║
                // ╚══════════════════════════════════════════════════════╝
                if alreadyConnected {
                    connectedBanner
                        .padding(.horizontal, 20)
                        .padding(.top, 20)

                    if showRescanWhileConnected {
                        VStack(spacing: 0) {
                            // Collapsible header — tap to hide
                            Button(action: {
                                showRescanWhileConnected = false
                            }) {
                                HStack(spacing: 8) {
                                    if isSearching {
                                        ProgressView().scaleEffect(0.7)
                                    } else {
                                        Image(systemName: "wifi.circle")
                                            .foregroundColor(.blue)
                                    }
                                    Text(isSearching ? "Scanning…" : "Other devices on network")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(isSearching ? .secondary : .primary)
                                    Spacer()
                                    if !isSearching {
                                        Button(action: startAutoDiscovery) {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.subheadline)
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundColor(.blue)
                                    }
                                    Image(systemName: "chevron.up")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 20)
                            .padding(.top, 16)
                            .padding(.bottom, isSearching ? 12 : 8)

                            if deviceFound {
                                discoveredDevicesPanel
                                    .padding(.horizontal, 20)
                                    .padding(.bottom, 8)
                            }
                        }
                    }

                    // Toggle button for "Other devices" section
                    if !showRescanWhileConnected {
                        Button(action: { showRescanWhileConnected = true; startAutoDiscovery() }) {
                            HStack(spacing: 6) {
                                Image(systemName: "wifi.circle")
                                    .foregroundColor(.blue)
                                Text("Other devices on network")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }
                }

                // ╔══════════════════════════════════════════════════════╗
                // ║  STATE 2 — Not connected / scanning                  ║
                // ╚══════════════════════════════════════════════════════╝
                if !alreadyConnected {
                    VStack(spacing: 16) {

                        if status == .idle {
                            // Setup instructions (only shown when idle, not during scan)
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Image(systemName: "info.circle")
                                        .foregroundColor(.blue)
                                    Text("How to pair your Android device")
                                        .font(.subheadline.weight(.semibold))
                                }
                                VStack(alignment: .leading, spacing: 8) {
                                    qrStepRow(number: 1, text: "Open Settings → Developer Options")
                                    qrStepRow(number: 2, text: "Enable Wireless Debugging")
                                    qrStepRow(number: 3, text: "Tap 'Pair device with pairing code'")
                                }
                            }
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.blue.opacity(0.05))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(Color.blue.opacity(0.15), lineWidth: 1)
                                    )
                            )

                            // Start button
                            Button(action: startAutoDiscovery) {
                                HStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass")
                                    Text("Start Auto-Discovery")
                                }
                                .font(.body.weight(.semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    LinearGradient(colors: [.blue, .indigo],
                                                   startPoint: .leading, endPoint: .trailing)
                                )
                                .cornerRadius(10)
                            }
                            .buttonStyle(.plain)

                        } else if isSearching {
                            // ── Searching state ──
                            VStack(spacing: 14) {
                                ProgressView()
                                    .scaleEffect(1.3)
                                    .padding(.top, 8)
                                Text("Scanning for devices on your network…")
                                    .font(.headline)
                                Text("Make sure Wireless Debugging is turned on\nand 'Pair device with pairing code' is open on your phone.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity, minHeight: 160)
                            .padding()

                        } else if status == .paired {
                            // ── Paired / connected success ──
                            autoDiscoveryStatusView

                        } else if deviceFound {
                            // ── Device(s) found ──
                            pairingStepsHint
                            autoDiscoveryStatusView
                            discoveredDevicesPanel
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 20)

                    if status != .idle {
                        // Bottom: Cancel + Search Again
                        HStack {
                            Button("Cancel") { dismiss() }
                                .keyboardShortcut(.cancelAction)
                                .foregroundColor(.secondary)
                            Spacer()
                            if deviceFound || status == .searching {
                                Button(action: startAutoDiscovery) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "arrow.clockwise")
                                        Text("Search Again")
                                    }
                                    .font(.subheadline)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                    }
                }
            }
        }
        .onAppear {
            showRescanWhileConnected = false
            // Re-validate connection state (catches stale wireless connections)
            Task { await deviceManager.detectDevice() }
        }
    }

    // MARK: - Discovered Devices Panel

    /// All discovered devices as selectable rows + action panel for the selected one.
    @ViewBuilder
    private var discoveredDevicesPanel: some View {
        // Exclude devices already displayed elsewhere in this dialog:
        // 1. The active WiFi device (shown in the Connected card)
        // 2. Any wireless device already present in availableDevices
        //    (shown in "Other available devices"), so we don't show duplicates.
        let availableWireless = deviceManager.availableDevices.filter { $0.isWireless }
        let sortedKeys = pairingBrowser.discoveredDevices.keys
            .filter { key in
                guard let device = pairingBrowser.discoveredDevices[key] else { return false }
                
                // 1. If this device matches the currently active wireless device, exclude it
                if deviceManager.isConnected && deviceManager.connectionType == .wireless {
                    if !deviceManager.lastWirelessIP.isEmpty {
                        if device.ip == deviceManager.lastWirelessIP || device.hostname == deviceManager.lastWirelessIP {
                            return false
                        }
                    }
                    if let active = ADBManager.activeDeviceSerial, hostMatches(serial: active, device: device) {
                        return false
                    }
                }
                
                // 2. If this device matches any available wireless device, exclude it
                for dev in availableWireless {
                    if hostMatches(serial: dev.serial, device: device) {
                        return false
                    }
                }
                
                return true
            }
            .sorted()
        let activeKey: String = {
            if !selectedDeviceIP.isEmpty && sortedKeys.contains(selectedDeviceIP) {
                return selectedDeviceIP
            }
            return sortedKeys.first ?? ""
        }()

        Group {
            if !sortedKeys.isEmpty {
                VStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(sortedKeys.count > 1 ? "\(sortedKeys.count) Devices Found" : "Device Found")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if sortedKeys.count > 1 {
                                Text("Tap to select")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        ForEach(sortedKeys, id: \.self) { key in
                            discoveredDeviceRow(deviceKey: key, isSelected: key == activeKey)
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                    )

                    discoveredDeviceActionPanel(for: activeKey)
                }
            }
        }
        .onAppear {
            if selectedDeviceIP.isEmpty, let first = pairingBrowser.discoveredDevices.keys.first {
                selectedDeviceIP = first
            }
            if let dev = pairingBrowser.discoveredDevices[selectedDeviceIP],
               let port = dev.pairingPort, visiblePairingPort.isEmpty {
                visiblePairingPort = String(port)
            }
        }
        .onChange(of: pairingBrowser.discoveredDevices) { devices in
            if selectedDeviceIP.isEmpty, let first = devices.keys.first {
                selectedDeviceIP = first
            } else if !selectedDeviceIP.isEmpty, devices[selectedDeviceIP] == nil,
                      let first = devices.keys.first {
                selectedDeviceIP = first
            }
            if let dev = devices[selectedDeviceIP], let port = dev.pairingPort {
                visiblePairingPort = String(port)
            } else if devices[selectedDeviceIP]?.pairingPort == nil {
                visiblePairingPort = ""
            }
        }
    }

    /// A single selectable device row for the discovered list.
    /// `deviceKey` is the dictionary key (service name or IP).
    private func discoveredDeviceRow(deviceKey: String, isSelected: Bool) -> some View {
        let dev = pairingBrowser.discoveredDevices[deviceKey]
        let isAlreadyPaired = dev?.isRecognized == true
        let isPairingThisDevice = pairingDeviceKey == deviceKey
        let cachedName = cachedDisplayName(for: dev?.serviceName)
        let displayName = cachedName ?? "Android Device"

        return Button(action: {
            selectedDeviceIP = deviceKey
            visiblePairingPort = ""
            if let port = dev?.pairingPort { visiblePairingPort = String(port) }
        }) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.blue.opacity(0.15) : Color.secondary.opacity(0.1))
                        .frame(width: 36, height: 36)
                    Image(systemName: "iphone")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(isSelected ? .blue : .secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                    Group {
                        if isPairingThisDevice {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Pairing...")
                                    .foregroundColor(.blue)
                            }
                        } else if isAlreadyPaired {
                            Text("Already paired · tap to connect")
                                .foregroundColor(.green)
                        } else if dev?.connectPort != nil {
                            // Device has wireless debugging on — may be paired or not.
                            // We can't check without calling adb connect (triggers phone notification).
                            // Show neutral prompt — user taps to connect.
                            Text("Tap to connect")
                                .foregroundColor(.blue)
                        } else {
                            Text("Needs pairing")
                                .foregroundColor(.orange)
                        }
                    }
                    .font(.caption)
                }
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .blue : .secondary.opacity(0.4))
                    .font(.system(size: 18))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            // Use a non-zero fill so the entire row is a valid hit target on macOS
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected
                          ? Color.blue.opacity(0.07)
                          : Color.primary.opacity(0.0001))  // invisible but hittable
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isSelected ? Color.blue.opacity(0.3) : Color.secondary.opacity(0.12), lineWidth: 1)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))  // hit area = full row
        }
        .buttonStyle(.plain)
    }

    /// Action panel shown below the device list for the currently selected device key.
    /// `activeKey` is the dictionary key (service name or IP).
    @ViewBuilder
    private func discoveredDeviceActionPanel(for activeKey: String) -> some View {
        let deviceObj = pairingBrowser.discoveredDevices[activeKey]
        let deviceIP = deviceObj?.ip ?? activeKey
        let isCurrentlyConnected = deviceManager.isConnected
            && deviceManager.connectionType == .wireless
            && deviceManager.lastWirelessIP == deviceIP
            && !deviceIP.isEmpty
        let isAlreadyPaired = deviceObj?.isRecognized == true
        let isConnectingSelectedDevice = connectingDeviceKey == activeKey

        if isCurrentlyConnected {
            // Already connected to this specific device
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("Currently Connected")
                        .font(.subheadline.weight(.semibold)).foregroundColor(.green)
                }
                Button(action: { Task { await deviceManager.disconnectWireless() } }) {
                    Label("Disconnect", systemImage: "xmark.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color.red.opacity(0.8))
                        .cornerRadius(8)
                }
                .buttonStyle(.plain)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.06)))

        } else if let cPort = deviceObj?.connectPort,
                  !ADBPairingBrowser.needsRepairing.contains(deviceIP),
                  (deviceObj?.pairingPort == nil || isAlreadyPaired) {
            // Show "Connect Wirelessly" only when the phone's pairing dialog is NOT open.
            // If pairingPort is set, fall through to the pairing form instead.
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    if isConnectingSelectedDevice {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: isAlreadyPaired ? "checkmark.shield.fill" : "wifi")
                            .foregroundColor(isAlreadyPaired ? .green : .blue)
                    }
                    Text(isConnectingSelectedDevice ? "Connecting..." : (isAlreadyPaired ? "Already paired" : "Tap to connect"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(isAlreadyPaired ? .green : .blue)
                }
                Button(action: {
                    let selectedKey = activeKey
                    let selectedDeviceSnapshot = deviceObj
                    connectingDeviceKey = selectedKey
                    Task {
                        let (success, message) = await deviceManager.connectWirelessly(
                            ip: deviceIP,
                            port: String(cPort),
                            hostname: selectedDeviceSnapshot?.hostname
                        )
                        await MainActor.run {
                            connectingDeviceKey = ""
                            if success {
                                // Connection succeeded — clear any repairing flag and remember
                                // the real model name for this stable Bonjour service id.
                                saveCachedDisplayName(deviceManager.deviceName, for: selectedDeviceSnapshot?.serviceName)
                                ADBPairingBrowser.needsRepairing.remove(deviceIP)
                                pairingBrowser.status = .paired
                                onConnected?()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { dismiss() }
                            } else {
                                // Keep the selected row and its saved pairing for transient failures.
                                if let dev = pairingBrowser.discoveredDevices[selectedKey] ?? selectedDeviceSnapshot {
                                    pairingBrowser.discoveredDevices[selectedKey] = dev
                                    selectedDeviceIP = selectedKey
                                    if let port = dev.pairingPort {
                                        visiblePairingPort = String(port)
                                    }
                                }
                                pairingBrowser.recordConnectionResult(success: false, message: message,
                                    deviceKey: selectedKey, ip: deviceIP)
                            }
                        }
                    }
                }) {
                    HStack(spacing: 8) {
                        if !isConnectingSelectedDevice {
                            Image(systemName: "wifi")
                        }
                        Text(isConnectingSelectedDevice ? "Connecting..." : "Connect Wirelessly")
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(isConnectingSelectedDevice ? Color.blue.opacity(0.65) : Color.blue)
                    .cornerRadius(8)
                }
                .buttonStyle(.plain)
                .disabled(isConnectingSelectedDevice)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.blue.opacity(0.06)))

        } else {
            let isPairingThisDevice = pairingDeviceKey == activeKey
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Pairing Port").font(.subheadline.weight(.medium))
                        TextField("e.g. 41583", text: $visiblePairingPort)
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospacedDigit())
                            .disabled(isPairingThisDevice)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("6-Digit Code").font(.subheadline.weight(.medium))
                        TextField("000000", text: $autoPairingCode)
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospacedDigit())
                            .disabled(isPairingThisDevice)
                    }
                }
                Button(action: pairWithAutoDiscovery) {
                    HStack(spacing: 8) {
                        if isPairingThisDevice {
                            ProgressView()
                                .controlSize(.small)
                            Text("Pairing...")
                        } else {
                            Image(systemName: "link")
                            Text("Pair & Connect")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background((autoPairingCode.count == 6 && !visiblePairingPort.isEmpty && !isPairingThisDevice) ? Color.blue : Color.gray)
                    .cornerRadius(8)
                }
                .buttonStyle(.plain)
                .disabled(autoPairingCode.count != 6 || visiblePairingPort.isEmpty || isPairingThisDevice)
                
                if visiblePairingPort.isEmpty {
                    Text("Enter the pairing port and code shown on your phone's 'Pair device' screen")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor.controlBackgroundColor)))
            .onAppear {
                if visiblePairingPort.isEmpty,
                   let port = pairingBrowser.discoveredDevices[activeKey]?.pairingPort {
                    visiblePairingPort = String(port)
                }
            }
            .onChange(of: pairingBrowser.discoveredDevices[activeKey]?.pairingPort) { newPort in
                if let port = newPort {
                    visiblePairingPort = String(port)
                } else {
                    visiblePairingPort = ""
                }
            }
        }
    }

    /// Rich info card. Symmetric for both active-WiFi and active-USB scenarios.
    /// Always shows the full connection details for the active device, plus
    /// a "switch" row for any other available device.
    @ViewBuilder
    private var connectedBanner: some View {
        let isWirelessActive = deviceManager.connectionType == .wireless
        let isUSBActive      = deviceManager.connectionType == .usb
        let wirelessDevices  = deviceManager.availableDevices.filter { $0.isWireless }

        let usbDevices = deviceManager.availableDevices.filter { !$0.isWireless }

        VStack(spacing: 16) {

            // ── Primary connection status card ────────────────────────────────
            if isWirelessActive {
                // WiFi is active → full green WiFi card
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(Color.green.opacity(0.15)).frame(width: 52, height: 52)
                            Image(systemName: "wifi")
                                .font(.system(size: 22, weight: .semibold)).foregroundColor(.green)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("Connected").font(.headline)
                                Text("WiFi")
                                    .font(.caption.weight(.semibold)).foregroundColor(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.green))
                            }
                            Text(deviceManager.deviceName)
                                .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        // Disconnect link — subtle, inside the card
                        Button(action: { Task { await deviceManager.disconnectWireless() } }) {
                            Text("Disconnect")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.red.opacity(0.8))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Color.red.opacity(0.1))
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(16)
                }
                .background(
                    RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.07))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.18), lineWidth: 1))
                )

                // WiFi detail grid
                VStack(spacing: 1) {
                    infoRow(icon: "network", label: "IP Address",
                            value: deviceManager.lastWirelessIP.isEmpty ? "Unknown" : deviceManager.lastWirelessIP,
                            valueFont: .system(.subheadline, design: .monospaced))
                    Divider().padding(.horizontal, 16)
                    infoRow(icon: "memorychip", label: "Device", value: deviceManager.deviceName)
                    if let info = deviceManager.storageStats["/storage/emulated/0"] {
                        Divider().padding(.horizontal, 16)
                        infoRow(icon: "internaldrive", label: "Internal Storage", value: info.usedText)
                    }
                    if let sdPath = deviceManager.sdCardPath, let sdInfo = deviceManager.storageStats[sdPath] {
                        Divider().padding(.horizontal, 16)
                        infoRow(icon: "sdcard", label: "SD Card", value: sdInfo.usedText)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor.controlBackgroundColor)))
                .clipShape(RoundedRectangle(cornerRadius: 10))

            } else if isUSBActive {
                // USB is active → full blue USB card
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(Color.blue.opacity(0.15)).frame(width: 52, height: 52)
                            Image(systemName: "cable.connector")
                                .font(.system(size: 22, weight: .semibold)).foregroundColor(.blue)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("Connected").font(.headline)
                                Text("USB")
                                    .font(.caption.weight(.semibold)).foregroundColor(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.blue))
                            }
                            Text(deviceManager.deviceName)
                                .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Circle().fill(Color.blue).frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Color.blue.opacity(0.4), lineWidth: 3).scaleEffect(1.6))
                    }
                    .padding(16)
                }
                .background(
                    RoundedRectangle(cornerRadius: 12).fill(Color.blue.opacity(0.07))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.blue.opacity(0.18), lineWidth: 1))
                )

                // USB detail grid
                VStack(spacing: 1) {
                    infoRow(icon: "memorychip", label: "Device", value: deviceManager.deviceName)
                    if let info = deviceManager.storageStats["/storage/emulated/0"] {
                        Divider().padding(.horizontal, 16)
                        infoRow(icon: "internaldrive", label: "Internal Storage", value: info.usedText)
                    }
                    if let sdPath = deviceManager.sdCardPath, let sdInfo = deviceManager.storageStats[sdPath] {
                        Divider().padding(.horizontal, 16)
                        infoRow(icon: "sdcard", label: "SD Card", value: sdInfo.usedText)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor.controlBackgroundColor)))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            // ── Other available devices (unified — USB + WiFi) ────────────────
            // Show ALL connected devices except the active one, with appropriate icons.
            // Also exclude wireless devices that resolve to the same IP as the
            // active connection (the same device can appear with both an IP:port
            // serial and an mDNS serial like "adb-XXXX._adb-tls-connect._tcp").
            let activeIP: String? = {
                if deviceManager.connectionType == .wireless {
                    let wip = deviceManager.lastWirelessIP
                    if !wip.isEmpty { return wip }
                    if let serial = ADBManager.activeDeviceSerial,
                       serial.contains(":"), serial.contains(".") {
                        return serial.components(separatedBy: ":").first
                    }
                }
                return nil
            }()
            let otherDevices: [ADBManager.ConnectedDevice] = {
                let filtered = deviceManager.availableDevices.filter { dev in
                    guard dev.serial != ADBManager.activeDeviceSerial else { return false }
                    
                    // Exclude wireless devices that are the same as the active device
                    if dev.isWireless {
                        // Check if active device has the same hardware serial
                        let activeIsWireless = deviceManager.availableDevices.first(where: { $0.serial == ADBManager.activeDeviceSerial })?.isWireless == true
                        if activeIsWireless,
                           let activeHw = deviceManager.availableDevices.first(where: { $0.serial == ADBManager.activeDeviceSerial })?.derivedHardwareSerial,
                           let devHw = dev.derivedHardwareSerial,
                           activeHw == devHw {
                            return false
                        }
                        
                        // Fallback IP matching if hardware serial is missing
                        if let activeIP = activeIP {
                            if let devIP = dev.ipAddress, devIP == activeIP { return false }
                            if dev.ipAddress == nil && dev.displayName == deviceManager.deviceName {
                                return false
                            }
                        }
                    }
                    return true
                }
                
                // Deduplicate remaining other devices:
                // If same device (same non-nil derivedHardwareSerial OR same wireless displayName)
                // has multiple wireless connections, we only keep one wireless entry in this UI section.
                var seenWirelessSerials = Set<String>()
                var seenWirelessNames = Set<String>()
                var unique = [ADBManager.ConnectedDevice]()
                for dev in filtered {
                    if dev.isWireless {
                        // 1. Try matching by derived hardware serial
                        let hw = dev.derivedHardwareSerial
                        if let hw = hw, !hw.isEmpty {
                            if seenWirelessSerials.contains(hw) {
                                continue
                            }
                            seenWirelessSerials.insert(hw)
                        }
                        
                        // 2. Also match by displayName to catch cases where hardware serial resolution flaked
                        let cleanName = dev.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanName.isEmpty && cleanName != "No Device" && !cleanName.contains("Unauthorized") && !cleanName.contains("Offline") {
                            if seenWirelessNames.contains(cleanName) {
                                continue
                            }
                            seenWirelessNames.insert(cleanName)
                        }
                    }
                    unique.append(dev)
                }
                return unique
            }()
            if !otherDevices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "rectangle.stack").font(.system(size: 12)).foregroundColor(.secondary)
                        Text("Other available devices").font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.top, 12)
                    ForEach(otherDevices, id: \.serial) { dev in
                        let devIsWireless = dev.isWireless
                        let devColor: Color = devIsWireless ? .green : .blue
                        let devIcon = devIsWireless ? "wifi" : "cable.connector"
                        let secondaryText: String = {
                            if let ip = dev.ipAddress, !ip.isEmpty {
                                return ip
                            }
                            return devIsWireless ? "Wireless Debugging" : "USB Device"
                        }()
                        Button(action: {
                            deviceManager.switchToDevice(dev)
                            dismiss()
                        }) {
                            HStack(spacing: 12) {
                                ZStack {
                                    Circle().fill(devColor.opacity(0.1)).frame(width: 36, height: 36)
                                    Image(systemName: devIcon)
                                        .font(.system(size: 15, weight: .medium)).foregroundColor(devColor)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.displayName).font(.subheadline.weight(.medium))
                                    Text(secondaryText)
                                        .font(.caption).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text("Switch").font(.caption.weight(.semibold)).foregroundColor(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Capsule().fill(devColor))
                            }
                            .padding(.horizontal, 16).padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 10).fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.15), lineWidth: 1))
                )
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

        }
        .padding(.top, 4)
    }


    /// Reusable detail row for the connection info grid.
    private func infoRow(icon: String, label: String, value: String,
                         valueFont: Font = .subheadline) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .frame(width: 20)

            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)

            Spacer()

            Text(value)
                .font(valueFont.weight(.medium))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var autoDiscoveryStatusView: some View {
        if !pairingDeviceKey.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Pairing with device...")
                    .font(.subheadline)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.1)))
        } else {
            switch pairingBrowser.status {
            case .idle, .searching:
                EmptyView()
            case .deviceFound:
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Device found! Ready to pair.")
                        .font(.subheadline)
                        .foregroundColor(.green)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.1)))
            case .pairing:
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                    Text("Pairing with device...")
                        .font(.subheadline)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.1)))
            case .paired:
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Paired & Connected!")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.green)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.1)))
            case .failed(let message):
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(message)
                            .font(.subheadline)
                            .foregroundColor(.orange)
                    }
                    if shouldShowPairingRecoveryGuide(for: message) {
                        pairingRecoveryGuide
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
            }
        }
    }
    
    private var wifiSetupPopup: some View {
        VStack(spacing: 20) {
            Image(systemName: "wifi")
                .font(.system(size: 36))
                .foregroundColor(.blue)
                .padding(.top, 8)
            
            Text("Before You Start")
                .font(.title3.weight(.bold))
            
            Text("Make sure you've done these on your Android phone:")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            
            VStack(alignment: .leading, spacing: 10) {
                setupStepRow(number: 1, text: "Go to Settings → Developer Options")
                setupStepRow(number: 2, text: "Enable Wireless Debugging")
                setupStepRow(number: 3, text: "Tap 'Pair device with pairing code'")
                setupStepRow(number: 4, text: "Keep the pairing dialog open on your phone")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(NSColor.controlBackgroundColor))
            )
            
            Text("Both devices must be on the same WiFi network")
                .font(.caption)
                .foregroundColor(.orange)
            
            Button(action: {
                hasSeenWifiSetup = true
                showSetupPopup = false
            }) {
                Text("Got it, let's connect")
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.blue)
                    .cornerRadius(10)
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .frame(width: 380)
    }
    
    private func setupStepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.blue))
            Text(text)
                .font(.subheadline)
                .foregroundColor(.primary)
        }
    }

    @ViewBuilder
    private var pairingStepsHint: some View {
        if hidePairingSteps {
            Button(action: { hidePairingSteps = false }) {
                HStack(spacing: 4) {
                    Image(systemName: "questionmark.circle")
                    Text("Show setup steps")
                }
                .font(.caption)
                .foregroundColor(.blue)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("On your phone:")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    stepRow("Settings → Developer Options")
                    stepRow("Turn on Wireless Debugging")
                    stepRow("Tap 'Pair device with pairing code'")
                }
                Button(action: { hidePairingSteps = true }) {
                    Text("Got it, don't show again")
                        .font(.caption)
                        .foregroundColor(.blue)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.blue.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.blue.opacity(0.12), lineWidth: 1)
                    )
            )
        }
    }
    
    private func qrStepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("\(number)")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundColor(.white)
                .frame(width: 16, height: 16)
                .background(
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color.blue, Color.blue.opacity(0.75)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
            
            Text(text)
                .font(.caption)
                .foregroundColor(.primary.opacity(0.85))
        }
    }
    
    private func stepRow(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.bold))
                .foregroundColor(.blue.opacity(0.6))
            Text(text)
                .font(.subheadline)
                .foregroundColor(.primary)
        }
    }
    
    // MARK: - Auto-Discovery Logic
    
    private func startAutoDiscovery() {
        deviceManager.cancelWirelessReconnectHunt()
        autoPairingCode = ""
        visiblePairingPort = ""
        selectedDeviceIP = ""
        pairingBrowser.stopBrowsing()
        // Start discovering _adb-tls-pairing._tcp and _adb-tls-connect._tcp
        pairingBrowser.startBrowsing()
    }
    
    private func pairWithAutoDiscovery() {
        guard !selectedDeviceIP.isEmpty, !visiblePairingPort.isEmpty, !autoPairingCode.isEmpty else { return }
        
        // Primary lookup by key, fallback by matching pairing port (key can rotate
        // when the user re-opens the pairing dialog on the phone).
        var device: DiscoveredDevice? = pairingBrowser.discoveredDevices[selectedDeviceIP]
        if device == nil {
            for (key, d) in pairingBrowser.discoveredDevices {
                if d.pairingPort.map({ String($0) == visiblePairingPort }) == true {
                    device = d
                    selectedDeviceIP = key
                    break
                }
            }
        }

        guard let device = device else {
            pairingBrowser.status = .failed("Device not found. Make sure 'Pair device with pairing code' is still open on your phone, then tap 'Search Again'.")
            return
        }
        
        AppLogger.log("📶 [PairAutoDiscovery] device=\(device.ip) port=\(visiblePairingPort)")
        deviceManager.cancelWirelessReconnectHunt()
        pairingDeviceKey = selectedDeviceIP
        pairingBrowser.pausePolling()
        ADBPairingBrowser.isPairingActive = true
        
        Task {
            defer {
                Task { @MainActor in
                    pairingDeviceKey = ""
                    ADBPairingBrowser.isPairingActive = false
                    pairingBrowser.resumePolling()
                }
            }
            
            let (pairSuccess, pairMessage) = await ADBManager.pairDevice(
                ip: device.ip,
                port: visiblePairingPort,
                code: autoPairingCode
            )
            AppLogger.log("📶 [PairAutoDiscovery] pair \(pairSuccess ? "✅" : "❌") — \(pairMessage)", level: pairSuccess ? .info : .warning)
            
            guard pairSuccess else {
                await MainActor.run {
                    pairingBrowser.status = .failed(pairMessage)
                }
                return
            }
            
            await MainActor.run {
                ADBPairingBrowser.needsRepairing.remove(device.ip)
                pairingBrowser.discoveredDevices[selectedDeviceIP]?.verifiedPaired = true
            }
            
            // Build list of connect ports to try.
            var fallbackPorts: [String] = []
            if let currentKnown = pairingBrowser.discoveredDevices[selectedDeviceIP]?.connectPort {
                let s = String(currentKnown)
                if !fallbackPorts.contains(s) { fallbackPorts.append(s) }
            }
            if fallbackPorts.isEmpty,
               let resolvedConnectPort = await waitForConnectPort(ip: device.ip, hostname: device.hostname) {
                fallbackPorts.append(String(resolvedConnectPort))
            }
            if device.hostname == nil, !fallbackPorts.contains("5555") { fallbackPorts.append("5555") }
            
            AppLogger.log("📶 [PairAutoDiscovery] connect ports=\(fallbackPorts)")
            
            for tryPort in fallbackPorts {
                let (s, _) = await deviceManager.connectWirelessly(
                    ip: device.ip,
                    port: tryPort,
                    hostname: device.hostname
                )
                if s {
                    await MainActor.run {
                        saveCachedDisplayName(deviceManager.deviceName, for: device.serviceName)
                        pairingBrowser.status = .paired
                        onConnected?()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            dismiss()
                        }
                    }
                    return
                }
            }
            
            // Paired but connection failed on all ports.
            await MainActor.run {
                pairingBrowser.status = .failed("Paired, but connection could not be established. Verify the current connect port in Wireless Debugging and tap Connect.")
            }
        }
    }



    /// Waits briefly for `_adb-tls-connect._tcp` to appear after successful pairing.
    /// Returns discovered connect port for this device, or nil if not seen.
    private func waitForConnectPort(ip: String, hostname: String?) async -> UInt16? {
        let adbPath = ADBManager.getADBPath()
        guard !adbPath.isEmpty else { return nil }

        for _ in 1...20 {
            let (code, output, _) = await ADBManager.mdnsServicesWithRecovery(allowRecovery: false)
            if code == 0 {
                for line in output.split(separator: "\n") {
                    let str = String(line)
                    guard str.contains("_adb-tls-connect._tcp") else { continue }
                    let parts = str.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
                    let lineHost = parts.last.flatMap { $0.hasSuffix(".local") ? $0 : nil }
                    guard let ipPortString = parts.first(where: { part in
                        let comps = part.split(separator: ":")
                        return comps.count >= 2 && UInt16(comps.last ?? "") != nil
                    }) else { continue }
                    let comps = ipPortString.split(separator: ":")
                    guard let last = comps.last, let port = UInt16(last) else { continue }
                    let lineIP = comps.dropLast().joined(separator: ":")
                    let hostMatch = (hostname != nil && lineHost == hostname)
                    let ipMatch = lineIP == ip
                    if hostMatch || ipMatch {
                        return port
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 750_000_000)
        }
        return nil
    }
    
    // MARK: - Manual Tab
    
    private var manualTab: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Instructions
                VStack(alignment: .leading, spacing: 12) {
                    Text("Setup Instructions")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.secondary)
                    
                    stepRow(number: 1, text: "Open Settings → Developer Options on your phone")
                    stepRow(number: 2, text: "Enable Wireless Debugging")
                    stepRow(number: 3, text: "Tap Pair device with pairing code")
                    stepRow(number: 4, text: "Enter the IP, port, and pairing code shown below")
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(NSColor.controlBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
                        )
                )
                
                // Input fields
                manualInputFields
                
                // Status message
                if !statusMessage.isEmpty {
                    statusBanner
                }
                
                // Action buttons
                manualActionButtons
            }
            .padding(24)
        }
    }
    
    // MARK: - Manual Input Fields
    
    private var manualInputFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("IP Address")
                    .font(.subheadline.weight(.medium))
                TextField("e.g. 192.168.1.100", text: $ipAddress)
                    .textFieldStyle(.roundedBorder)
                Text("Find this on your phone in Wireless Debugging.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Connection Port")
                    .font(.subheadline.weight(.medium))
                TextField("e.g. 41235", text: $connectPort)
                    .textFieldStyle(.roundedBorder)
                Text("Use the port shown in Wireless Debugging under IP address & Port (not the pairing screen).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if !showConnectOnly {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pairing Port")
                            .font(.subheadline.weight(.medium))
                        TextField("e.g. 37215", text: $pairingPort)
                            .textFieldStyle(.roundedBorder)
                        Text("Shown on 'Pair device with pairing code' screen e.g.(xxx.xxx.x.xx:37215)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Pairing Code")
                            .font(.subheadline.weight(.medium))
                        TextField("e.g. 482604", text: $pairingCode)
                            .textFieldStyle(.roundedBorder)
                        Text("Enter the 6-digit code from 'Pair device with pairing code'.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Toggle(isOn: $showConnectOnly) {
                Text("Already paired — just connect")
                    .font(.subheadline)
            }
            .toggleStyle(.checkbox)
        }
    }
    
    // MARK: - Status Banner
    
    private var statusBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if isPairing {
                    ProgressView()
                        .scaleEffect(0.7)
                } else {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundColor(isError ? .orange : .green)
                }

                Text(statusMessage)
                    .font(.subheadline)
                    .foregroundColor(isError ? .orange : (isSuccess ? .green : .primary))

                Spacer()
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isError ? Color.orange.opacity(0.1) : (isSuccess ? Color.green.opacity(0.1) : Color.blue.opacity(0.1)))
            )
            if isError && shouldShowPairingRecoveryGuide(for: statusMessage) {
                pairingRecoveryGuide
            }
        }
    }
    
    // MARK: - Manual Action Buttons
    
    private var manualActionButtons: some View {
        HStack {
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            
            Spacer()
            
            if deviceManager.connectionType == .wireless {
                Button(action: {
                    Task { await deviceManager.disconnectWireless() }
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi.slash")
                        Text("Disconnect")
                    }
                }
                .tint(.red)
            }
            
            Button(action: performManualConnection) {
                HStack(spacing: 6) {
                    if isPairing {
                        ProgressView()
                            .scaleEffect(0.6)
                    } else {
                        Image(systemName: "wifi")
                    }
                    Text(showConnectOnly ? "Connect" : "Pair & Connect")
                }
                .frame(minWidth: 120)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isPairing || !isManualInputValid)
            .keyboardShortcut(.defaultAction)
        }
    }
    
    // MARK: - Helper Methods
    
    private func stepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.blue))
            
            Text(text)
                .font(.subheadline)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    
    private var isManualInputValid: Bool {
        if ipAddress.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if connectPort.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if !showConnectOnly {
            if pairingPort.trimmingCharacters(in: .whitespaces).isEmpty { return false }
            if pairingCode.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        }
        return true
    }
    
    private func performManualConnection() {
        let ip = ipAddress.trimmingCharacters(in: .whitespaces)
        let cPort = connectPort.trimmingCharacters(in: .whitespaces)
        
        isPairing = true
        isError = false
        isSuccess = false
        statusMessage = showConnectOnly ? "Connecting..." : "Pairing..."
        
        Task {
            let (success, message): (Bool, String)
            
            if showConnectOnly {
                (success, message) = await deviceManager.connectWirelessly(ip: ip, port: cPort)
            } else {
                let pPort = pairingPort.trimmingCharacters(in: .whitespaces)
                let code = pairingCode.trimmingCharacters(in: .whitespaces)
                (success, message) = await deviceManager.pairAndConnect(
                    ip: ip,
                    pairingPort: pPort,
                    pairingCode: code,
                    connectPort: cPort
                )
            }
            
            await MainActor.run {
                isPairing = false
                statusMessage = message
                isError = !success
                isSuccess = success
                
                if success {
                    onConnected?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        dismiss()
                    }
                }
            }
        }
    }
}
