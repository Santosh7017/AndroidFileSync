import Foundation
import Darwin

/// Safe staging, reservation, capacity checking, and atomic no-overwrite finalization for received files.
public final class ReceivedFileStore: @unchecked Sendable {
    public struct ReservedDestination: Sendable {
        public let payloadID: Int64
        public let attachment: QuickShareAttachment
        public let tempFileURL: URL
        public let finalDestinationURL: URL
    }

    struct ActiveFileState {
        let reserved: ReservedDestination
        let handle: FileHandle
        var bytesWritten: Int64 = 0
        var isFinalized: Bool = false
    }

    private struct ManifestEntry: Codable, Hashable {
        let sessionID: String
        let tempPath: String
        let createdAt: Date
    }

    private let lock = NSLock()
    private var reservedFinalPaths = Set<String>()
    private let manifestURL: URL

    public static let tempFilePrefix = ".AndroidFileSync-QS."
    public static let tempFileSuffix = ".part"

    public init(manifestURL: URL? = nil) {
        self.manifestURL = manifestURL ?? Self.defaultManifestURL()
    }

    public static func defaultDownloadsDirectory() throws -> URL {
        let url = try FileManager.default.url(
            for: .downloadsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return url.resolvingSymlinksInPath()
    }

    public static func defaultManifestURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("AndroidFileSync", isDirectory: true)
            .appendingPathComponent("QuickShare", isDirectory: true)
            .appendingPathComponent("pending-temp-files.json", isDirectory: false)
    }

