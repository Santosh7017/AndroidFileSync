import SwiftUI

/// A lightweight, non-modal overlay prompt that dismisses when the user
/// clicks outside the card — unlike `.alert()`, which is modal on macOS.
///
/// Used for community feedback and sponsorship prompts so they feel
/// friendly and unobtrusive rather than demanding.
struct CommunityPromptOverlay: View {
    let title: String
    let message: String
    let buttons: [PromptButton]
    var secondaryDismissTitle: String? = nil
    var onSecondaryDismiss: (() -> Void)? = nil
    let onDismiss: () -> Void

    struct PromptButton: Identifiable {
        let id = UUID()
        let label: String
        let action: () -> Void
    }

    @State private var appeared = false
    @State private var isDismissing = false

    var body: some View {
        ZStack {
            // Dimmed backdrop — click to dismiss
            Color.black.opacity(appeared ? 0.25 : 0)
                .ignoresSafeArea()
                .onTapGesture { dismiss(completion: onDismiss) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("Dismiss")

            // Card
            VStack(spacing: 16) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 8) {
                    ForEach(buttons) { btn in
                        Button(action: btn.action) {
                            Text(btn.label)
                                .font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }

                    VStack(spacing: 6) {
                        Button("Not Now") { dismiss(completion: onDismiss) }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)

                        if let secondaryDismissTitle, let onSecondaryDismiss {
                            Button(secondaryDismissTitle) { dismiss(completion: onSecondaryDismiss) }
                                .buttonStyle(.plain)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary.opacity(0.75))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(24)
            .frame(width: 300)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
            .scaleEffect(appeared ? 1 : 0.92)
            .opacity(appeared ? 1 : 0)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: appeared)
        .onAppear { appeared = true }
    }

    private func dismiss(completion: @escaping () -> Void) {
        guard !isDismissing else { return }
        isDismissing = true
        withAnimation(.easeOut(duration: 0.15)) { appeared = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { completion() }
    }
}
