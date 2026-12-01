import Foundation

enum PayloadTransferCodec {
    static func makeBytesPayloadFrames(data: Data, payloadID: Int64) throws -> [Data] {
        var dataFrame = Location_Nearby_Connections_PayloadTransferFrame()
        dataFrame.packetType = .data
        dataFrame.payloadHeader.id = payloadID
        dataFrame.payloadHeader.type = .bytes
        dataFrame.payloadHeader.totalSize = Int64(data.count)
        dataFrame.payloadHeader.isSensitive = false
        dataFrame.payloadChunk.offset = 0
        dataFrame.payloadChunk.flags = 0
        dataFrame.payloadChunk.body = data

        var dataWrapper = Location_Nearby_Connections_OfflineFrame()
        dataWrapper.version = .v1
        dataWrapper.v1.type = .payloadTransfer
        dataWrapper.v1.payloadTransfer = dataFrame

        // Android expects BYTES negotiation payloads followed by a trailing empty LAST_CHUNK frame.
        var terminalFrame = Location_Nearby_Connections_PayloadTransferFrame()
        terminalFrame.packetType = .data
        terminalFrame.payloadHeader.id = payloadID
        terminalFrame.payloadHeader.type = .bytes
        terminalFrame.payloadHeader.totalSize = Int64(data.count)
        terminalFrame.payloadHeader.isSensitive = false
        terminalFrame.payloadChunk.offset = Int64(data.count)
        terminalFrame.payloadChunk.flags = Int32(Location_Nearby_Connections_PayloadTransferFrame.PayloadChunk.Flags.lastChunk.rawValue)

        var terminalWrapper = Location_Nearby_Connections_OfflineFrame()
        terminalWrapper.version = .v1
        terminalWrapper.v1.type = .payloadTransfer
        terminalWrapper.v1.payloadTransfer = terminalFrame

        return [try dataWrapper.serializedData(), try terminalWrapper.serializedData()]
    }

    static func makeFileDataFrame(
        payloadID: Int64,
        totalSize: Int64,
        offset: Int64,
        chunkData: Data,
        isLastChunk: Bool = false
    ) throws -> Data {
        var transfer = Location_Nearby_Connections_PayloadTransferFrame()
        transfer.packetType = .data
        transfer.payloadHeader.id = payloadID
        transfer.payloadHeader.type = .file
        transfer.payloadHeader.totalSize = totalSize
        transfer.payloadHeader.isSensitive = false
        transfer.payloadChunk.offset = offset
        transfer.payloadChunk.flags = isLastChunk
            ? Int32(Location_Nearby_Connections_PayloadTransferFrame.PayloadChunk.Flags.lastChunk.rawValue)
            : 0
        if !chunkData.isEmpty {
            transfer.payloadChunk.body = chunkData
        }

        var wrapper = Location_Nearby_Connections_OfflineFrame()
        wrapper.version = .v1
        wrapper.v1.type = .payloadTransfer
        wrapper.v1.payloadTransfer = transfer
        return try wrapper.serializedData()
    }

    static func makePayloadControlFrame(
        payloadID: Int64,
        payloadType: Location_Nearby_Connections_PayloadTransferFrame.PayloadHeader.PayloadType,
        totalSize: Int64,
        event: Location_Nearby_Connections_PayloadTransferFrame.ControlMessage.EventType,
        offset: Int64
    ) throws -> Data {
        var transfer = Location_Nearby_Connections_PayloadTransferFrame()
        transfer.packetType = .control
        transfer.payloadHeader.id = payloadID
        transfer.payloadHeader.type = payloadType
        transfer.payloadHeader.totalSize = totalSize
        transfer.controlMessage.event = event
        transfer.controlMessage.offset = offset

        var wrapper = Location_Nearby_Connections_OfflineFrame()
        wrapper.version = .v1
        wrapper.v1.type = .payloadTransfer
        wrapper.v1.payloadTransfer = transfer
        return try wrapper.serializedData()
    }
}

/// Bounded in-memory reassembler for `BYTES` Nearby Connections control payloads.
public final class PayloadBytesReassembler {
    private struct BufferEntry {
        var declaredTotalSize: Int64?
        var data: Data
    }

    private let maxPayloadBytes: Int
    private let maxAggregateBytes: Int
    private var entries: [Int64: BufferEntry] = [:]
    private var totalBufferedBytes: Int = 0

