import Foundation

/// File operations for devices whose storage the adb shell user cannot reach.
/// Storage discovery marks such a device active in `AndroidStorageHelper`; each
/// public ADBManager file operation then routes here instead of to `adb shell`,
/// `adb push` or `adb pull`.
extension ADBManager {
    /// The helper for the active device, or nil when the shell has direct storage access.
    static var storageHelper: AndroidStorageHelper? {
        guard AndroidStorageHelper.isActive(serial: activeDeviceSerial) else { return nil }
        let adbPath = getADBPath()
        let shell = deviceArgs(["shell"])
        return AndroidStorageHelper { command in
            await Shell.runAsyncWithTimeout(adbPath, args: shell + [command], timeoutSeconds: 120)
        }
    }

    // MARK: - Checks

    /// `[ -e path ]`, also when the shell user cannot see storage.
    static func pathExists(_ path: String) async -> Bool {
        if let helper = storageHelper { return (try? await helper.stat(path)) != nil }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        let (_, output, _) = await Shell.runAsync(getADBPath(),
            args: deviceArgs(["shell", "[ -e '\(escaped)' ] && echo 1 || echo 0"]))
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    /// `[ -d path ]`, also when the shell user cannot see storage.
    static func isDirectoryOnDevice(_ path: String) async -> Bool {
        if let helper = storageHelper { return (try? await helper.stat(path))?.isDirectory == true }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        let (_, output, _) = await Shell.runAsync(getADBPath(),
            args: deviceArgs(["shell", "[ -d '\(escaped)' ] && echo 1 || echo 0"]))
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    // MARK: - Listing

    static func helperListFiles(_ helper: AndroidStorageHelper, path: String) async throws -> [ADBFile] {
        let start = Date()
        let entries = try await helper.list(path)
        AppLogger.log("⚙️ [listFiles] Storage helper listed \(entries.count) entries for \(path) in \(String(format: "%.3fs", Date().timeIntervalSince(start)))")
        return entries.map {
            ADBFile(name: $0.name, path: $0.path, isDirectory: $0.isDirectory,
                    size: $0.size, modificationDate: $0.modificationDate)
        }
    }

    static func helperListAllFilesRecursively(
        _ helper: AndroidStorageHelper, path: String, progressCallback: ((Int) -> Void)?
    ) async throws -> [(devicePath: String, relativePath: String, size: UInt64)] {
        var files: [(devicePath: String, relativePath: String, size: UInt64)] = []
        var pending = [(path, "")]
        while let (directory, relative) = pending.popLast() {
            for entry in try await helper.list(directory) {
                let entryRelative = relative.isEmpty ? entry.name : relative + "/" + entry.name
                if entry.isDirectory {
                    pending.append((entry.path, entryRelative))
                } else {
                    files.append((entry.path, entryRelative, entry.size))
                    progressCallback?(files.count)
                }
            }
        }
        return files
    }

    // MARK: - Transfers

    /// `adb pull -a` semantics: a directory is copied recursively, timestamps are kept,
    /// and an existing local directory receives the item by name.
    static func helperPull(
        _ helper: AndroidStorageHelper, devicePath: String, localPath: String,
        progress: @escaping @Sendable (UInt64, Double) -> Void = { _, _ in },
        cancellationCheck: @escaping @Sendable () -> Bool = { false }
    ) async throws {
        guard let entry = try await helper.stat(devicePath) else {
            throw AndroidStorageHelper.Failure(message: "No such file or directory")
        }
        var isDirectory: ObjCBool = false
        let target = FileManager.default.fileExists(atPath: localPath, isDirectory: &isDirectory) && isDirectory.boolValue
            ? (localPath as NSString).appendingPathComponent(entry.name) : localPath
        let meter = TransferMeter(progress)
        try await pull(helper, entry: entry, to: target, meter: meter, cancellationCheck: cancellationCheck)
        meter.finish()
    }

    private static func pull(
        _ helper: AndroidStorageHelper, entry: AndroidStorageHelper.Entry, to localPath: String,
        meter: TransferMeter, cancellationCheck: @escaping @Sendable () -> Bool
    ) async throws {
        if entry.isDirectory {
            try FileManager.default.createDirectory(atPath: localPath, withIntermediateDirectories: true)
            for child in try await helper.list(entry.path) {
                try await pull(helper, entry: child, to: (localPath as NSString).appendingPathComponent(child.name),
                               meter: meter, cancellationCheck: cancellationCheck)
            }
        } else {
            let args = deviceArgs(AndroidStorageHelper.readArgs(entry.path))
            let job = StorageHelperTransfer(adbPath: getADBPath(), args: args, environment: Shell.environment(for: args),
                                            meter: meter, cancellationCheck: cancellationCheck)
            try await job.perform { try $0.read(to: localPath, expectedSize: entry.size) }
        }
        if let date = entry.modificationDate {
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: localPath)
        }
    }

    /// `adb push` semantics: directories are copied recursively and an existing
    /// device directory receives the item by name. Every file's size is verified.
    static func helperPush(
        _ helper: AndroidStorageHelper, localPath: String, devicePath: String,
        progress: @escaping @Sendable (UInt64, Double) -> Void = { _, _ in },
        cancellationCheck: @escaping @Sendable () -> Bool = { false }
    ) async throws {
        var target = devicePath
        var intoDirectory = devicePath.hasSuffix("/")
        if !intoDirectory { intoDirectory = try await helper.stat(devicePath)?.isDirectory == true }
        if intoDirectory {
            target = AndroidStorageHelper.join(devicePath, (localPath as NSString).lastPathComponent)
        }
        let meter = TransferMeter(progress)
        try await push(helper, localPath: localPath, to: target, meter: meter, cancellationCheck: cancellationCheck)
        meter.finish()
    }

    private static func push(
        _ helper: AndroidStorageHelper, localPath: String, to devicePath: String,
        meter: TransferMeter, cancellationCheck: @escaping @Sendable () -> Bool
    ) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localPath, isDirectory: &isDirectory) else {
            throw AndroidStorageHelper.Failure(message: "The file to upload no longer exists.")
        }
        if isDirectory.boolValue {
            try await helper.makeDirectory(devicePath)
            for name in try FileManager.default.contentsOfDirectory(atPath: localPath) {
                try await push(helper, localPath: (localPath as NSString).appendingPathComponent(name),
                               to: AndroidStorageHelper.join(devicePath, name), meter: meter,
                               cancellationCheck: cancellationCheck)
            }
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? UInt64) ?? 0
        let args = deviceArgs(AndroidStorageHelper.writeArgs(devicePath))
        let job = StorageHelperTransfer(adbPath: getADBPath(), args: args, environment: Shell.environment(for: args),
                                        meter: meter, cancellationCheck: cancellationCheck)
        let output = try await job.perform { try $0.write(from: localPath) }
        if let failure = AndroidStorageHelper.providerError(in: output) { throw failure }
        // exec-in has no exit status from the device, so confirm what arrived.
        guard let written = try await helper.stat(devicePath), !written.isDirectory, written.size == size else {
            throw AndroidStorageHelper.Failure(message: "The upload did not complete. Check the device's free space and try again.")
        }
    }

    static func helperPullStream(_ helper: AndroidStorageHelper, devicePath: String, localPath: String)
        -> AsyncThrowingStream<(UInt64, Double), Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await helperPull(helper, devicePath: devicePath, localPath: localPath,
                                         progress: { continuation.yield(($0, $1)) })
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func helperPushStream(
        _ helper: AndroidStorageHelper, localPath: String, devicePath: String,
        cancellationCheck: @escaping () -> Bool
    ) -> AsyncThrowingStream<(UInt64, Double), Error> {
        // Upload managers call the check from their own threads; it only reads a flag.
        nonisolated(unsafe) let isCancelled = cancellationCheck
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await helperPush(helper, localPath: localPath, devicePath: devicePath,
                                         progress: { continuation.yield(($0, $1)) },
                                         cancellationCheck: { isCancelled() })
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: isCancelled() ? CancellationError() : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Drop-in for `adb pull` call sites that expect (exit code, output, error).
    static func pullForPreview(devicePath: String, localPath: String,
                               cancellationCheck: @escaping () -> Bool = { false }) async -> (Int32, String, String)? {
        guard let helper = storageHelper else { return nil }
        nonisolated(unsafe) let isCancelled = cancellationCheck
        do {
            try await helperPull(helper, devicePath: devicePath, localPath: localPath,
                                 cancellationCheck: { isCancelled() })
            return (0, "", "")
        } catch {
            return (1, "", error.localizedDescription)
        }
    }
}
