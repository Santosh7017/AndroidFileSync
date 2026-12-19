import Foundation

/// File access through AndroidFileSync's helper app (source in AndroidHelper/), for
/// firmware whose storage mount denies adb's shell user.
///
/// The Retroid Pocket 3 (RP3_V1.0.0.75, Android 11) forces sdcardfs and mounts the
/// shell's view of internal storage as 0770 root:media_rw, so `ls`, `adb push`,
/// `adb pull`, every /sdcard alias and every /mnt/runtime view are denied. Ordinary
/// apps keep their normal storage view, so the helper app performs file operations
/// for adb through an exported provider that refuses every caller except the shell
/// and root users.
///
/// Paths travel percent-encoded, so a device path is never shell-quoted and cannot
/// break the `content` tool's `key=value, ` output.
nonisolated struct AndroidStorageHelper {
    typealias Runner = AndroidStorageAccess.Runner
    typealias Installer = @Sendable () async -> AndroidStorageAccess.Result

    static let packageName = "com.santosh.androidfilesync.helper"
    static let authority = packageName + ".storage"
    /// Matches StorageProvider.VERSION. Older helpers are reinstalled by `enable`.
    static let version = 1
    static let apkResourceName = "afs-helper"
    static let providerFailureMarker = "Error while accessing provider"

    struct Entry: Equatable, Sendable {
        let name: String
        let path: String
        let isDirectory: Bool
        let size: UInt64
        let modificationDate: Date?
    }

    struct Status: Equatable, Sendable {
        let version: Int
        let root: String
        let readable: Bool
        let writable: Bool
    }

    struct Failure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    let run: Runner

    // MARK: - Commands

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")

    /// Stricter than android.net.Uri.encode (which leaves ' ( ) ! * alone), so the
    /// result is safe inside single quotes and in an unquoted exec-in/exec-out URI.
    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    static func fileURI(_ path: String) -> String { "content://\(authority)/file/\(encode(path))" }

    static func listCommand(_ path: String) -> String {
        "content query --uri content://\(authority)/list/\(encode(path))"
    }

    static func callCommand(_ method: String, _ paths: [String] = []) -> String {
        let command = "content call --uri content://\(authority) --method \(method)"
        return paths.isEmpty ? command : command + " --arg '\(paths.map(encode).joined(separator: " "))'"
    }

    /// `adb exec-out` keeps the bytes binary-clean; errors arrive in the same stream.
    static func readArgs(_ path: String) -> [String] { ["exec-out", "content", "read", "--uri", fileURI(path)] }
    /// `adb exec-in` streams stdin to the helper unmodified.
    static func writeArgs(_ path: String) -> [String] { ["exec-in", "content", "write", "--uri", fileURI(path)] }

    static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    // MARK: - Parsing

    /// The `content` tool prints provider exceptions instead of failing its exit code.
    static func providerError(in output: String) -> Failure? {
        guard let marker = output.range(of: providerFailureMarker) else { return nil }
        let detail = output[marker.upperBound...].split(separator: "\n")
            .first { $0.contains("Exception") }
            .map { line -> String in
                guard let colon = line.range(of: ": ") else { return String(line) }
                return String(line[colon.upperBound...])
            }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = (detail + " " + output).lowercased()
        if lower.contains("could not find provider") || lower.contains("unknown authority") {
            return Failure(message: "The AndroidFileSync storage helper is not installed on this device.")
        }
        if lower.contains("no such file") { return Failure(message: "No such file or directory") }
        if lower.contains("permission denied") { return Failure(message: "Permission denied") }
        return Failure(message: detail.isEmpty ? "The storage helper did not respond." : detail)
    }

    /// Splits `a=1, b=x%2Cy` (values are numeric or percent-encoded, so never contain ", ").
    static func fields(_ text: Substring) -> [String: String] {
        var result: [String: String] = [:]
        for pair in text.components(separatedBy: ", ") {
            guard let equals = pair.firstIndex(of: "=") else { continue }
            result[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
        }
        return result
    }

    static func parseListing(_ output: String, in directory: String) throws -> [Entry] {
        if let failure = providerError(in: output) { throw failure }
        var entries: [Entry] = []
        for line in output.split(separator: "\n") {
            let line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard line.hasPrefix("Row: "), let space = line.dropFirst(5).firstIndex(of: " ") else { continue }
            let values = fields(line[line.index(after: space)...])
            guard let encoded = values["n"], let name = encoded.removingPercentEncoding, !name.isEmpty,
                  name != ".", name != "..", !name.contains("/") else { continue }
            entries.append(Entry(
                name: name, path: join(directory, name), isDirectory: values["d"] == "1",
                size: UInt64(values["s"] ?? "") ?? 0,
                modificationDate: date(values["m"])))
        }
        guard !entries.isEmpty || output.contains("No result found") else {
            throw Failure(message: "The storage helper returned an unreadable listing.")
        }
        return entries
    }

    static func parseCall(_ output: String) throws -> [String: String] {
        if let failure = providerError(in: output) { throw failure }
        guard let start = output.range(of: "Bundle[{"),
              let end = output.range(of: "}]", options: .backwards), start.upperBound <= end.lowerBound else {
            throw Failure(message: "The storage helper did not respond.")
        }
        let values = fields(output[start.upperBound..<end.lowerBound])
        guard values["ok"] == "true" else {
            let error = values["error"]?.removingPercentEncoding
            throw Failure(message: error?.isEmpty == false ? error! : "The storage helper request failed.")
        }
        return values
    }

    private static func date(_ milliseconds: String?) -> Date? {
        guard let value = milliseconds.flatMap(Double.init), value > 0 else { return nil }
        return Date(timeIntervalSince1970: value / 1000)
    }

    // MARK: - Operations

    func call(_ method: String, _ paths: [String] = []) async throws -> [String: String] {
        try Task.checkCancellation()
        let result = await run(Self.callCommand(method, paths))
        try Task.checkCancellation()
        return try Self.parseCall(result.output + "\n" + result.error)
    }

    /// nil when the helper is missing, outdated beyond parsing, or unreachable.
    func status() async -> Status? {
        guard let values = try? await call("ping"),
              let version = values["version"].flatMap(Int.init),
              let root = values["root"]?.removingPercentEncoding else { return nil }
        return Status(version: version, root: root,
                      readable: values["readable"] == "true", writable: values["writable"] == "true")
    }

    func list(_ path: String) async throws -> [Entry] {
        try Task.checkCancellation()
        let result = await run(Self.listCommand(path))
        try Task.checkCancellation()
        return try Self.parseListing(result.output + "\n" + result.error, in: path)
    }

    /// nil when nothing exists at `path`.
    func stat(_ path: String) async throws -> Entry? {
        let values = try await call("stat", [path])
        guard values["exists"] == "true" else { return nil }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return Entry(name: name, path: path, isDirectory: values["dir"] == "true",
                     size: UInt64(values["s"] ?? "") ?? 0, modificationDate: Self.date(values["m"]))
    }

    func makeDirectory(_ path: String) async throws { _ = try await call("mkdir", [path]) }
    func delete(_ path: String) async throws { _ = try await call("delete", [path]) }
    func rename(_ source: String, to destination: String) async throws { _ = try await call("rename", [source, destination]) }
    func copy(_ source: String, to destination: String) async throws { _ = try await call("copy", [source, destination]) }
    func size(_ path: String) async throws -> UInt64 { UInt64(try await call("size", [path])["size"] ?? "") ?? 0 }

    /// Installs or updates the helper and grants it storage access, then proves that
    /// it can write. Only the user's "Fix storage access" button reaches this.
    func enable(install: Installer) async throws -> Status {
        if let status = await status(), status.version >= Self.version, status.readable, status.writable {
            return status
        }
        try Task.checkCancellation()
        var installed = await install()
        if !Self.installSucceeded(installed) {
            let detail = AndroidStorageAccess.commandError(installed, fallback: "")
            // A helper signed by another build cannot be updated in place.
            if detail.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") || detail.contains("INSTALL_FAILED_VERSION_DOWNGRADE") {
                _ = await run("pm uninstall \(Self.packageName)")
                try Task.checkCancellation()
                installed = await install()
            }
        }
        try Task.checkCancellation()
        guard Self.installSucceeded(installed) else {
            let detail = AndroidStorageAccess.commandError(installed, fallback: "adb install failed")
            throw Failure(message: "AndroidFileSync couldn't install its storage helper on your device (\(detail)). "
                + "If your device asks to allow installing apps over USB, allow it and try again.")
        }
        // `adb install -g` grants runtime permissions; Android 11+ also needs all-files access.
        // Neither change touches the shell user or any other app.
        for command in ["pm grant \(Self.packageName) android.permission.READ_EXTERNAL_STORAGE",
                        "pm grant \(Self.packageName) android.permission.WRITE_EXTERNAL_STORAGE",
                        "appops set --uid \(Self.packageName) MANAGE_EXTERNAL_STORAGE allow",
                        // A running helper keeps the storage view it started with.
                        "am force-stop \(Self.packageName)"] {
            _ = await run(command)
            try Task.checkCancellation()
        }
        guard let status = await status(), status.readable, status.writable else {
            throw Failure(message: "AndroidFileSync installed its storage helper, but Android did not give it file access. "
                + "Restart your device and try Fix storage access again.")
        }
        return status
    }

    static func installSucceeded(_ result: AndroidStorageAccess.Result) -> Bool {
        result.code == 0 && (result.output + result.error).contains("Success")
            && !(result.output + result.error).contains("Failure")
    }

    // MARK: - Active devices

    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeSerials: Set<String> = []

    /// Storage discovery records which devices need the helper; file operations follow it.
    static func setActive(_ active: Bool, serial: String) {
        lock.lock()
        defer { lock.unlock() }
        if active { activeSerials.insert(serial) } else { activeSerials.remove(serial) }
    }

    static func isActive(serial: String?) -> Bool {
        guard let serial else { return false }
        lock.lock()
        defer { lock.unlock() }
        return activeSerials.contains(serial)
    }
}
