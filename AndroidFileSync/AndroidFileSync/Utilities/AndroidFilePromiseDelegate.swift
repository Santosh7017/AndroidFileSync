import AppKit
import UniformTypeIdentifiers

/// Downloads an Android item only after Finder accepts its file promise.
final class AndroidFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    private let file: UnifiedFile
    private let deviceSerial: String
    private let downloadManager: DownloadManager

    init(file: UnifiedFile, deviceSerial: String, downloadManager: DownloadManager) {
        self.file = file
        self.deviceSerial = deviceSerial
        self.downloadManager = downloadManager
    }

    static func providers(for files: [UnifiedFile], downloadManager: DownloadManager) -> [NSFilePromiseProvider] {
        guard let serial = ADBManager.activeDeviceSerial else { return [] }
        return files.map { file in
            let delegate = AndroidFilePromiseDelegate(file: file, deviceSerial: serial, downloadManager: downloadManager)
            let fileType = file.isDirectory ? UTType.folder
                : UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
            let provider = NSFilePromiseProvider(fileType: fileType.identifier, delegate: delegate)
            // NSFilePromiseProvider holds its delegate weakly. The pasteboard
            // retains userInfo for the lifetime of the promised transfer.
            provider.userInfo = delegate
            return provider
        }
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        file.name
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping (Error?) -> Void) {
        Task { @MainActor in
            // Stage beside the destination so an incomplete download never
            // becomes the promised item and the final move stays on one volume.
            let stagingDirectory = url.deletingLastPathComponent()
                .appendingPathComponent(".androidfilesync-\(UUID().uuidString)", isDirectory: true)
            var downloadError: Error?
            do {
                try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: false)
                let stagedItem = stagingDirectory.appendingPathComponent(file.name, isDirectory: file.isDirectory)
                try await downloadManager.downloadFile(
                    devicePath: file.path, fileName: file.name, fileSize: file.isDirectory ? 0 : file.size, to: stagedItem.path,
                    deviceSerial: deviceSerial, transferID: UUID().uuidString
                )
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: stagedItem, to: url)
            } catch {
                AppLogger.log("Drag download failed for \(file.name): \(error.localizedDescription)", level: .error)
                downloadError = error
            }
            try? FileManager.default.removeItem(at: stagingDirectory)
            completionHandler(downloadError)
        }
    }
}
