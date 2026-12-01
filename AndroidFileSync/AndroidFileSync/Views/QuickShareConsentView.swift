import SwiftUI
import QuickShareCore

/// In-app consent sheet displaying incoming sender info, file attachments, save destination, and 4-digit PIN.
struct QuickShareConsentView: View {
    let request: QuickShareConsentRequest
    let destinationName: String
    let onAccept: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: request.peerDeviceType.systemImageName)
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    Text("Incoming Quick Share")
                        .font(.headline)
                    Text("\(request.peerName) wants to share \(itemSummary)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // 4-digit verification PIN box
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Verification Code")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Make sure this code matches the one shown on \(request.peerName).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(request.pinCode)
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            .padding(12)
            .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))

            // Attachments list
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Files (\(request.attachments.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: request.totalBytes, countStyle: .file))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(request.attachments) { file in
                            HStack(spacing: 8) {
                                Image(systemName: iconForAttachment(file.type))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(file.fileName)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 150)
                .background(Color(NSColor.textBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.06)))
            }

            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Will save to \(destinationName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Decline", role: .cancel, action: onDecline)
                    .keyboardShortcut(.cancelAction)
                Button("Accept", action: onAccept)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var itemSummary: String {
        if request.attachments.count == 1, let first = request.attachments.first {
            return "\"\(first.fileName)\""
        }
        return "\(request.attachments.count) files"
    }

    private func iconForAttachment(_ type: QuickShareAttachmentType) -> String {
        switch type {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "music.note"
        case .document: return "doc.text"
        case .contactCard: return "person.crop.square"
        case .androidApp: return "shippingbox"
        case .unknown: return "doc"
        }
    }
}
