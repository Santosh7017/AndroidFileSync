import SwiftUI
import AppKit
import QuickShareCore

struct QuickShareTransferView: View {
    let item: QuickShareTransferItem
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: directionIcon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(statusColor)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.fileName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("· \(item.snapshot.peerName)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Text(item.statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusTextColor)
                        .lineLimit(2)
                }

                Spacer()

                if let pin = item.snapshot.pinCode,
                   !item.isComplete,
                   item.snapshot.phase == .awaitingConsent || item.snapshot.phase == .handshaking {
                    Text("PIN \(pin)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }

                if !item.isComplete {
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel transfer")
                } else if item.snapshot.phase == .completed && !item.snapshot.savedURLs.isEmpty {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(item.snapshot.savedURLs)
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if !item.isComplete && item.snapshot.phase == .transferring {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: item.progress)
                        .progressViewStyle(.linear)
                    HStack {
                        Text("\(formatBytes(item.bytesTransferred)) of \(formatBytes(item.totalBytes))")
                        Spacer()
                        Text("\(item.progressPercentage)%")
                    }
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            } else if item.snapshot.phase == .awaitingConsent || item.snapshot.phase == .finalizing || item.snapshot.phase == .connecting || item.snapshot.phase == .handshaking {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))
    }

    private var directionIcon: String {
        switch item.snapshot.phase {
        case .completed:
            return "checkmark.circle.fill"
        case .rejected:
            return "nosign"
        case .cancelled:
            return "slash.circle"
        case .failed:
            return "exclamationmark.triangle.fill"
        default:
            return item.snapshot.role == .inbound ? "arrow.down.circle.fill" : "arrow.up.circle.fill"
        }
    }

    private var statusColor: Color {
        switch item.snapshot.phase {
        case .completed: return .green
        case .rejected, .cancelled: return .secondary
        case .failed: return .red
        default: return item.snapshot.role == .inbound ? .blue : .teal
        }
    }

    private var statusTextColor: Color {
        switch item.snapshot.phase {
        case .failed: return .red
        case .completed: return .green
        default: return .secondary
        }
    }
}
