import Foundation

/// Throttled progress in the (bytes so far, MB/s) shape the transfer UI expects.
nonisolated final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let report: @Sendable (UInt64, Double) -> Void
    private var total: UInt64 = 0
    private var lastBytes: UInt64 = 0
    private var lastTime = Date()

    init(_ report: @escaping @Sendable (UInt64, Double) -> Void) { self.report = report }

    func add(_ bytes: Int) {
        lock.lock()
        total += UInt64(bytes)
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTime)
        guard elapsed >= 0.1 else { lock.unlock(); return }
        let speed = Double(total - lastBytes) / elapsed / (1024 * 1024)
        let current = total
        lastBytes = total
        lastTime = now
        lock.unlock()
        report(current, speed)
    }

    func finish() {
        lock.lock()
        let current = total
        lock.unlock()
        report(current, 0)
    }
}

/// One `adb exec-out` or `adb exec-in` stream, run off the main actor.
nonisolated struct StorageHelperTransfer: @unchecked Sendable {
    let adbPath: String
    let args: [String]
    let environment: [String: String]
    let meter: TransferMeter
    let cancellationCheck: @Sendable () -> Bool

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    func perform<T: Sendable>(_ body: @escaping @Sendable (Context) throws -> T) async throws -> T {
        let cancelled = Flag()
        let context = Context(job: self, isCancelled: { cancelled.isSet || cancellationCheck() })
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try body(context) })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    struct Context: @unchecked Sendable {
        let job: StorageHelperTransfer
        let isCancelled: () -> Bool

        private func makeProcess() -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: job.adbPath)
            process.arguments = job.args
            process.environment = job.environment
            return process
        }

        /// Streams stdout into `localPath`. On failure the partial file is removed.
        func read(to localPath: String, expectedSize: UInt64) throws {
            guard FileManager.default.createFile(atPath: localPath, contents: nil),
                  let file = FileHandle(forWritingAtPath: localPath) else {
                throw AndroidStorageHelper.Failure(message: "Couldn't create \(localPath)")
            }
            let process = makeProcess()
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            var received: UInt64 = 0
            var failure: Error?
            do {
                try AppProcessLifecycle.run(process)
                defer { AppProcessLifecycle.didExit(process) }
                let source = stdout.fileHandleForReading
                while true {
                    if isCancelled() { process.terminate(); failure = CancellationError(); break }
                    let data = source.availableData
                    if data.isEmpty { break }
                    try file.write(contentsOf: data)
                    received += UInt64(data.count)
                    job.meter.add(data.count)
                }
                process.waitUntilExit()
            } catch {
                failure = error
            }
            try? file.close()
            let adbError = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if failure == nil, received != expectedSize {
                // exec-out carries the content tool's error text in place of the file.
                let head = (try? FileHandle(forReadingFrom: URL(fileURLWithPath: localPath)).read(upToCount: 4096))
                    .flatMap { $0 }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                failure = AndroidStorageHelper.providerError(in: head)
                    ?? AndroidStorageHelper.Failure(message: adbError.isEmpty
                        ? "The download did not complete (\(received) of \(expectedSize) bytes)." : adbError)
            }
            if let failure {
                try? FileManager.default.removeItem(atPath: localPath)
                throw failure
            }
        }

        /// Streams `localPath` to stdin and returns everything adb printed.
        func write(from localPath: String) throws -> String {
            guard let file = FileHandle(forReadingAtPath: localPath) else {
                throw AndroidStorageHelper.Failure(message: "Couldn't read \(localPath)")
            }
            defer { try? file.close() }
            let process = makeProcess()
            let stdin = Pipe()
            let output = Pipe()
            process.standardInput = stdin
            process.standardOutput = output
            process.standardError = output
            // If adb exits early, report the error instead of being killed by SIGPIPE.
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            let collected = OutputCollector(output.fileHandleForReading)
            var failure: Error?
            do {
                try AppProcessLifecycle.run(process)
                defer { AppProcessLifecycle.didExit(process) }
                let sink = stdin.fileHandleForWriting
                while true {
                    if isCancelled() { process.terminate(); failure = CancellationError(); break }
                    guard let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
                    do { try sink.write(contentsOf: chunk) } catch { break } // adb exited; its output explains why.
                    job.meter.add(chunk.count)
                }
                try? sink.close()
                process.waitUntilExit()
            } catch {
                failure = error
            }
            let text = collected.finish()
            if let failure { throw failure }
            return text
        }
    }

    /// Drains a pipe on its own thread so a chatty process cannot block on a full pipe.
    private final class OutputCollector: @unchecked Sendable {
        private let group = DispatchGroup()
        private var data = Data()

        init(_ handle: FileHandle) {
            group.enter()
            DispatchQueue.global(qos: .utility).async { [self] in
                data = handle.readDataToEndOfFile()
                group.leave()
            }
        }

        func finish() -> String {
            group.wait()
            return String(data: data, encoding: .utf8) ?? ""
        }
    }
}
