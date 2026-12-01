import Foundation
import Network

/// Projects the current Bonjour snapshot into selectable receivers. Advertised
/// addresses are used only to group discovery aliases, never to grant trust.
struct QuickShareDiscoverySnapshot {
    struct Advertisement {
        let serviceName: String
        let domain: String
        let interfaceNames: [String]
        let txt: [String: String]?

        var endpointID: String? { EndpointInfoCodec.decodeServiceName(serviceName) }
        var canonicalDomain: String {
            domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) + "."
        }
        var key: String? {
            endpointID.map { "\($0)|\(serviceName)|\(canonicalDomain)" }
        }
        var endpointInfo: QuickShareEndpointInfo? {
            guard let encoded = txt?["n"],
                  let bytes = Data.fromQuickShareURLSafeBase64(encoded) else { return nil }
            return try? QuickShareEndpointInfo(data: bytes)
        }

        var receiverAddressKey: String? {
            if let encoded = txt?["b"],
               let bytes = Data.fromQuickShareURLSafeBase64(encoded),
               let address = String(data: bytes, encoding: .ascii) {
                let octets = address.uppercased().split(separator: ":", omittingEmptySubsequences: false)
                let valid = octets.count == 6 && octets.allSatisfy { octet in
                    octet.utf8.count == 2 && octet.utf8.allSatisfy {
                        (48...57).contains($0) || (65...70).contains($0)
                    }
                }
                if valid {
                    let compact = octets.joined()
                    if compact != "000000000000" && compact != "FFFFFFFFFFFF" {
                        return "\(canonicalDomain)|bluetooth:\(compact)"
                    }
                }
            }
            if let value = txt?["IPv4"], let address = IPv4Address(value),
               !address.isLoopback, !address.isMulticast,
               address != .any, address != .broadcast, !interfaceNames.isEmpty {
                let scope = Set(interfaceNames).sorted().joined(separator: ",")
                return "\(canonicalDomain)|ipv4:\(address.debugDescription)|\(scope)"
            }
            return nil
        }
    }

    private struct Observation {
        let order: UInt64
        let discoveredAt: Date
    }
    private var observations: [String: Observation] = [:]
    private var nextOrder: UInt64 = 0

    mutating func reconcile(
        _ advertisements: [Advertisement],
        excluding endpointIDs: Set<String> = [],
        qrSession: QuickShareQRSession? = nil,
        allowHiddenQRReceivers: Bool = false
    ) -> [QuickSharePeer] {
        let currentKeys = Set(advertisements.compactMap(\.key))
        if !currentKeys.isEmpty {
            observations = observations.filter { currentKeys.contains($0.key) }
        }
        // First observation of a service controls alias preference. An update
        // to an older cached alias must not promote it above a newer endpoint.
        for key in currentKeys.sorted() where observations[key] == nil {
            nextOrder &+= 1
            observations[key] = Observation(order: nextOrder, discoveredAt: Date())
        }

        var receivers: [String: (Advertisement, QuickShareEndpointInfo, Observation)] = [:]
        for advertisement in advertisements {
            guard let key = advertisement.key,
                  let endpointID = advertisement.endpointID,
                  !endpointIDs.contains(endpointID),
                  let info = advertisement.endpointInfo,
                  let observation = observations[key] else { continue }
            let receiverKey = advertisement.receiverAddressKey ?? key
            if let current = receivers[receiverKey], current.2.order >= observation.order { continue }
            receivers[receiverKey] = (advertisement, info, observation)
        }

        // Choose the latest alias before visibility filtering: a newly hidden
        // receiver must not resurrect its older cached public advertisement.
        return receivers.values.compactMap { advertisement, info, observation in
            var name = info.name
            var matchedByQR = false
            if let data = info.qrCodeData, let qrSession {
                switch qrSession.evaluatePeerQRData(data, allowHiddenReceivers: allowHiddenQRReceivers) {
                case .matchedVisible:
                    matchedByQR = true
                case .matchedHidden(let decryptedName):
                    name = decryptedName
                    matchedByQR = true
                case .matchedHiddenUnsupported:
                    return nil
                case .noMatch:
                    break
                }
            }
            guard let name, !name.isEmpty,
                  let key = advertisement.key, let endpointID = advertisement.endpointID else { return nil }
            return QuickSharePeer(
                id: key, endpointID: endpointID, displayName: name,
                deviceType: info.deviceType, vendorID: info.vendorID,
                isHidden: info.isHidden, qrCodeData: info.qrCodeData,
                matchedByQRToken: matchedByQR, discoveredAt: observation.discoveredAt
            )
        }.sorted {
            if $0.displayName != $1.displayName {
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            return $0.id < $1.id
        }
    }
}
