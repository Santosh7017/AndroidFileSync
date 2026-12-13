// Compile with AndroidFilePromiseDelegate.swift to exercise real file promises
// using an isolated download service, without requiring a connected phone.
import AppKit
import UniformTypeIdentifiers

struct UnifiedFile {
    let name: String
    let path: String
    let isDirectory: Bool
    let size: UInt64
}

enum ADBManager {
    static var activeDeviceSerial: String?
}

enum AppLogger {
    enum Level { case error }
    static func log(_ message: String, level: Level) {}
}

final class DownloadManager {
    enum Outcome { case success, failure, cancellation }
    struct Request {
        let serial: String?
        let transferID: String?
        let size: UInt64
    }
    var outcome = Outcome.success
    var requests: [Request] = []

    func downloadFile(devicePath: String, fileName: String, fileSize: UInt64,
                      to localPath: String, deviceSerial: String?, transferID: String?) async throws {
        requests.append(Request(serial: deviceSerial, transferID: transferID, size: fileSize))
        let destination = URL(fileURLWithPath: localPath)
        if fileSize == 0 {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            try Data("folder contents".utf8).write(to: destination.appendingPathComponent("child.txt"))
        } else {
            try Data("file contents".utf8).write(to: destination)
        }
        // Suspend so simultaneous promises overlap and exercise delegate retention.
        try await Task.sleep(nanoseconds: 10_000_000)
        switch outcome {
        case .success: break
        case .failure: throw NSError(domain: "FakeDownload", code: 1)
        case .cancellation: throw CancellationError()
        }
    }
}

@main
struct DragAndDropTests {
    @MainActor
    static func fulfill(_ provider: NSFilePromiseProvider, at destination: URL) async -> Error? {
        guard let delegate = provider.delegate else {
            preconditionFailure("The provider must retain its delegate through userInfo")
        }
        return await withCheckedContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: destination) { error in
                // A consumer must observe a clean destination when completion runs.
                let names = try! FileManager.default.contentsOfDirectory(
                    atPath: destination.deletingLastPathComponent().path
                )
                precondition(!names.contains { $0.hasPrefix(".androidfilesync-") })
                continuation.resume(returning: error)
            }
        }
    }

    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afs-drag-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = UnifiedFile(name: "sample.txt", path: "/sdcard/sample.txt", isDirectory: false, size: 13)
        let folder = UnifiedFile(name: "folder", path: "/sdcard/folder", isDirectory: true, size: 4096)
        let manager = DownloadManager()

        ADBManager.activeDeviceSerial = nil
        precondition(AndroidFilePromiseDelegate.providers(for: [file], downloadManager: manager).isEmpty)
        ADBManager.activeDeviceSerial = "source-phone"
        let providers = AndroidFilePromiseDelegate.providers(for: [file, folder], downloadManager: manager)
        precondition(providers.count == 2)
        precondition(manager.requests.isEmpty, "Starting a drag must not download anything")
        precondition(providers[1].fileType == UTType.folder.identifier)
        precondition(providers[0].delegate!.filePromiseProvider(
            providers[0], fileNameForType: providers[0].fileType
        ) == file.name)

        // Changing the active device after dragging must not change the source.
        ADBManager.activeDeviceSerial = "another-phone"
        let fileDestination = root.appendingPathComponent(file.name)
        let fileError = await fulfill(providers[0], at: fileDestination)
        precondition(fileError == nil)
        let fileContents = try String(contentsOf: fileDestination, encoding: .utf8)
        precondition(fileContents == "file contents")
        precondition(manager.requests[0].serial == "source-phone")
        let folderDestination = root.appendingPathComponent(folder.name, isDirectory: true)
        let folderError = await fulfill(providers[1], at: folderDestination)
        precondition(folderError == nil)
        precondition(manager.requests[1].size == 0, "Directory metadata is not its transfer size")
        precondition(FileManager.default.fileExists(atPath: folderDestination.appendingPathComponent("child.txt").path))

        // Two promises for the same source need separate cancellation/progress IDs.
        let duplicates = AndroidFilePromiseDelegate.providers(for: [file, file], downloadManager: manager)
        let firstRoot = root.appendingPathComponent("first", isDirectory: true)
        let secondRoot = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: false)
        async let firstError = fulfill(duplicates[0], at: firstRoot.appendingPathComponent(file.name))
        async let secondError = fulfill(duplicates[1], at: secondRoot.appendingPathComponent(file.name))
        let errors = await (firstError, secondError)
        precondition(errors.0 == nil && errors.1 == nil)
        let ids = manager.requests.compactMap(\.transferID)
        precondition(ids.count == 4 && Set(ids).count == 4)

        // Existing destinations must survive a collision unchanged.
        try Data("keep existing".utf8).write(to: fileDestination)
        let collisionError = await fulfill(duplicates[0], at: fileDestination)
        precondition(collisionError != nil)
        let existingContents = try String(contentsOf: fileDestination, encoding: .utf8)
        precondition(existingContents == "keep existing")

        manager.outcome = .failure
        let failedDestination = root.appendingPathComponent("failed.txt")
        let failure = await fulfill(duplicates[0], at: failedDestination)
        precondition((failure as NSError?)?.domain == "FakeDownload")
        precondition(!FileManager.default.fileExists(atPath: failedDestination.path))
        manager.outcome = .cancellation
        let cancelledDestination = root.appendingPathComponent("cancelled.txt")
        let cancellation = await fulfill(duplicates[0], at: cancelledDestination)
        precondition(cancellation is CancellationError)
        precondition(!FileManager.default.fileExists(atPath: cancelledDestination.path))
        print("PASS: deferred file/folder promises, pinned source, concurrent IDs, collision protection, failure/cancellation cleanup")
    }
}
