import Foundation

/// Serial disk-backed handler for receiving approved FILE payloads via Quick Share.
final class IncomingTransferHandler: @unchecked Sendable {
    private let fileStore: ReceivedFileStore
    private let ioQueue: DispatchQueue
    private var activeFiles: [Int64: ReceivedFileStore.ActiveFileState] = [:]
    private var finalizedURLs: [URL] = []
    private(set) var totalBytesExpected: Int64 = 0
    private(set) var totalBytesWritten: Int64 = 0

    init(fileStore: ReceivedFileStore, ioQueue: DispatchQueue = DispatchQueue(label: "com.androidfilesync.quickshare.rx-io", qos: .utility)) {
        self.fileStore = fileStore
        self.ioQueue = ioQueue
    }

    var allFilesCompleted: Bool {
        activeFiles.isEmpty && !finalizedURLs.isEmpty
    }

    var completedFileURLs: [URL] {
        finalizedURLs
    }

    var currentFileSummary: (index: Int, name: String?) {
        let completedCount = finalizedURLs.count
        if let firstActive = activeFiles.values.first {
            return (completedCount + 1, firstActive.reserved.attachment.fileName)
        }
        return (completedCount, nil)
    }

    func acceptAndOpen(
        attachments: [QuickShareAttachment],
        totalBytes: Int64,
        destinationDirectory: URL,
        sessionID: UUID,
        marginBytes: Int64
    ) throws {
        let states = try fileStore.prepareAndOpenBatch(
            attachments: attachments,
            totalBytes: totalBytes,
            destinationDirectory: destinationDirectory,
            sessionID: sessionID,
            marginBytes: marginBytes
        )
        self.activeFiles = states
        self.totalBytesExpected = totalBytes
        self.totalBytesWritten = 0
        self.finalizedURLs = []
    }

    func processFileChunk(
        _ frame: Location_Nearby_Connections_PayloadTransferFrame,
        completionQueue: DispatchQueue,
        completion: @escaping (Result<(bytesTransferred: Int64, allCompleted: Bool), Error>) -> Void
    ) {
        guard frame.hasPayloadHeader else {
            completionQueue.async { completion(.failure(QuickShareCoreError.requiredFieldMissing("payloadTransfer.payloadHeader"))) }
            return
        }
        let header = frame.payloadHeader
        guard header.hasID, header.hasType, header.type == .file else {
            completionQueue.async { completion(.failure(QuickShareCoreError.protocolError("Expected FILE payload header"))) }
            return
        }

        let payloadID = header.id
        guard var fileState = activeFiles[payloadID] else {
            completionQueue.async { completion(.failure(QuickShareCoreError.protocolError("Unknown or already finalized file payload ID \(payloadID)"))) }
            return
        }

        if frame.hasPacketType {
            switch frame.packetType {
            case .control:
                let event = frame.hasControlMessage ? frame.controlMessage.event : .unknownEventType
                let error: QuickShareCoreError = (event == .payloadCanceled)
                    ? .canceled(.remoteCanceled)
                    : .protocolError("Peer reported payload control failure (\(event))")
                completionQueue.async { completion(.failure(error)) }
                return
            case .payloadAck:
                completionQueue.async { completion(.success((self.totalBytesWritten, self.allFilesCompleted))) }
                return
            case .data:
                break
            case .unknownPacketType:
                completionQueue.async { completion(.failure(QuickShareCoreError.protocolError("Unknown FILE packet type"))) }
                return
            }
        }

        guard frame.hasPayloadChunk,
              frame.payloadChunk.hasOffset,
              frame.payloadChunk.hasFlags else {
            completionQueue.async { completion(.failure(QuickShareCoreError.requiredFieldMissing("payloadTransfer.payloadChunk|offset|flags"))) }
            return
        }

        if header.hasTotalSize && header.totalSize != fileState.reserved.attachment.size {
            completionQueue.async { completion(.failure(QuickShareCoreError.protocolError("File size header changed mid-transfer"))) }
            return
        }

        let chunk = frame.payloadChunk
        let expectedOffset = fileState.bytesWritten
        guard chunk.offset == expectedOffset else {
            completionQueue.async {
                completion(.failure(QuickShareCoreError.protocolError(
                    "Invalid chunk offset \(chunk.offset) for \"\(fileState.reserved.attachment.fileName)\", expected \(expectedOffset)"
                )))
            }
            return
        }

        let chunkBody = chunk.hasBody ? chunk.body : Data()
        let (nextWritten, overflow) = expectedOffset.addingReportingOverflow(Int64(chunkBody.count))
        guard !overflow, nextWritten <= fileState.reserved.attachment.size else {
            completionQueue.async {
                completion(.failure(QuickShareCoreError.protocolError("Transferred bytes exceed declared file size")))
            }
            return
        }

        let isLastChunk = (chunk.flags & Int32(Location_Nearby_Connections_PayloadTransferFrame.PayloadChunk.Flags.lastChunk.rawValue)) != 0
        if isLastChunk && nextWritten != fileState.reserved.attachment.size {
            completionQueue.async {
                completion(.failure(QuickShareCoreError.protocolError(
                    "Premature LAST_CHUNK at \(nextWritten) of \(fileState.reserved.attachment.size) bytes"
                )))
            }
            return
        }

        fileState.bytesWritten = nextWritten
        activeFiles[payloadID] = fileState
        totalBytesWritten += Int64(chunkBody.count)

        let reservedSnapshot = fileState.reserved
        let handleSnapshot = fileState.handle
        let totalSnapshot = totalBytesWritten

        ioQueue.async { [fileStore] in
            do {
                if !chunkBody.isEmpty {
                    try handleSnapshot.write(contentsOf: chunkBody)
                }
                var finalizedURL: URL?
                if isLastChunk {
                    try handleSnapshot.close()
                    finalizedURL = try fileStore.finalizeFile(reservedSnapshot)
                }
                completionQueue.async {
                    if let finalizedURL {
                        self.activeFiles.removeValue(forKey: payloadID)
                        self.finalizedURLs.append(finalizedURL)
                    }
                    completion(.success((totalSnapshot, self.activeFiles.isEmpty)))
                }
            } catch {
                completionQueue.async {
                    completion(.failure(QuickShareCoreError.fileIO(error.localizedDescription)))
                }
            }
        }
    }

    func abortAndCleanUp() {
        let remaining = Array(activeFiles.values)
        activeFiles.removeAll()
        let reservedList = remaining.map(\.reserved)
        ioQueue.async { [fileStore] in
            for item in remaining {
                try? item.handle.close()
            }
            fileStore.abortAndDeleteTempFiles(reservedList)
        }
    }
}
