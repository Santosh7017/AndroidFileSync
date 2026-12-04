import Foundation
import AppKit
internal import Combine

/// Manages a gentle, non-intrusive community support prompt for GitHub Sponsors and PayPal.
///
/// Rules:
/// - Waits until the user has used the app for at least 5 sessions AND 7 days.
/// - After first eligible trigger, waits 90 seconds of active use before showing.
/// - First appearance shows only "Not Now" (snoozes for 21 days).
/// - Subsequent appearances also offer "Don't Ask Again" for permanent dismissal.
/// - Auto-retires permanently after 3 dismissals, or immediately if the user opens a sponsor link.
@MainActor
final class DonationPromptManager: ObservableObject {
    static let shared = DonationPromptManager()

    @Published var shouldShowPrompt = false
    @Published private(set) var shouldOfferPermanentOptOut = false

    // MARK: - UserDefaults Keys

    private let firstUseDateKey      = "donationPromptFirstUseDate"
    private let sessionCountKey      = "donationPromptSessionCount"
    private let lastPromptDateKey    = "donationPromptLastPromptDate"
    private let dismissCountKey      = "donationPromptDismissCount"
    private let completedKey         = "donationPromptCompleted"

    // MARK: - Configuration

    let githubSponsorsURL = URL(string: "https://github.com/sponsors/Santosh7017")!
    let paypalURL = URL(string: "https://paypal.me/santosh7017")!

    /// Minimum number of app-launch sessions before eligibility.
    private let minimumSessionCount = 5
    /// Minimum days since first use before eligibility.
    private let minimumDaysSinceFirstUse = 7
    private let promptDelay: TimeInterval = 90
    /// Minimum interval between prompts when snoozed (21 days).
    private let snoozeInterval: TimeInterval = 21 * 24 * 60 * 60
    /// Automatically stop prompting after this many dismissals without sponsorship.
    private let maxDismissCount = 3

    private let defaults: UserDefaults
    private let nowProvider: () -> Date
    private let isOtherPromptBlocking: () -> Bool
    private var scheduledPromptTask: Task<Void, Never>?

    // MARK: - Init

    private convenience init() {
        self.init(
            defaults: .standard,
            nowProvider: Date.init,
            isOtherPromptBlocking: {
                SupportPromptManager.shared.shouldShowPrompt || SupportPromptManager.shared.didShowPromptThisSession
            },
            scheduleOnInit: true
        )
    }

    init(
        defaults: UserDefaults,
        nowProvider: @escaping () -> Date = Date.init,
        isOtherPromptBlocking: @escaping () -> Bool = { false },
        scheduleOnInit: Bool = false
    ) {
        self.defaults = defaults
        self.nowProvider = nowProvider
        self.isOtherPromptBlocking = isOtherPromptBlocking

        if defaults.object(forKey: firstUseDateKey) == nil {
            defaults.set(nowProvider(), forKey: firstUseDateKey)
        }
        incrementSession()
        syncPermanentOptOutFlag()
        if scheduleOnInit {
            schedulePromptIfEligible()
        }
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
        markCompleted()
        NSWorkspace.shared.open(url)
    }

    /// User clicked "Not Now" or dismissed outside — snooze for 21 days and auto-retire after max dismissals.
    func snooze() {
        guard shouldShowPrompt else { return }
        let newDismissCount = defaults.integer(forKey: dismissCountKey) + 1
        defaults.set(newDismissCount, forKey: dismissCountKey)
        defaults.set(nowProvider(), forKey: lastPromptDateKey)
        if newDismissCount >= maxDismissCount {
            defaults.set(true, forKey: completedKey)
        }
        scheduledPromptTask?.cancel()
        scheduledPromptTask = nil
        shouldShowPrompt = false
    }

    /// User clicked "Don't Ask Again" — permanently silence future sponsor popups.
    func dontAskAgain() {
        markCompleted()
    }

    /// Called when the user engages via SupportPromptManager or the sidebar Sponsor link,
    /// so the donation popup never fires for someone who already engaged.
    func markCompletedExternally() {
        markCompleted()
    }

    private func markCompleted() {
        defaults.set(true, forKey: completedKey)
        shouldShowPrompt = false
        scheduledPromptTask?.cancel()
        scheduledPromptTask = nil
    }

    private func syncPermanentOptOutFlag() {
        shouldOfferPermanentOptOut = defaults.integer(forKey: dismissCountKey) >= 1
    }

    // MARK: - Eligibility

    var isEligibleForPrompt: Bool {
        // Already sponsored, opted out, or reached max auto-retire dismissals -> never show again
        guard !defaults.bool(forKey: completedKey) else { return false }
        guard defaults.integer(forKey: dismissCountKey) < maxDismissCount else { return false }
        // Already showing
        guard !shouldShowPrompt else { return false }

        // Enough sessions?
        let sessions = defaults.integer(forKey: sessionCountKey)
        guard sessions >= minimumSessionCount else { return false }

        // Enough days since first use?
        guard let firstUse = defaults.object(forKey: firstUseDateKey) as? Date else { return false }
        let daysSinceFirstUse = Calendar.current.dateComponents([.day], from: firstUse, to: nowProvider()).day ?? 0
        guard daysSinceFirstUse >= minimumDaysSinceFirstUse else { return false }

        // Snoozed recently?
        if let lastPrompt = defaults.object(forKey: lastPromptDateKey) as? Date,
           nowProvider().timeIntervalSince(lastPrompt) < snoozeInterval {
            return false
        }

        return true
    }

    @discardableResult
    func presentPromptIfEligibleNow() -> Bool {
        guard isEligibleForPrompt, !isOtherPromptBlocking() else { return false }
        syncPermanentOptOutFlag()
        shouldShowPrompt = true
        defaults.set(nowProvider(), forKey: lastPromptDateKey)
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
                _ = self.presentPromptIfEligibleNow()
            }
        }
    }

    private func incrementSession() {
        let current = defaults.integer(forKey: sessionCountKey)
        defaults.set(current + 1, forKey: sessionCountKey)
    }


}