    /// Rejects empty names, path separators, traversal components, NUL/control bytes, and overlong names.
    public static func validateIncomingFileName(_ name: String) throws {
        guard !name.isEmpty else {
            throw QuickShareCoreError.invalidFileName(name)
        }
        guard name != ".", name != ".." else {
            throw QuickShareCoreError.invalidFileName(name)
        }
        guard !name.hasPrefix("/") else {
            throw QuickShareCoreError.invalidFileName(name)
        }
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            throw QuickShareCoreError.invalidFileName(name)
        }
        for scalar in name.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw QuickShareCoreError.invalidFileName(name)
            }
        }
        guard name.utf8.count <= 255 else {
            throw QuickShareCoreError.invalidFileName(name)
        }
    }

    public static func validateDestinationDirectory(_ directory: URL) throws -> URL {
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        var st = stat()
        guard lstat(resolved.path, &st) == 0 else {
            throw QuickShareCoreError.destinationUnavailable("Folder does not exist: \(resolved.path)")
        }
        let mode = st.st_mode & S_IFMT
        guard mode == S_IFDIR else {
            throw QuickShareCoreError.destinationUnavailable("Destination is not a directory: \(resolved.path)")
        }
        guard access(resolved.path, W_OK | X_OK) == 0 else {
            throw QuickShareCoreError.destinationUnavailable("No write permission for \(resolved.path)")
        }
        return resolved
    }

    public static func availableCapacityBytes(at directory: URL) throws -> Int64 {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]
        let values = try directory.resourceValues(forKeys: keys)
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values.volumeAvailableCapacity {
            return Int64(standard)
        }
        throw QuickShareCoreError.destinationUnavailable("Unable to inspect free space at \(directory.path)")
    }

    public static func checkAvailableSpace(
        forTotalBytes totalBytes: Int64,
        marginBytes: Int64,
        at directory: URL
    ) throws {
        let resolvedDir = try validateDestinationDirectory(directory)
        let (required, overflowed) = totalBytes.addingReportingOverflow(max(0, marginBytes))
        guard !overflowed else {
            throw QuickShareCoreError.insufficientStorage(required: Int64.max, available: 0)
        }
        if let available = try? availableCapacityBytes(at: resolvedDir), available < required {
            throw QuickShareCoreError.insufficientStorage(required: required, available: available)
        }
    }

    /// Reserves unique final URLs, checks capacity + margin, and creates exclusive temp files in the destination filesystem.
    func prepareAndOpenBatch(
        attachments: [QuickShareAttachment],
        totalBytes: Int64,
        destinationDirectory: URL,
        sessionID: UUID,
        marginBytes: Int64
    ) throws -> [Int64: ActiveFileState] {
        let resolvedDir = try Self.validateDestinationDirectory(destinationDirectory)
        try Self.checkAvailableSpace(forTotalBytes: totalBytes, marginBytes: marginBytes, at: resolvedDir)

        for item in attachments {
            try Self.validateIncomingFileName(item.fileName)
        }

        var openedStates: [Int64: ActiveFileState] = [:]
        var reservedForRollback: [ReservedDestination] = []

        do {
            for item in attachments {
                let finalURL = try reserveUniqueDestinationURL(for: item.fileName, in: resolvedDir)
                let sanitizedSession = sessionID.uuidString
                let tempName = "\(Self.tempFilePrefix)\(sanitizedSession).\(item.id).\(UUID().uuidString.prefix(8))\(Self.tempFileSuffix)"
                let tempURL = resolvedDir.appendingPathComponent(tempName, isDirectory: false)

                let reserved = ReservedDestination(
                    payloadID: item.id,
                    attachment: item,
                    tempFileURL: tempURL,
                    finalDestinationURL: finalURL
                )
                reservedForRollback.append(reserved)

                recordManifestEntry(ManifestEntry(sessionID: sanitizedSession, tempPath: tempURL.path, createdAt: Date()))

                let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard fd >= 0 else {
                    let errMsg = String(cString: strerror(errno))
                    throw QuickShareCoreError.fileIO("Unable to create temporary file: \(errMsg)")
                }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                openedStates[item.id] = ActiveFileState(reserved: reserved, handle: handle)
            }
            return openedStates
        } catch {
            // Close already opened handles and roll back all reservations & temp files
            for state in openedStates.values {
                try? state.handle.close()
            }
            abortAndDeleteTempFiles(reservedForRollback)
            throw error
        }
    }

    /// Atomically moves an already-closed temp file into its unique final path using `renamex_np(..., RENAME_EXCL)`.
    func finalizeFile(_ reserved: ReservedDestination) throws -> URL {
        var st = stat()
        guard lstat(reserved.tempFileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw QuickShareCoreError.fileIO("Temporary file missing or altered before finalization")
        }

        var candidate = reserved.finalDestinationURL
        let directory = candidate.deletingLastPathComponent()
        let fileName = reserved.attachment.fileName

        for attempt in 0..<10_000 {
            if attempt > 0 {
                candidate = directory.appendingPathComponent(Self.suffixedFileName(fileName, counter: attempt), isDirectory: false)
            }
            let rc = reserved.tempFileURL.path.withCString { srcPtr in
                candidate.path.withCString { dstPtr in
                    renamex_np(srcPtr, dstPtr, UInt32(RENAME_EXCL))
                }
            }
            if rc == 0 {
                releaseReservation(path: reserved.finalDestinationURL.path)
                releaseReservation(path: candidate.path)
                removeManifestEntry(tempPath: reserved.tempFileURL.path)
                return candidate
            }
            if errno != EEXIST {
                let errMsg = String(cString: strerror(errno))
                throw QuickShareCoreError.fileIO("Failed saving \"\(candidate.lastPathComponent)\": \(errMsg)")
            }
        }
        throw QuickShareCoreError.fileIO("Could not allocate unique destination filename for \"\(fileName)\"")
    }

    func abortAndDeleteTempFiles(_ reservedList: [ReservedDestination]) {
        for reserved in reservedList {
            deleteSingleTempFile(reserved.tempFileURL)
            releaseReservation(path: reserved.finalDestinationURL.path)
            removeManifestEntry(tempPath: reserved.tempFileURL.path)
        }
    }

    @discardableResult
    public func cleanupStaleTemporaryFiles() -> Int {
        lock.lock()
        let entries = loadManifestLocked()
        lock.unlock()

        var removedCount = 0
        var surviving: [ManifestEntry] = []

        for entry in entries {
            let url = URL(fileURLWithPath: entry.tempPath)
            let name = url.lastPathComponent
            guard name.hasPrefix(Self.tempFilePrefix), name.hasSuffix(Self.tempFileSuffix) else {
                continue
            }
            var st = stat()
            if lstat(url.path, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFREG {
                    if unlink(url.path) == 0 {
                        removedCount += 1
                    } else if errno != ENOENT {
                        surviving.append(entry)
                    }
                }
            }
        }

        lock.lock()
        saveManifestLocked(surviving)
        lock.unlock()
        return removedCount
    }

    private func reserveUniqueDestinationURL(for fileName: String, in directory: URL) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        for counter in 0..<10_000 {
            let candidateName = counter == 0 ? fileName : Self.suffixedFileName(fileName, counter: counter)
            let candidateURL = directory.appendingPathComponent(candidateName, isDirectory: false)
            let candidatePath = candidateURL.path
            var st = stat()
            let existsOnDisk = (lstat(candidatePath, &st) == 0)
            if !existsOnDisk && !reservedFinalPaths.contains(candidatePath) {
                reservedFinalPaths.insert(candidatePath)
                return candidateURL
            }
        }
        throw QuickShareCoreError.fileIO("Too many existing files collide with \"\(fileName)\"")
    }

    private func releaseReservation(path: String) {
        lock.lock()
        reservedFinalPaths.remove(path)
        lock.unlock()
    }

    private func deleteSingleTempFile(_ url: URL) {
        let name = url.lastPathComponent
        guard name.hasPrefix(Self.tempFilePrefix), name.hasSuffix(Self.tempFileSuffix) else { return }
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
            _ = unlink(url.path)
        }
    }

    static func suffixedFileName(_ original: String, counter: Int) -> String {
        let ns = original as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let suffix = " (\(counter))"
        let extWithDot = ext.isEmpty ? "" : ".\(ext)"
        let maxStemBytes = max(1, 255 - suffix.utf8.count - extWithDot.utf8.count)
        let boundedStem = QuickShareEndpointInfo.truncateUTF8PreservingBoundaries(stem, maxBytes: maxStemBytes)
        return "\(boundedStem)\(suffix)\(extWithDot)"
    }

    private func recordManifestEntry(_ entry: ManifestEntry) {
        lock.lock()
        var entries = loadManifestLocked()
        if !entries.contains(entry) {
            entries.append(entry)
            saveManifestLocked(entries)
        }
        lock.unlock()
    }

    private func removeManifestEntry(tempPath: String) {
        lock.lock()
        var entries = loadManifestLocked()
        entries.removeAll { $0.tempPath == tempPath }
        saveManifestLocked(entries)
        lock.unlock()
    }

    private func loadManifestLocked() -> [ManifestEntry] {
        guard let data = try? Data(contentsOf: manifestURL),
              let entries = try? JSONDecoder().decode([ManifestEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private func saveManifestLocked(_ entries: [ManifestEntry]) {
        let dir = manifestURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: manifestURL)
            return
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }
}
