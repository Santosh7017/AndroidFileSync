import Foundation
import UniformTypeIdentifiers
import Darwin

/// Snapshots, validates, and streams local regular files for outbound Quick Share sends.
final class OutgoingTransferHandler: @unchecked Sendable {
    struct PreparedFile: Sendable {
        let attachment: QuickShareAttachment
        let fileURL: URL
        let handle: FileHandle
        var bytesSent: Int64 = 0
        var sentDataEOF: Bool = false
    }

    private let ioQueue: DispatchQueue
    private let chunkSize: Int
    private var preparedFiles: [PreparedFile] = []
    private var currentIndex: Int = 0
    private(set) var totalBytesToSend: Int64 = 0
    private(set) var totalBytesSent: Int64 = 0
    private var isAborted = false

    init(
        chunkSize: Int = QuickShareConfiguration.default.sendChunkSize,
        ioQueue: DispatchQueue = DispatchQueue(label: "com.androidfilesync.quickshare.tx-io", qos: .utility)
    ) {
        self.chunkSize = max(4096, chunkSize)
        self.ioQueue = ioQueue
    }

    static func prepareAttachments(
        urls: [URL],
        configuration: QuickShareConfiguration = .default
    ) throws -> (attachments: [QuickShareAttachment], prepared: [PreparedFile], totalBytes: Int64) {
        guard !urls.isEmpty else {
            throw QuickShareCoreError.unsupportedAttachment("Select at least one file to send.")
        }
        guard urls.count <= configuration.maxAttachmentsPerTransfer else {
            throw QuickShareCoreError.unsupportedAttachment(
                "Selected \(urls.count) files, exceeding limit \(configuration.maxAttachmentsPerTransfer)."
            )
        }

        var attachments: [QuickShareAttachment] = []
        var prepared: [PreparedFile] = []
        var totalBytes: Int64 = 0
        var usedIDs = Set<Int64>()

        do {
            for rawURL in urls {
                guard rawURL.isFileURL else {
                    throw QuickShareCoreError.unsupportedAttachment("Only local files can be sent right now.")
                }

                let resolvedURL = rawURL.resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                    throw QuickShareCoreError.fileIO("File not found: \(rawURL.lastPathComponent)")
                }
                if isDir.boolValue {
                    throw QuickShareCoreError.unsupportedDirectory(
                        "Folders aren't supported by Quick Share yet (\"\(rawURL.lastPathComponent)\"). Select regular files instead."
                    )
                }

                let resourceValues = try resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .typeIdentifierKey])
                guard resourceValues.isRegularFile == true else {
                    throw QuickShareCoreError.unsupportedAttachment("Not a regular file: \(rawURL.lastPathComponent)")
                }

                var st = stat()
                guard stat(resolvedURL.path, &st) == 0 else {
                    throw QuickShareCoreError.fileIO("Cannot stat \"\(rawURL.lastPathComponent)\": \(String(cString: strerror(errno)))")
                }
                let fileSize = Int64(st.st_size)
                guard fileSize >= 0 else {
                    throw QuickShareCoreError.fileIO("Invalid file size for \"\(rawURL.lastPathComponent)\"")
                }

                let (nextTotal, overflow) = totalBytes.addingReportingOverflow(fileSize)
                guard !overflow, nextTotal <= configuration.maxBatchTotalBytes else {
                    throw QuickShareCoreError.unsupportedAttachment("Selected batch exceeds maximum supported size.")
                }
                totalBytes = nextTotal

                let handle = try FileHandle(forReadingFrom: resolvedURL)
                let payloadID = uniquePayloadID(excluding: &usedIDs)
                let mimeType = resolveMimeType(for: resolvedURL, utiIdentifier: resourceValues.typeIdentifier)
                let type = domainAttachmentType(mimeType: mimeType, pathExtension: resolvedURL.pathExtension.lowercased())
                let sanitizedName = sanitizeOutgoingFileName(rawURL.lastPathComponent)

