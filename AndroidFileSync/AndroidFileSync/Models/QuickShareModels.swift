import Foundation
import QuickShareCore

struct QuickShareStagedFile: Identifiable, Equatable {
    var id: String { url.path }
    let url: URL
    let name: String
    let size: Int64
    let mimeType: String
}

/// App-layer view model for an active or recent Quick Share transfer, conforming to shared `TransferProgressProtocol`.
struct QuickShareTransferItem: Identifiable, Equatable, TransferProgressProtocol {
    let snapshot: QuickShareTransferSnapshot
    let bytesPerSecond: Double

    var id: UUID { snapshot.sessionID }

    var fileName: String {
        let count = snapshot.attachments.count
        if count == 0 {
            return snapshot.role == .inbound ? "Incoming Quick Share" : "Outgoing Quick Share"
        }
        if count == 1, let first = snapshot.attachments.first {
            return first.fileName
        }
        return "\(count) files"
    }

    var bytesTransferred: UInt64 {
        UInt64(max(0, snapshot.bytesTransferred))
    }

    var totalBytes: UInt64 {
        UInt64(max(0, snapshot.totalBytes))
    }

    var progress: Double {
        if snapshot.phase == .completed { return 1.0 }
        guard totalBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytes)))
    }

    var progressPercentage: Int {
        Int((progress * 100.0).rounded())
    }

    var speedText: String {
        guard snapshot.phase == .transferring, bytesPerSecond >= 1 else {
            return statusText
        }
        return "\(formatBytes(UInt64(bytesPerSecond)))/s"
    }

    var isComplete: Bool {
        snapshot.phase.isTerminal
    }

    var error: String? {
        guard snapshot.phase == .failed || snapshot.phase == .rejected else { return nil }
        return snapshot.errorMessage
    }

    var statusText: String {
        switch snapshot.phase {
        case .connecting:
            return "Connecting…"
        case .handshaking:
            return "Securing connection…"
        case .awaitingConsent:
            return snapshot.role == .inbound
                ? "Waiting for your approval…"
                : "Waiting for acceptance on \(snapshot.peerName)…"
        case .transferring:
            let filePart: String
            if snapshot.attachments.count > 1, let currentName = snapshot.currentFileName {
                filePart = "\(snapshot.currentFileIndex)/\(snapshot.attachments.count): \(currentName)"
            } else {
                filePart = snapshot.currentFileName ?? "Transferring…"
            }
            if bytesPerSecond >= 1 {
                return "\(filePart) · \(formatBytes(UInt64(bytesPerSecond)))/s"
            }
            return filePart
        case .finalizing:
            return snapshot.role == .inbound ? "Saving files…" : "Finishing protocol…"
        case .completed:
            return snapshot.role == .inbound ? "Received" : "Sent to \(snapshot.peerName)"
        case .rejected:
            return snapshot.role == .inbound ? "Declined" : "Declined by \(snapshot.peerName)"
        case .cancelled:
            return "Canceled"
        case .failed:
            return snapshot.errorMessage ?? "Failed"
        }
    }
}
