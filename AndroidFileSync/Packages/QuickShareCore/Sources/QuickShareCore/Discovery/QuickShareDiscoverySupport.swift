import Foundation
import Network
import dnssd

/// NoAuth can occur before macOS offers a Local Network permission prompt.
public enum QuickShareDiscoverySupport {
    public static func configurationError(in info: [String: Any]) -> String? {
        guard let purpose = info["NSLocalNetworkUsageDescription"] as? String,
              !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "This app is missing its Local Network usage description. Rebuild and reopen the updated AndroidFileSync app."
        }
        let required = QuickShareEndpointInfo.serviceTypeWithoutTrailingDot.lowercased()
        let services = info["NSBonjourServices"] as? [String] ?? []
        guard services.contains(where: { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == required }) else {
            return "This app does not declare the Quick Share Bonjour service. Rebuild and reopen the updated AndroidFileSync app."
        }
        return nil
    }

    static func message(for error: NWError) -> String {
        switch error {
        case .dns(let code) where code == kDNSServiceErr_NoAuth:
            return "macOS could not authorize Quick Share's Bonjour service. Reopen the updated app and allow Local Network access if prompted."
        case .dns(let code) where code == kDNSServiceErr_PolicyDenied:
            return "Local Network access is blocked. Allow AndroidFileSync in System Settings → Privacy & Security → Local Network, then retry."
        case .posix(let code) where code == .EACCES || code == .EPERM:
            return "Local Network access is blocked. Allow AndroidFileSync in System Settings → Privacy & Security → Local Network, then retry."
        default:
            return "Quick Share network service unavailable: \(error.localizedDescription)"
        }
    }
}
