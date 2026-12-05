import Foundation
import Network
import dnssd
import Darwin

/// NoAuth can occur before macOS offers a Local Network permission prompt.
public enum QuickShareDiscoverySupport {
    /// Local interface addresses help distinguish VPN routing and separate LANs.
    /// Do not include SSIDs, hardware addresses, TXT tokens, or file contents.
    static func networkDiagnosticDescription(diagnostics: QuickShareDiagnostics) -> String {
        guard diagnostics.isEnabled else { return "disabled" }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return "interfaces unavailable errno=\(errno)" }
        defer { freeifaddrs(first) }
        var cursor = first
        var descriptions: [String] = []
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            guard let address = item.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6),
                  item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                              socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: item.pointee.ifa_name)
            let up = item.pointee.ifa_flags & UInt32(IFF_UP) != 0
            let multicast = item.pointee.ifa_flags & UInt32(IFF_MULTICAST) != 0
            descriptions.append("\(name) address=\(diagnostics.identifier(String(cString: host))) family=\(address.pointee.sa_family == UInt8(AF_INET) ? "IPv4" : "IPv6") up=\(up) multicast=\(multicast)")
        }
        return descriptions.sorted().joined(separator: "; ")
    }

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