    public init(
        maxPayloadBytes: Int = QuickShareConfiguration.default.maxBytesPayloadLength,
        maxAggregateBytes: Int = QuickShareConfiguration.default.maxAggregateBytesPayloadLength
    ) {
        self.maxPayloadBytes = max(1, maxPayloadBytes)
        self.maxAggregateBytes = max(self.maxPayloadBytes, maxAggregateBytes)
    }

    public var activeBufferedByteCount: Int {
        totalBufferedBytes
    }

    func ingest(_ transfer: Location_Nearby_Connections_PayloadTransferFrame) throws -> (payloadID: Int64, data: Data)? {
        guard transfer.hasPayloadHeader else {
            throw QuickShareCoreError.requiredFieldMissing("payloadTransfer.payloadHeader")
        }
        let header = transfer.payloadHeader
        guard header.hasID, header.hasType, header.type == .bytes else {
            throw QuickShareCoreError.protocolError("Expected BYTES payload header")
        }

        let payloadID = header.id

        if transfer.hasPacketType, transfer.packetType == .control {
            removeEntry(for: payloadID)
            if transfer.hasControlMessage,
               transfer.controlMessage.event == .payloadCanceled {
                throw QuickShareCoreError.canceled(.remoteCanceled)
            }
            if transfer.hasControlMessage,
               transfer.controlMessage.event == .payloadError {
                throw QuickShareCoreError.protocolError("Peer reported payload error")
            }
            return nil
        }

        if transfer.hasPacketType, transfer.packetType == .payloadAck {
            return nil
        }

        guard transfer.hasPayloadChunk,
              transfer.payloadChunk.hasOffset,
              transfer.payloadChunk.hasFlags else {
            throw QuickShareCoreError.requiredFieldMissing("payloadTransfer.payloadChunk|offset|flags")
        }

        let chunk = transfer.payloadChunk
        if header.hasTotalSize {
            guard header.totalSize >= 0, header.totalSize <= Int64(maxPayloadBytes) else {
                removeEntry(for: payloadID)
                throw QuickShareCoreError.protocolError("BYTES payload size out of bounds (\(header.totalSize))")
            }
        }

        var entry = entries[payloadID] ?? BufferEntry(
            declaredTotalSize: header.hasTotalSize ? header.totalSize : nil,
            data: Data()
        )
        if let expectedTotal = entry.declaredTotalSize, header.hasTotalSize, header.totalSize != expectedTotal {
            removeEntry(for: payloadID)
            throw QuickShareCoreError.protocolError("Inconsistent BYTES payload totalSize")
        }

        guard chunk.offset == Int64(entry.data.count) else {
            removeEntry(for: payloadID)
            throw QuickShareCoreError.protocolError("Unexpected BYTES chunk offset \(chunk.offset), expected \(entry.data.count)")
        }

        let incomingBytes = chunk.hasBody ? chunk.body : Data()
        if !incomingBytes.isEmpty {
            let newPayloadCount = entry.data.count + incomingBytes.count
            guard newPayloadCount <= maxPayloadBytes else {
                removeEntry(for: payloadID)
                throw QuickShareCoreError.protocolError("BYTES payload exceeds single-payload limit")
            }
            if let expectedTotal = entry.declaredTotalSize, Int64(newPayloadCount) > expectedTotal {
                removeEntry(for: payloadID)
                throw QuickShareCoreError.protocolError("BYTES chunk exceeds declared totalSize")
            }
            guard totalBufferedBytes + incomingBytes.count <= maxAggregateBytes else {
                removeEntry(for: payloadID)
                throw QuickShareCoreError.protocolError("Aggregate BYTES buffer limit exceeded")
            }
            entry.data.append(incomingBytes)
            totalBufferedBytes += incomingBytes.count
        }

        let isLastChunk = (chunk.flags & Int32(Location_Nearby_Connections_PayloadTransferFrame.PayloadChunk.Flags.lastChunk.rawValue)) != 0
        if isLastChunk {
            removeEntry(for: payloadID)
            if let expectedTotal = entry.declaredTotalSize, Int64(entry.data.count) != expectedTotal {
                throw QuickShareCoreError.protocolError("BYTES LAST_CHUNK count mismatch (\(entry.data.count) != \(expectedTotal))")
            }
            return (payloadID, entry.data)
        } else {
            entries[payloadID] = entry
            return nil
        }
    }

    func reset() {
        entries.removeAll()
        totalBufferedBytes = 0
    }

    private func removeEntry(for id: Int64) {
        if let existing = entries.removeValue(forKey: id) {
            totalBufferedBytes = max(0, totalBufferedBytes - existing.data.count)
        }
    }
}
