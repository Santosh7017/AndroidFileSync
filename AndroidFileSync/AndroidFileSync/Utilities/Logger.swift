enum LogLevel: Sendable {
    case debug, info, warning, error
}

internal import Combine
import Foundation
import Darwin

/// Module-wide print gate for release builds. Keeps existing `print(...)` call sites
/// but silences them unless diagnostics is explicitly enabled.
@inline(__always)
func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    guard DiagnosticsControl.isEnabled else { return }
    let message = items.map { String(describing: $0) }.joined(separator: separator)
    Swift.print(message, terminator: terminator)
}

final class DiagnosticsControl: ObservableObject {
    static let shared = DiagnosticsControl()
    static let userDefaultsKey = "diagnosticsControlEnabled"
    private static let generationLock = NSLock()
    private static var currentGeneration = UUID()

    static var loggingGeneration: UUID {
        generationLock.lock()
        defer { generationLock.unlock() }
        return currentGeneration
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: userDefaultsKey) as? Bool ?? false
    }

    @Published var isEnabled: Bool {
        didSet {
            if oldValue != isEnabled {
                Self.generationLock.lock()
                Self.currentGeneration = UUID()
                Self.generationLock.unlock()
            }
            UserDefaults.standard.set(isEnabled, forKey: Self.userDefaultsKey)
        }
    }

    private init() {
        self.isEnabled = Self.isEnabled
    }
}

class AppLogger {
    private static let logQueue = DispatchQueue(label: "com.santosh.AndroidFileSync.logQueue")
    private static let logFileLock = NSLock()
    private static let errorLock = NSLock()
    private static var cachedLogFileURL: URL?
    private static var storedFileWriteError: String?

    static var fileWriteError: String? {
        errorLock.lock()
        defer { errorLock.unlock() }
        return storedFileWriteError
    }

    private static func recordWriteResult(error: Error?) {
        errorLock.lock()
        storedFileWriteError = error == nil ? nil
            : "Diagnostic logs could not be saved. Check free disk space and Application Support folder permissions."
        errorLock.unlock()
    }

    private static func append(_ data: Data, to url: URL) {
        do {
            try DiagnosticLogFile.append(data, to: url)
            recordWriteResult(error: nil)
        } catch {
            recordWriteResult(error: error)
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    static var isEnabled: Bool {
        DiagnosticsControl.isEnabled
    }

    static var logFileURL: URL? {
        guard isEnabled else { return nil }
        logFileLock.lock()
        defer { logFileLock.unlock() }
        if let cachedLogFileURL { return cachedLogFileURL }

        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let appDir = appSupport.appendingPathComponent("AndroidFileSync", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let values = try appDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appDir.path)
            let fileURL = appDir.appendingPathComponent("app.log")
            try DiagnosticLogFile.append(Data(), to: fileURL)
            recordWriteResult(error: nil)
            cachedLogFileURL = fileURL
            return fileURL
        } catch {
            recordWriteResult(error: error)
            return nil
        }
    }

    /// Adds a session separator to the log file and rotates if needed.
    static func addSessionSeparator() {
        guard isEnabled else { return }
        let generation = DiagnosticsControl.loggingGeneration
        logQueue.async {
            guard isEnabled, generation == DiagnosticsControl.loggingGeneration else { return }
            guard let url = logFileURL else { return }

            let ts = timestampFormatter.string(from: Date())
            let separator = "\n\n" + String(repeating: "═", count: 72) + "\n"
                + "  NEW SESSION — \(ts)\n"
                + String(repeating: "═", count: 72) + "\n\n"

            if let data = separator.data(using: .utf8) {
                append(data, to: url)
            }
        }
    }

    static func log(_ message: @autoclosure () -> String, level: LogLevel = .info) {
        guard isEnabled else { return }
        let generation = DiagnosticsControl.loggingGeneration

        let prefix: String
        switch level {
        case .debug: prefix = "🔍"
        case .info: prefix = "ℹ️"
        case .warning: prefix = "⚠️"
        case .error: prefix = "❌"
        }

        let resolvedMessage = message()
        let timestamp = Date()

        logQueue.async {
            guard isEnabled, generation == DiagnosticsControl.loggingGeneration else { return }
            // Protocol and discovery callbacks run on separate queues. Keep the
            // shared formatter and file appends on the same serial queue.
            let ts = timestampFormatter.string(from: timestamp)
            let logString = "[\(ts)] \(prefix) \(resolvedMessage)"
            print(logString)
            guard let url = logFileURL else { return }
            let line = logString + "\n"
            if let data = line.data(using: .utf8) {
                append(data, to: url)
            }
        }
    }

    /// UI callers can reveal or copy the log only after prior records are written.
    static func flush() {
        dispatchPrecondition(condition: .notOnQueue(logQueue))
        logQueue.sync {}
    }
}

/// Runs on AppLogger's serial queue. Securely append and trim old records during
/// long sessions, without following a replaced log file to another destination.
enum DiagnosticLogFile {
    static func append(_ data: Data, to url: URL, maxBytes: Int = 1_048_576) throws {
        let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        if status.st_size > maxBytes {
            let keep = max(1, maxBytes / 2)
            try handle.seek(toOffset: UInt64(max(0, status.st_size - off_t(keep))))
            let tail = try handle.readToEnd() ?? Data()
            let retained = tail.firstIndex(of: 10).map { Data(tail.suffix(from: tail.index(after: $0))) } ?? Data()
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: retained)
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }
}
