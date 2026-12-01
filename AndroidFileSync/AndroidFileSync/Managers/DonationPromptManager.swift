import Foundation
import AppKit
internal import Combine

/// Manages a gentle, non-intrusive community support prompt for GitHub Sponsors and PayPal.
///
/// Rules:
/// - Waits until the user has used the app for at least 5 sessions AND 7 days.
/// - After first eligible trigger, waits 90 seconds of active use before showing.
/// - If snoozed ("Not Now"), waits 14 days before asking again.
/// - Once the user chooses GitHub Sponsors or PayPal, it is marked done and never shown again.
@MainActor
final class DonationPromptManager: ObservableObject {
    static let shared = DonationPromptManager()

    @Published var shouldShowPrompt = false

    // MARK: - UserDefaults Keys

    private let firstUseDateKey      = "donationPromptFirstUseDate"
    private let sessionCountKey      = "donationPromptSessionCount"
    private let lastPromptDateKey    = "donationPromptLastPromptDate"
    private let completedKey         = "donationPromptCompleted"

    // MARK: - Configuration

    let githubSponsorsURL = URL(string: "https://github.com/sponsors/Santosh7017")!
    let paypalURL = URL(string: "https://paypal.me/santosh7017")!

    /// Minimum number of app-launch sessions before eligibility.
    private let minimumSessionCount = 5
    /// Minimum days since first use before eligibility.
    private let minimumDaysSinceFirstUse = 7
    private let promptDelay: TimeInterval = 90
    /// Minimum interval between prompts when snoozed (14 days).
    private let snoozeInterval: TimeInterval = 14 * 24 * 60 * 60

    private var scheduledPromptTask: Task<Void, Never>?

    // MARK: - Init

    private init() {
        if UserDefaults.standard.object(forKey: firstUseDateKey) == nil {
            UserDefaults.standard.set(Date(), forKey: firstUseDateKey)
        }
        incrementSession()
        schedulePromptIfEligible()
    }

    // MARK: - Actions

    /// User clicked "Sponsor on GitHub" — open GitHub Sponsors and mark done forever.
    func openGitHubSponsorsAndMarkDone() {
        openSupportURLAndMarkDone(githubSponsorsURL)
    }

    /// User clicked "Support via PayPal" — open PayPal and mark done forever.
    func openPayPalAndMarkDone() {
        openSupportURLAndMarkDone(paypalURL)
    }

    private func openSupportURLAndMarkDone(_ url: URL) {
        UserDefaults.standard.set(true, forKey: completedKey)
        shouldShowPrompt = false
        NSWorkspace.shared.open(url)
    }

    /// User clicked "Not Now" — snooze for 14 days.
    func snooze() {
        UserDefaults.standard.set(Date(), forKey: lastPromptDateKey)
        shouldShowPrompt = false
    }

    /// Called by SupportPromptManager when the user sponsors from the star prompt,
    /// so the donation prompt never fires for someone who already engaged.
    func markCompletedExternally() {
        UserDefaults.standard.set(true, forKey: completedKey)
        shouldShowPrompt = false
        scheduledPromptTask?.cancel()
        scheduledPromptTask = nil
    }

    // MARK: - Eligibility

    private var isEligibleForPrompt: Bool {
        // Already donated → never show again
        guard !UserDefaults.standard.bool(forKey: completedKey) else { return false }
        // Already showing
        guard !shouldShowPrompt else { return false }

        // Enough sessions?
        let sessions = UserDefaults.standard.integer(forKey: sessionCountKey)
        guard sessions >= minimumSessionCount else { return false }

        // Enough days since first use?
        if let firstUse = UserDefaults.standard.object(forKey: firstUseDateKey) as? Date {
            let daysSinceFirstUse = Calendar.current.dateComponents([.day], from: firstUse, to: Date()).day ?? 0
            guard daysSinceFirstUse >= minimumDaysSinceFirstUse else { return false }
        }

        // Snoozed recently?
        if let lastPrompt = UserDefaults.standard.object(forKey: lastPromptDateKey) as? Date,
           Date().timeIntervalSince(lastPrompt) < snoozeInterval {
            return false
        }

        return true
    }

    private func schedulePromptIfEligible() {
        guard isEligibleForPrompt else { return }
        guard scheduledPromptTask == nil else { return }

        let delay = promptDelay
        scheduledPromptTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await MainActor.run {
                guard let self else { return }
                self.scheduledPromptTask = nil
                guard self.isEligibleForPrompt else { return }
                self.shouldShowPrompt = true
                UserDefaults.standard.set(Date(), forKey: self.lastPromptDateKey)
            }
        }
    }

    private func incrementSession() {
        let current = UserDefaults.standard.integer(forKey: sessionCountKey)
        UserDefaults.standard.set(current + 1, forKey: sessionCountKey)
    }


}

