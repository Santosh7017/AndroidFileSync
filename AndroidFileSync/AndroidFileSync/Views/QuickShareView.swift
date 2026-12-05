import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers
import QuickShareCore

/// Standalone Quick Share workspace usable with or without an ADB connection.
struct QuickShareView: View {
    @ObservedObject var quickShareManager: QuickShareManager
    @ObservedObject private var settings: QuickShareSettings

    @State private var showSettingsPopover = false
    @State private var showReportIssuePopover = false
    @State private var isDropTargeted = false

    init(quickShareManager: QuickShareManager) {
        self.quickShareManager = quickShareManager
        self._settings = ObservedObject(wrappedValue: quickShareManager.settings)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerBanner
                receiveStatusCard
                sendSection
                transfersSection
            }
            .padding(20)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .navigationTitle("Quick Share")
        .navigationSubtitle(receiveSubtitle)
        .onAppear {
            quickShareManager.beginViewDiscovery()
        }
        .onDisappear {
            quickShareManager.endViewDiscovery()
        }
        .alert("Quick Share", isPresented: Binding(
            get: { quickShareManager.errorAlertMessage != nil },
            set: { if !$0 { quickShareManager.errorAlertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                quickShareManager.errorAlertMessage = nil
            }
        } message: {
            Text(quickShareManager.errorAlertMessage ?? "")
        }
    }

    // MARK: - Header & Settings

    private var headerBanner: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: [.teal.opacity(0.18), .blue.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.teal)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 3) {
                Text("Quick Share")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                Text("Transfer regular files over your shared Wi-Fi LAN without ADB, USB cables, or a companion app.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showReportIssuePopover.toggle()
            } label: {
                Label("Report Issue", systemImage: "exclamationmark.bubble")
            }
            .buttonStyle(.bordered)
            .popover(isPresented: $showReportIssuePopover, arrowEdge: .bottom) {
                ReportIssuePopoverView(diagnosticsControl: DiagnosticsControl.shared)
            }

            Button {
                showSettingsPopover.toggle()
            } label: {
                Label("Preferences", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.bordered)
            .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                preferencesPopover
            }
        }
    }

    private var receiveStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 2) {
                    Text(receiveTitle)
                        .font(.system(size: 13, weight: .semibold))
                    Text("Visible to nearby Android devices on the same Wi-Fi LAN while enabled. Incoming transfers always ask for your confirmation.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if quickShareManager.isReceivingActive {
                        Text("Select this receiver name in Android Quick Share. Your Mac's AirDrop name may appear separately.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Toggle("Receive Files", isOn: Binding(
                    get: { settings.isReceiveEnabled },
                    set: { quickShareManager.setReceiveEnabled($0) }
                ))
                .toggleStyle(.switch)
            }

            if case .failed(let message) = quickShareManager.advertiserState {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Spacer()
                    if message.lowercased().contains("local network") || message.lowercased().contains("permission") {
                        Button("Local Network Settings") {
                            quickShareManager.openLocalNetworkSettings()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                    }
                    Button("Retry") {
                        quickShareManager.retryReceiver()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
                .padding(8)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }

    // MARK: - Send Section

    private var sendSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Send to Android")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    pickLocalFiles()
                } label: {
                    Label("Choose Files…", systemImage: "plus.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !quickShareManager.stagedFiles.isEmpty {
                    Button("Clear") {
                        quickShareManager.clearStagedFiles()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                }
            }

            stagedDropArea

            if let errorMsg = quickShareManager.stagingErrorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMsg)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("Dismiss") {
                        quickShareManager.stagingErrorMessage = nil
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(alignment: .top, spacing: 14) {
                nearbyDevicesPanel
                    .frame(maxWidth: .infinity)
                qrSendPanel
                    .frame(width: 280)
            }
        }
        .padding(14)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }

    private var stagedDropArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if quickShareManager.stagedFiles.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.up.doc")
                        .font(.system(size: 22))
                        .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                    Text("Drop regular files here or click Choose Files…")
                        .font(.system(size: 12, weight: .medium))
                    Text("Multiple files supported. Folders are not supported yet.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            } else {
                HStack {
                    Text("\(quickShareManager.stagedFiles.count) file\(quickShareManager.stagedFiles.count == 1 ? "" : "s") ready")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: quickShareManager.stagedTotalBytes, countStyle: .file))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickShareManager.stagedFiles) { file in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.accentColor)
                                Text(file.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 180, alignment: .leading)
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Button {
                                    quickShareManager.removeStagedFile(file)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color(NSColor.windowBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.08)))
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.primary.opacity(0.1),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 1.5 : 1, dash: [5])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            collectDroppedURLs(from: providers) { urls in
                quickShareManager.stageOutgoingFiles(urls)
            }
            return true
        }
    }

    private var nearbyDevicesPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Nearby Receivers")
                    .font(.system(size: 12, weight: .semibold))
                if quickShareManager.isScanning {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer()
                Button {
                    quickShareManager.refreshDiscovery()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("Retry Quick Share receiving and discovery")
            }

            if let scannerError = quickShareManager.scannerError {
                HStack(alignment: .top) {
                    Text(scannerError)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Local Network Settings") {
                        quickShareManager.openLocalNetworkSettings()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
            }

            if quickShareManager.discoveredPeers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No active Quick Share receivers seen on this LAN yet.")
                        .font(.system(size: 12, weight: .medium))
                    Text("Android only advertises over LAN when its receiver is active or after scanning the QR code on the right.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.windowBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            } else {
                VStack(spacing: 8) {
                    ForEach(quickShareManager.discoveredPeers) { peer in
                        QuickShareDeviceRow(
                            peer: peer,
                            canSend: !quickShareManager.stagedFiles.isEmpty,
                            onSend: {
                                quickShareManager.sendStagedFiles(to: peer)
                            }
                        )
                    }
                }
            }
        }
    }

    private var qrSendPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "qrcode")
                    .foregroundStyle(.teal)
                Text("Samsung / QR Send")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }

            switch quickShareManager.qrState {
            case .inactive, .finished, .cancelled, .failed:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Stage files above, then show a one-time QR code to wake Quick Share discovery on your Samsung phone.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("Note: Hidden-visibility QR receivers remain gated until verified; keep device visibility public/nearby when scanning.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button {
                        quickShareManager.generateQRCodeForStagedFiles()
                    } label: {
                        Label("Show Quick Share QR", systemImage: "qrcode")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(quickShareManager.stagedFiles.isEmpty)
                }

            case .awaitingMatchingReceiver(_, let url):
                VStack(spacing: 8) {
                    QuickShareQRCodeImageView(urlString: url)
                        .frame(width: 170, height: 170)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)

                    Text("Scan with your phone's Camera or Quick Share scanner")
                        .font(.system(size: 11, weight: .medium))
                        .multilineTextAlignment(.center)

                    HStack(spacing: 8) {
                        Button("Regenerate") {
                            quickShareManager.generateQRCodeForStagedFiles()
                        }
                        .controlSize(.small)
                        Button("Cancel", role: .cancel) {
                            quickShareManager.cancelQRCode()
                        }
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)

            case .matched(_, let peerName):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting to \(peerName)…")
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(12)
        .background(Color(NSColor.windowBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
    }

    // MARK: - Transfers Section

    private var transfersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Quick Share Activity")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if quickShareManager.transferItems.contains(where: \.isComplete) {
                    Button("Clear History") {
                        quickShareManager.clearCompletedHistory()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                }
            }

            if quickShareManager.transferItems.isEmpty {
                Text("No Quick Share transfers yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            } else {
                VStack(spacing: 8) {
                    ForEach(quickShareManager.transferItems) { item in
                        QuickShareTransferView(item: item) {
                            quickShareManager.cancelTransfer(sessionID: item.id)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Preferences Popover

    private var preferencesPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Quick Share Preferences")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Quick Share Receiver Name")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField(settings.defaultDeviceName, text: Binding(
                    get: { settings.customDeviceName },
                    set: { quickShareManager.updateDeviceName($0) }
                ))
                .textFieldStyle(.roundedBorder)
                Text("Shown on Android as “\(settings.effectiveDeviceName)”")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !settings.customDeviceName.isEmpty {
                    Button("Use Default Name") {
                        quickShareManager.updateDeviceName("")
                    }
                    .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Save Received Files To")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack {
                    Text(settings.saveDirectoryDisplayName)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") {
                        pickSaveDirectory()
                    }
                    .controlSize(.small)
                    if !settings.saveDirectoryPath.isEmpty {
                        Button("Reset") {
                            quickShareManager.resetSaveDirectoryToDownloads()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Toggle("System Notifications", isOn: Binding(
                get: { settings.notificationsEnabled },
                set: { quickShareManager.setNotificationsEnabled($0) }
            ))
            .font(.system(size: 12))
        }
        .padding(16)
        .frame(width: 300)
    }

    // MARK: - Actions & Helpers

    private func pickLocalFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = "Choose Files for Quick Share"
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            quickShareManager.stageOutgoingFiles(panel.urls)
        }
    }

    private func pickSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Choose Quick Share Save Folder"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            quickShareManager.updateSaveDirectory(url)
        }
    }

    private func collectDroppedURLs(from providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
        let lock = NSLock()
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            lock.lock()
            let snapshot = urls
            lock.unlock()
            Task { @MainActor in
                completion(snapshot)
            }
        }
    }

    private var statusDotColor: Color {
        switch quickShareManager.advertiserState {
        case .advertising: return .green
        case .starting, .stopping: return .orange
        case .failed: return .red
        case .disabled: return .gray
        }
    }

    private var receiveTitle: String {
        switch quickShareManager.advertiserState {
        case .advertising:
            return "Receiving as \"\(settings.effectiveDeviceName)\""
        case .starting:
            return "Starting Quick Share receiver…"
        case .stopping:
            return "Stopping Quick Share receiver…"
        case .failed:
            return "Quick Share receiver unavailable"
        case .disabled:
            return "Quick Share receiving is turned off"
        }
    }

    private var receiveSubtitle: String {
        switch quickShareManager.advertiserState {
        case .advertising:
            return "Visible as \"\(settings.effectiveDeviceName)\" on Wi-Fi LAN"
        case .disabled:
            return "Receiving off"
        case .starting:
            return "Starting receiver…"
        case .stopping:
            return "Stopping receiver…"
        case .failed:
            return "Receiver error"
        }
    }
}

private struct QuickShareQRCodeImageView: View {
    let urlString: String

    var body: some View {
        if let nsImage = renderQRImage(for: urlString) {
            Image(nsImage: nsImage)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .font(.system(size: 80))
                .foregroundStyle(.secondary)
        }
    }

    private func renderQRImage(for text: String) -> NSImage? {
        guard let data = text.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "L"
        guard let outputImage = filter.outputImage else { return nil }

        let scale = 10.0
        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: transformed.extent.width, height: transformed.extent.height))
    }
}
