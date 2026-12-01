import SwiftUI
import QuickShareCore

struct QuickShareDeviceRow: View {
    let peer: QuickSharePeer
    let canSend: Bool
    let onSend: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(peer.matchedByQRToken ? Color.green.opacity(0.14) : Color.accentColor.opacity(0.1))
                Image(systemName: peer.deviceType.systemImageName)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(peer.matchedByQRToken ? .green : Color.accentColor)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(peer.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if peer.vendorID == .samsung {
                        Text("Samsung")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                    if peer.matchedByQRToken {
                        Text("QR Matched")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                Text("\(peer.deviceType.label) · Wi-Fi LAN")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Send", action: onSend)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSend)
                .help(canSend ? "Send staged files to \(peer.displayName)" : "Add files above first")
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))
    }
}
