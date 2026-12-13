import Foundation

enum DecodedOfflineFrame {
    case payloadTransfer(Location_Nearby_Connections_PayloadTransferFrame)
    case keepAlive(ack: Bool, sequenceNumber: UInt32?)
    case disconnection(requestSafeToDisconnect: Bool, ackSafeToDisconnect: Bool)
    case bandwidthUpgradeNegotiation(medium: Location_Nearby_Connections_BandwidthUpgradeNegotiationFrame.UpgradePathInfo.Medium?)
    case other(Location_Nearby_Connections_V1Frame.FrameType)
}

enum NearbyConnectionsCodec {
    static func makeConnectionRequest(endpointID: String, displayName: String) throws -> Data {
        let info = try QuickShareEndpointInfo(deviceType: .laptop, name: displayName)
        var req = Location_Nearby_Connections_ConnectionRequestFrame()
        req.endpointID = endpointID
        req.endpointName = QuickShareEndpointInfo.truncateUTF8PreservingBoundaries(
            displayName, maxBytes: QuickShareEndpointInfo.maxDeviceNameByteCount
        )
        req.endpointInfo = try info.serialize(forTXTRecord: false)
        req.mediums = [.wifiLan]

        var frame = Location_Nearby_Connections_OfflineFrame()
        frame.version = .v1
        frame.v1 = Location_Nearby_Connections_V1Frame()
        frame.v1.type = .connectionRequest
        frame.v1.connectionRequest = req
        return try frame.serializedData()
    }

    static func decodeConnectionRequest(_ data: Data) throws -> QuickShareEndpointInfo {
        let frame = try decodeOfflineFrame(data)
        guard frame.v1.type == .connectionRequest, frame.v1.hasConnectionRequest else {
            throw QuickShareCoreError.protocolError("Expected CONNECTION_REQUEST frame, got \(frame.v1.type)")
        }
        let req = frame.v1.connectionRequest
        guard req.hasEndpointInfo else {
            throw QuickShareCoreError.requiredFieldMissing("connectionRequest.endpointInfo")
        }
        return try QuickShareEndpointInfo(data: req.endpointInfo)
    }

    static func makeConnectionResponse(accepted: Bool) throws -> Data {
        var resp = Location_Nearby_Connections_ConnectionResponseFrame()
        resp.response = accepted ? .accept : .reject
        resp.status = accepted ? 0 : 1
        var osInfo = Location_Nearby_Connections_OsInfo()
        osInfo.type = .apple
        resp.osInfo = osInfo

        var frame = Location_Nearby_Connections_OfflineFrame()
        frame.version = .v1
        frame.v1 = Location_Nearby_Connections_V1Frame()
        frame.v1.type = .connectionResponse
        frame.v1.connectionResponse = resp
        return try frame.serializedData()
    }

    static func decodeConnectionResponse(_ data: Data) throws -> Bool {
        let frame = try decodeOfflineFrame(data)
        guard frame.v1.type == .connectionResponse, frame.v1.hasConnectionResponse else {
            throw QuickShareCoreError.protocolError("Expected CONNECTION_RESPONSE frame, got \(frame.v1.type)")
        }
        let resp = frame.v1.connectionResponse
        if resp.hasResponse {
            return resp.response == .accept
        }
        if resp.hasStatus {
            return resp.status == 0
        }
        throw QuickShareCoreError.requiredFieldMissing("connectionResponse.response")
    }

    static func makeKeepAlive(ack: Bool, sequenceNumber: UInt32? = nil) throws -> Data {
        var ka = Location_Nearby_Connections_KeepAliveFrame()
        ka.ack = ack
        if let sequenceNumber {
            ka.seqNum = sequenceNumber
        }

        var frame = Location_Nearby_Connections_OfflineFrame()
        frame.version = .v1
        frame.v1 = Location_Nearby_Connections_V1Frame()
        frame.v1.type = .keepAlive
        frame.v1.keepAlive = ka
        return try frame.serializedData()
    }

    static func makeDisconnection(requestSafe: Bool = false, ackSafe: Bool = false) throws -> Data {
        var disc = Location_Nearby_Connections_DisconnectionFrame()
        if requestSafe {
            disc.requestSafeToDisconnect = true
        }
        if ackSafe {
            disc.ackSafeToDisconnect = true
        }

        var frame = Location_Nearby_Connections_OfflineFrame()
        frame.version = .v1
        frame.v1 = Location_Nearby_Connections_V1Frame()
        frame.v1.type = .disconnection
        frame.v1.disconnection = disc
        return try frame.serializedData()
    }

    static func decodeDecryptedOfflineFrame(_ data: Data) throws -> DecodedOfflineFrame {
        let frame = try decodeOfflineFrame(data)
        switch frame.v1.type {
        case .payloadTransfer:
            guard frame.v1.hasPayloadTransfer else {
                throw QuickShareCoreError.requiredFieldMissing("offlineFrame.v1.payloadTransfer")
            }
            return .payloadTransfer(frame.v1.payloadTransfer)

        case .keepAlive:
            let ka = frame.v1.keepAlive
            return .keepAlive(
                ack: ka.hasAck ? ka.ack : false,
                sequenceNumber: ka.hasSeqNum ? ka.seqNum : nil
            )

        case .disconnection:
            let disc = frame.v1.disconnection
            return .disconnection(
                requestSafeToDisconnect: disc.hasRequestSafeToDisconnect ? disc.requestSafeToDisconnect : false,
                ackSafeToDisconnect: disc.hasAckSafeToDisconnect ? disc.ackSafeToDisconnect : false
            )

        case .bandwidthUpgradeNegotiation:
            let bw = frame.v1.bandwidthUpgradeNegotiation
            let medium = bw.hasUpgradePathInfo && bw.upgradePathInfo.hasMedium ? bw.upgradePathInfo.medium : nil
            return .bandwidthUpgradeNegotiation(medium: medium)

        default:
            return .other(frame.v1.type)
        }
    }

    private static func decodeOfflineFrame(_ data: Data) throws -> Location_Nearby_Connections_OfflineFrame {
        let frame: Location_Nearby_Connections_OfflineFrame
        do {
            frame = try Location_Nearby_Connections_OfflineFrame(serializedData: data)
        } catch {
            throw QuickShareCoreError.protocolError("Invalid OfflineFrame protobuf: \(error.localizedDescription)")
        }
        guard frame.hasVersion, frame.version == .v1, frame.hasV1, frame.v1.hasType else {
            throw QuickShareCoreError.requiredFieldMissing("OfflineFrame.version|v1.type")
        }
        return frame
    }
}
