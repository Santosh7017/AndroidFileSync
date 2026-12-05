import Foundation
@preconcurrency import UserNotifications
import QuickShareCore

/// Coordinates native macOS notification consent actions with the single-use in-app consent flow.
@MainActor
final class QuickShareNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let incomingCategoryID = "QUICKSHARE_INCOMING"
    nonisolated static let acceptActionID = "QUICKSHARE_ACCEPT"
    nonisolated static let declineActionID = "QUICKSHARE_DECLINE"

    private let center = UNUserNotificationCenter.current()
    private let diagnostics: QuickShareDiagnostics
    private var didConfigure = false
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    var onConsentAction: ((UUID, UUID, Bool) -> Void)?

    init(diagnostics: QuickShareDiagnostics) {
        self.diagnostics = diagnostics
        super.init()
    }

    nonisolated private func log(_ message: @autoclosure () -> String) {
        diagnostics.log(message(), to: { AppLogger.log("📡 [QuickShare] \($0)") })
    }

    func configureIfNeeded(requestAuthorization: Bool) {
        if !didConfigure {
            didConfigure = true
            center.delegate = self

            let accept = UNNotificationAction(
                identifier: Self.acceptActionID,
                title: "Accept",
                options: [.foreground]
            )
            let decline = UNNotificationAction(
                identifier: Self.declineActionID,
                title: "Decline",
                options: [.destructive]
            )
            let incomingCategory = UNNotificationCategory(
                identifier: Self.incomingCategoryID,
                actions: [accept, decline],
                intentIdentifiers: [],
                options: []
            )
            center.setNotificationCategories([incomingCategory])
            log("notifications configured")
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let settings = await self.center.notificationSettings()
            let status = settings.authorizationStatus
            self.authorizationStatus = status
            self.log("notifications authorization status=\(status.rawValue)")
            if requestAuthorization && status == .notDetermined {
                do {
                    let granted = try await self.center.requestAuthorization(options: [.alert, .sound])
                    self.authorizationStatus = granted ? .authorized : .denied
                    self.log("notifications permission_result granted=\(granted)")
                } catch {
                    self.authorizationStatus = .denied
                    self.log("notifications permission_failed error=\(QuickShareDiagnostics.errorSummary(error))")
                }
            }
        }
    }

    func postConsentNotification(for request: QuickShareConsentRequest) {
        configureIfNeeded(requestAuthorization: false)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let settings = await self.center.notificationSettings()
            let status = settings.authorizationStatus
            self.authorizationStatus = status
            guard status == .authorized || status == .provisional else {
                self.log("session=\(request.sessionID.uuidString) consent_notification skipped reason=not_authorized")
                return
            }

            let content = UNMutableNotificationContent()
            content.title = "Quick Share from \(request.peerName)"
            content.subtitle = "Verification code: \(request.pinCode)"

            let itemSummary: String
            if request.attachments.count == 1, let first = request.attachments.first {
                itemSummary = first.fileName
            } else {
                itemSummary = "\(request.attachments.count) files"
            }
            let sizeStr = ByteCountFormatter.string(fromByteCount: request.totalBytes, countStyle: .file)
            content.body = "\(itemSummary) (\(sizeStr))"
            content.sound = .default
            content.categoryIdentifier = Self.incomingCategoryID
            content.userInfo = [
                "quickShareSessionID": request.sessionID.uuidString,
                "quickShareConsentToken": request.consentToken.uuidString
            ]

            let req = UNNotificationRequest(
                identifier: Self.consentNotificationIdentifier(for: request.sessionID),
                content: content,
                trigger: nil
            )
            do {
                try await self.center.add(req)
                self.log("session=\(request.sessionID.uuidString) consent_notification posted")
            } catch {
                self.log("session=\(request.sessionID.uuidString) consent_notification failed error=\(QuickShareDiagnostics.errorSummary(error))")
            }
        }
    }

    func dismissConsentNotification(for sessionID: UUID) {
        log("session=\(sessionID.uuidString) consent_notification dismissal_requested")
        let identifier = Self.consentNotificationIdentifier(for: sessionID)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func postTransferOutcomeNotification(title: String, body: String, sessionID: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let settings = await self.center.notificationSettings()
            let status = settings.authorizationStatus
            self.authorizationStatus = status
            guard status == .authorized || status == .provisional else {
                self.log("session=\(sessionID.uuidString) outcome_notification skipped reason=not_authorized")
                return
            }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let req = UNNotificationRequest(
                identifier: "qs-outcome-\(sessionID.uuidString)",
                content: content,
                trigger: nil
            )
            do {
                try await self.center.add(req)
                self.log("session=\(sessionID.uuidString) outcome_notification posted")
            } catch {
                self.log("session=\(sessionID.uuidString) outcome_notification failed error=\(QuickShareDiagnostics.errorSummary(error))")
            }
        }
    }

    nonisolated func clearAllConsentNotifications() {
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered
                .map(\.request.identifier)
                .filter { $0.hasPrefix("qs-consent-") }
            if !ids.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
            }
            self.log("consent_notifications cleanup_requested count=\(ids.count)")
        }
    }

    private static func consentNotificationIdentifier(for sessionID: UUID) -> String {
        "qs-consent-\(sessionID.uuidString)"
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let sidStr = info["quickShareSessionID"] as? String,
           let tokenStr = info["quickShareConsentToken"] as? String,
           let sessionID = UUID(uuidString: sidStr),
           let token = UUID(uuidString: tokenStr) {
            let isAccept = (response.actionIdentifier == Self.acceptActionID)
            let isDecline = (response.actionIdentifier == Self.declineActionID || response.actionIdentifier == UNNotificationDismissActionIdentifier)
            if isAccept || isDecline {
                log("session=\(sessionID.uuidString) notification_consent_action accepted=\(isAccept)")
                Task { @MainActor in
                    self.onConsentAction?(sessionID, token, isAccept)
                }
            }
        }
        completionHandler()
    }
}