                let attachment = QuickShareAttachment(
                    id: payloadID,
                    fileName: sanitizedName,
                    size: fileSize,
                    mimeType: mimeType,
                    type: type
                )
                attachments.append(attachment)
                prepared.append(PreparedFile(attachment: attachment, fileURL: resolvedURL, handle: handle))
            }
            return (attachments, prepared, totalBytes)
        } catch {
            for item in prepared {
                try? item.handle.close()
            }
            throw error
        }
    }

    func loadPreparedFiles(_ files: [PreparedFile], totalBytes: Int64) {
        self.preparedFiles = files
        self.totalBytesToSend = totalBytes
        self.totalBytesSent = 0
        self.currentIndex = 0
        self.isAborted = false
    }

    var currentProgressInfo: (fileIndex: Int, fileName: String?, bytesSent: Int64, totalBytes: Int64) {
        let name = currentIndex < preparedFiles.count ? preparedFiles[currentIndex].attachment.fileName : nil
        return (min(currentIndex + 1, max(1, preparedFiles.count)), name, totalBytesSent, totalBytesToSend)
    }

    enum NextStep {
        case chunk(payloadID: Int64, totalSize: Int64, offset: Int64, data: Data, sendTrailingEOF: Bool)
        case finishedAll
    }

    /// Reads the next chunk from the current file asynchronously off the session queue.
    func readNextStep(
        completionQueue: DispatchQueue,
        completion: @escaping (Result<NextStep, Error>) -> Void
    ) {
        guard !isAborted else { return }

        while currentIndex < preparedFiles.count && preparedFiles[currentIndex].sentDataEOF {
            try? preparedFiles[currentIndex].handle.close()
            currentIndex += 1
        }

        guard currentIndex < preparedFiles.count else {
            completionQueue.async { completion(.success(.finishedAll)) }
            return
        }

        let idx = currentIndex
        let file = preparedFiles[idx]
        let remaining = file.attachment.size - file.bytesSent

        // Handle 0-byte file cleanly without treating EOF read as an I/O error
        if file.attachment.size == 0 {
            preparedFiles[idx].sentDataEOF = true
            ioQueue.async {
                var st = stat()
                guard fstat(file.handle.fileDescriptor, &st) == 0, Int64(st.st_size) == 0 else {
                    completionQueue.async {
                        completion(.failure(QuickShareCoreError.fileModifiedDuringTransfer(file.attachment.fileName)))
                    }
                    return
                }
                try? file.handle.close()
                completionQueue.async {
                    completion(.success(.chunk(
                        payloadID: file.attachment.id,
                        totalSize: 0,
                        offset: 0,
                        data: Data(),
                        sendTrailingEOF: true
                    )))
                }
            }
            return
        }

        guard remaining > 0 else {
            preparedFiles[idx].sentDataEOF = true
            try? file.handle.close()
            readNextStep(completionQueue: completionQueue, completion: completion)
            return
        }

        let toRead = Int(min(Int64(chunkSize), remaining))
        let offset = file.bytesSent

        ioQueue.async {
            do {
                var st = stat()
                guard fstat(file.handle.fileDescriptor, &st) == 0,
                      Int64(st.st_size) == file.attachment.size else {
                    throw QuickShareCoreError.fileModifiedDuringTransfer(file.attachment.fileName)
                }

                guard let data = try file.handle.read(upToCount: toRead), !data.isEmpty else {
                    throw QuickShareCoreError.fileModifiedDuringTransfer(file.attachment.fileName)
                }

                let newOffset = offset + Int64(data.count)
                let reachedEnd = newOffset == file.attachment.size
                if reachedEnd {
                    var postStat = stat()
                    guard fstat(file.handle.fileDescriptor, &postStat) == 0,
                          Int64(postStat.st_size) == file.attachment.size else {
                        throw QuickShareCoreError.fileModifiedDuringTransfer(file.attachment.fileName)
                    }
                    try file.handle.close()
                }

                completionQueue.async {
                    guard !self.isAborted, idx < self.preparedFiles.count else { return }
                    self.preparedFiles[idx].bytesSent = newOffset
                    self.totalBytesSent += Int64(data.count)
                    if reachedEnd {
                        self.preparedFiles[idx].sentDataEOF = true
                    }
                    completion(.success(.chunk(
                        payloadID: file.attachment.id,
                        totalSize: file.attachment.size,
                        offset: offset,
                        data: data,
                        sendTrailingEOF: reachedEnd
                    )))
                }
            } catch {
                completionQueue.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func closeAllHandles() {
        isAborted = true
        let handles = preparedFiles.map(\.handle)
        preparedFiles.removeAll()
        ioQueue.async {
            for handle in handles {
                try? handle.close()
            }
        }
    }

    private static func uniquePayloadID(excluding used: inout Set<Int64>) -> Int64 {
        while true {
            let candidate = Int64.random(in: 1...Int64.max)
            if used.insert(candidate).inserted {
                return candidate
            }
        }
    }

    private static func sanitizeOutgoingFileName(_ name: String) -> String {
        let trimmed = name.replacingOccurrences(of: "[\\\\/\\?%\\*:\\|\"<>=\0]", with: "_", options: .regularExpression)
        return trimmed.isEmpty ? "file" : trimmed
    }

    private static func resolveMimeType(for url: URL, utiIdentifier: String?) -> String {
        if let utiIdentifier, let utType = UTType(utiIdentifier), let mime = utType.preferredMIMEType {
            return mime
        }
        if let extType = UTType(filenameExtension: url.pathExtension), let mime = extType.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    private static func domainAttachmentType(mimeType: String, pathExtension: String) -> QuickShareAttachmentType {
        if mimeType.hasPrefix("image/") { return .image }
        if mimeType.hasPrefix("video/") { return .video }
        if mimeType.hasPrefix("audio/") { return .audio }
        if pathExtension == "apk" { return .androidApp }
        if mimeType == "text/vcard" || mimeType == "text/x-vcard" || pathExtension == "vcf" { return .contactCard }
        if mimeType.hasPrefix("text/") || mimeType == "application/pdf" { return .document }
        return .unknown
    }
}
