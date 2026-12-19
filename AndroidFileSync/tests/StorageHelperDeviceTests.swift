import Foundation

// On-device test of the storage helper path, using the app's own discovery, repair
// and transfer code against a real phone. It installs the bundled helper APK and
// works only inside a fresh Download/AFS-Device-Test-* folder, which it removes.
//
//   AFS_DEVICE_SERIAL=<serial> tests/run-tests.sh
//
// Set AFS_EXPECT_BLOCKED=1 for firmware that denies the shell user its storage
// (Retroid Pocket 3): the test then also requires that the helper was needed.

private let adbPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../AndroidFileSync/Resources/adb").standardized.path
private let apkPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../AndroidFileSync/Resources/afs-helper.apk").standardized.path

private func adb(_ serial: String, _ args: [String]) async -> AndroidStorageAccess.Result {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: adbPath)
            process.arguments = ["-s", serial] + args
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            do { try process.run() } catch {
                continuation.resume(returning: (-1, "", error.localizedDescription)); return
            }
            let output = out.fileHandleForReading.readDataToEndOfFile()
            let error = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            continuation.resume(returning: (process.terminationStatus,
                                            String(decoding: output, as: UTF8.self), String(decoding: error, as: UTF8.self)))
        }
    }
}

@main
struct StorageHelperDeviceTests {
    static func require(_ value: Bool, _ message: String) {
        guard value else { fatalError(message) }
        print("  ✓ \(message)")
    }

    static func main() async throws {
        guard let serial = ProcessInfo.processInfo.environment["AFS_DEVICE_SERIAL"], !serial.isEmpty else {
            print("Skipped on-device storage helper test (set AFS_DEVICE_SERIAL to run it).")
            return
        }
        let expectBlocked = ProcessInfo.processInfo.environment["AFS_EXPECT_BLOCKED"] == "1"
        let run: AndroidStorageAccess.Runner = { await adb(serial, ["shell", $0]) }
        let model = await run("getprop ro.product.model").output.trimmingCharacters(in: .whitespacesAndNewlines)
        print("On-device storage helper test: \(model) (\(serial))")

        // Start from a device without the helper, like a first connection.
        _ = await run("pm uninstall \(AndroidStorageHelper.packageName)")
        if expectBlocked {
            do { _ = try await AndroidStorageAccess(run: run).resolve(); fatalError("Storage unexpectedly open to the shell") }
            catch AndroidStorageAccess.Failure.permissionDenied {
                require(true, "Without the helper, discovery reports the firmware's denial")
            }
        }

        let access = AndroidStorageAccess(run: run, installHelper: { await adb(serial, ["install", "-r", "-g", apkPath]) })
        let storage = try await access.repair()
        require(storage.path == "/storage/emulated/\(storage.userID)", "Fix storage access returns internal storage")
        if expectBlocked { require(storage.viaHelper, "Fix storage access switches to the helper on blocked firmware") }
        guard storage.viaHelper else {
            print("Shell storage access works on this device; the helper is not needed. Done.")
            return
        }
        require(try await AndroidStorageAccess(run: run).resolve(verifyWrites: true).viaHelper,
                "The next discovery reuses the helper without reinstalling")

        let helper = AndroidStorageHelper(run: run)
        let root = try await helper.list(storage.path)
        require(root.contains { $0.name == "Download" && $0.isDirectory }, "Internal storage lists real folders")

        let base = storage.path + "/Download/AFS-Device-Test-\(UUID().uuidString.prefix(8))"
        let folder = base + "/New folder 'é' & , = (1)"
        defer { Task { _ = try? await helper.delete(base) } }
        try await helper.makeDirectory(folder)
        require(try await helper.stat(folder)?.isDirectory == true, "Create a nested folder with an awkward name")
        require(try await helper.list(base).map(\.name) == ["New folder 'é' & , = (1)"], "List the new folder by its exact name")

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("afs-device-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var bytes = Data(count: 5 * 1024 * 1024 + 7)
        bytes.withUnsafeMutableBytes { for i in 0..<$0.count { $0[i] = UInt8.random(in: 0...255) } }
        let local = scratch.appendingPathComponent("upload.bin")
        try bytes.write(to: local)

        let remote = folder + "/photo 1.bin"
        let progress = TransferMeter { _, _ in }
        func transfer(_ args: [String], cancel: @escaping @Sendable () -> Bool = { false }) -> StorageHelperTransfer {
            StorageHelperTransfer(adbPath: adbPath, args: ["-s", serial] + args, environment: ProcessInfo.processInfo.environment,
                                  meter: progress, cancellationCheck: cancel)
        }
        let start = Date()
        let output = try await transfer(AndroidStorageHelper.writeArgs(remote)).perform { try $0.write(from: local.path) }
        let seconds = Date().timeIntervalSince(start)
        require(AndroidStorageHelper.providerError(in: output) == nil, "Upload streams without a provider error")
        require(try await helper.stat(remote)?.size == UInt64(bytes.count),
                String(format: "Uploaded file has the exact size (%.1f MB/s)", Double(bytes.count) / seconds / 1_048_576))

        let downloaded = scratch.appendingPathComponent("download.bin")
        let expectedSize = UInt64(bytes.count)
        try await transfer(AndroidStorageHelper.readArgs(remote)).perform {
            try $0.read(to: downloaded.path, expectedSize: expectedSize)
        }
        require(try Data(contentsOf: downloaded) == bytes, "Download returns byte-identical data")

        let empty = scratch.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        _ = try await transfer(AndroidStorageHelper.writeArgs(folder + "/empty.txt")).perform { try $0.write(from: empty.path) }
        require(try await helper.stat(folder + "/empty.txt")?.size == 0, "Upload an empty file")

        do {
            try await transfer(AndroidStorageHelper.readArgs(folder + "/missing.bin")).perform {
                try $0.read(to: scratch.appendingPathComponent("missing.bin").path, expectedSize: 1)
            }
            fatalError("Downloading a missing file must fail")
        } catch let failure as AndroidStorageHelper.Failure {
            require(failure.message == "No such file or directory", "A missing file reports a clear error")
            require(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("missing.bin").path),
                    "A failed download leaves no partial file")
        }

        do {
            _ = try await transfer(AndroidStorageHelper.writeArgs(folder + "/cancelled.bin"), cancel: { true })
                .perform { try $0.write(from: local.path) }
            fatalError("A cancelled upload must not succeed")
        } catch is CancellationError {
            require(true, "Cancelling an upload stops it")
        }

        try await helper.copy(remote, to: folder + "/copy.bin")
        require(try await helper.size(folder) == UInt64(bytes.count) * 2
                    + (try await helper.stat(folder + "/cancelled.bin")?.size ?? 0),
                "Copy a file and total a folder's size")
        try await helper.rename(folder + "/copy.bin", to: base + "/moved.bin")
        require(try await helper.stat(base + "/moved.bin")?.size == UInt64(bytes.count), "Rename moves a file between folders")
        do { try await helper.rename(remote, to: base + "/moved.bin"); fatalError("Rename must not overwrite") }
        catch let failure as AndroidStorageHelper.Failure { require(failure.message == "File exists", "Rename refuses to overwrite") }

        try await helper.delete(base)
        require(try await helper.stat(base) == nil, "Delete removes a folder recursively")
        print("Passed on-device storage helper test.")
    }
}
