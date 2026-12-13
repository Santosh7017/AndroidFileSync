internal import Combine
import Foundation
import Darwin

nonisolated enum LogLevel: Sendable {
    case debug, info, warning, error
}

@inline(__always)
nonisolated func print(_ items: Any..., separator: String = " ", terminator: String = "\n") {
    guard DiagnosticsControl.isEnabled else { return }
    Swift.print(items.map { String(describing: $0) }.joined(separator: separator), terminator: terminator)
}

nonisolated final class DiagnosticsControl: ObservableObject {
    static let shared = DiagnosticsControl()
    static let userDefaultsKey = "diagnosticsControlEnabled"
    private static let generationLock = NSLock()
    private static var currentGeneration = UUID()

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: userDefaultsKey) as? Bool ?? false
    }
    static var loggingGeneration: UUID {
        generationLock.lock()
        defer { generationLock.unlock() }
        return currentGeneration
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
    private init() { isEnabled = Self.isEnabled }
}

/// Source callbacks can log without depending on MainActor/UI scheduling.
nonisolated final class AppLogger {
    private static let logQueue = DispatchQueue(label: "com.santosh.AndroidFileSync.logQueue")
    private static let logFileLock = NSLock()
    private static let errorLock = NSLock()
    private static var cachedLogFileURL: URL?
    private static var storedFileWriteError: String?
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    static var isEnabled: Bool { DiagnosticsControl.isEnabled }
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
        } catch { recordWriteResult(error: error) }
    }

    static var logFileURL: URL? {
        guard isEnabled else { return nil }
        logFileLock.lock()
        defer { logFileLock.unlock() }
        if let cachedLogFileURL { return cachedLogFileURL }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let directory = support.appendingPathComponent("AndroidFileSync", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let url = directory.appendingPathComponent("app.log")
            try DiagnosticLogFile.append(Data(), to: url)
            recordWriteResult(error: nil)
            cachedLogFileURL = url
            return url
        } catch {
            recordWriteResult(error: error)
            return nil
        }
    }

    static func addSessionSeparator() {
        guard isEnabled else { return }
        let generation = DiagnosticsControl.loggingGeneration
        logQueue.async {
            guard isEnabled, generation == DiagnosticsControl.loggingGeneration, let url = logFileURL else { return }
            let timestamp = timestampFormatter.string(from: Date())
            let line = "\n\n" + String(repeating: "═", count: 72) + "\n  NEW SESSION — \(timestamp)\n" + String(repeating: "═", count: 72) + "\n\n"
            append(Data(line.utf8), to: url)
        }
    }

    static func log(_ message: @autoclosure () -> String, level: LogLevel = .info) {
        guard isEnabled else { return }
        let generation = DiagnosticsControl.loggingGeneration
        let resolved = message()
        let timestamp = Date()
        let prefix: String
        switch level {
        case .debug: prefix = "🔍"
        case .info: prefix = "ℹ️"
        case .warning: prefix = "⚠️"
        case .error: prefix = "❌"
        }
        logQueue.async {
            guard isEnabled, generation == DiagnosticsControl.loggingGeneration else { return }
            let line = "[\(timestampFormatter.string(from: timestamp))] \(prefix) \(resolved)"
            print(line)
            guard let url = logFileURL else { return }
            append(Data((line + "\n").utf8), to: url)
        }
    }

    /// Finder/export callers wait until all prior source records are persisted.
    static func flush() {
        dispatchPrecondition(condition: .notOnQueue(logQueue))
        logQueue.sync {}
    }
}

/// Serial file writes, owner-only access, bounded retention, no symlink following.
nonisolated enum DiagnosticLogFile {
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
            try handle.seek(toOffset: UInt64(max(0, status.st_size - off_t(max(1, maxBytes / 2)))))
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
