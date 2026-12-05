import CryptoKit
import Foundation
import Network

/// Opt-in diagnostics shared by every Quick Share component. All messages must
/// use counts, protocol enums, error categories, and opaque identifiers rather
/// than device names, addresses, paths, credentials, or payload contents.
public final class QuickShareDiagnostics: @unchecked Sendable {
    private let enabledProvider: @Sendable () -> Bool
    private let lock = NSLock()
    private var identifierKey: SymmetricKey?

    public init(isEnabled: @escaping @Sendable () -> Bool = { false }) {
        enabledProvider = isEnabled
    }

    public var isEnabled: Bool { enabledProvider() }

    /// Discard the in-memory key when a new logging session begins. Identifiers
    /// can correlate events within one session without tracking across sessions.
    public func resetPrivacySession() {
        lock.lock()
        identifierKey = nil
        lock.unlock()
    }

    public func identifier(_ value: String) -> String {
        guard isEnabled else { return "disabled" }
        lock.lock()
        if identifierKey == nil { identifierKey = SymmetricKey(size: .bits256) }
        let key = identifierKey!
        lock.unlock()
        let digest = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key)
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The autoclosure is never evaluated while logging is disabled. Restrict
    /// each record to one bounded line, including when a peer supplies bad data.
    public func log(_ message: @autoclosure () -> String, to sink: @Sendable (String) -> Void) {
        guard isEnabled else { return }
        let bounded = message().unicodeScalars.prefix(4096)
        let line = String(String.UnicodeScalarView(bounded.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format
                ? Unicode.Scalar(32)! : scalar
        }))
        guard isEnabled else { return }
        sink(line)
    }

    public func endpointSummary(_ endpoint: NWEndpoint?) -> String {
        guard let endpoint else { return "none" }
        switch endpoint {
        case .hostPort(let host, let port):
            return "host=\(identifier(String(describing: host))) port=\(port.rawValue)"
        case .service:
            return "service=\(identifier(String(describing: endpoint)))"
        default:
            return "endpoint=\(identifier(String(describing: endpoint)))"
        }
    }

    public static func errorSummary(_ error: Error?) -> String {
        guard let error else { return "none" }
        if let error = error as? NWError {
            switch error {
            case .posix(let code): return "posix code=\(code.rawValue)"
            case .dns(let code): return "dns code=\(code)"
            case .tls(let code): return "tls code=\(code)"
            default: return "network"
            }
        }
        if let error = error as? QuickShareCoreError {
            switch error {
            case .invalidEndpointInfo: return "invalid_endpoint_info"
            case .protocolError(let message):
                // Only fixed internal failure categories may leave the core.
                if message.hasPrefix("Peer disconnected during transfer setup") { return "protocol peer_disconnected_during_setup" }
                if message.hasPrefix("Paired key verification was rejected") { return "protocol peer_verification_rejected" }
                if message.hasPrefix("Peer disconnected mid-frame") { return "protocol truncated_frame" }
                return "protocol"
            case .requiredFieldMissing: return "required_field_missing"
            case .ukey2Error: return "key_exchange"
            case .cryptographicError: return "cryptographic"
            case .unsupportedAttachment: return "unsupported_attachment"
            case .unsupportedDirectory: return "unsupported_directory"
            case .unsupportedMedium: return "unsupported_medium"
            case .invalidFileName: return "invalid_file_name"
            case .destinationUnavailable: return "destination_unavailable"
            case .insufficientStorage: return "insufficient_storage"
            case .fileIO: return "file_io"
            case .fileModifiedDuringTransfer: return "source_file_modified"
            case .canceled(let reason): return "canceled reason=\(reason.rawValue)"
            case .timedOut: return "timeout"
            case .network: return "network"
            case .localNetworkPermissionDenied: return "local_network_permission_denied"
            }
        }
        let cocoaError = error as NSError
        let domain: String
        switch cocoaError.domain {
        case NSCocoaErrorDomain: domain = "cocoa"
        case NSPOSIXErrorDomain: domain = "posix"
        case NSOSStatusErrorDomain: domain = "osstatus"
        case NSURLErrorDomain: domain = "url"
        default: domain = "other"
        }
        return "\(domain) code=\(cocoaError.code)"
    }

    static func stateSummary(_ state: NWConnection.State) -> String {
        switch state {
        case .setup: return "setup"
        case .preparing: return "preparing"
        case .ready: return "ready"
        case .waiting(let error): return "waiting \(errorSummary(error))"
        case .failed(let error): return "failed \(errorSummary(error))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    static func stateSummary(_ state: NWBrowser.State) -> String {
        switch state {
        case .setup: return "setup"
        case .ready: return "ready"
        case .waiting(let error): return "waiting \(errorSummary(error))"
        case .failed(let error): return "failed \(errorSummary(error))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    static func stateSummary(_ state: NWListener.State) -> String {
        switch state {
        case .setup: return "setup"
        case .ready: return "ready"
        case .waiting(let error): return "waiting \(errorSummary(error))"
        case .failed(let error): return "failed \(errorSummary(error))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }
}
