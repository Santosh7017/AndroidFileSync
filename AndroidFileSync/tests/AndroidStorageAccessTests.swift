import Foundation

private actor DeviceFixture {
    var userID = 0
    var sdk = 30
    var readablePaths: Set<String> = []
    var writablePaths: Set<String> = []
    var workingOperation: String?
    var modes = ["MANAGE_EXTERNAL_STORAGE": "default", "LEGACY_STORAGE": "ignore"]
    var commands: [String] = []
    var cancelAfterAllow = false
    var unknownSnapshot = false
    var firmware = "test_firmware"
    var serviceFailuresRemaining = 0
    var readinessWaits = 0
    var nonDirectoryPaths: Set<String> = []
    var mountedPaths: Set<String> = []
    var mountInfoFailure = false
    var targets: [String: String] = [:]
    // The AndroidFileSync storage helper app.
    var helperInstalled = false
    var helperGranted = false
    var helperGrantWorks = true
    var helperVersion = AndroidStorageHelper.version
    var helperUser = 0
    var installResults: [AndroidStorageAccess.Result] = []
    var installs = 0

    func configureHelper(installed: Bool = false, granted: Bool = false, grantWorks: Bool = true,
                         version: Int = AndroidStorageHelper.version, user: Int = 0,
                         installResults: [AndroidStorageAccess.Result] = []) {
        helperInstalled = installed
        helperGranted = granted
        helperGrantWorks = grantWorks
        helperVersion = version
        helperUser = user
        self.installResults = installResults
    }

    func install() -> AndroidStorageAccess.Result {
        installs += 1
        let result = installResults.isEmpty ? (0, "Performing Streamed Install\nSuccess\n", "") : installResults.removeFirst()
        if AndroidStorageHelper.installSucceeded(result) {
            helperInstalled = true
            helperVersion = AndroidStorageHelper.version
        }
        return result
    }

    func installCount() -> Int { installs }

    private func helperCommand(_ command: String) -> AndroidStorageAccess.Result? {
        let package = AndroidStorageHelper.packageName
        if command == AndroidStorageHelper.callCommand("ping") {
            guard helperInstalled else {
                return (0, "", "Error while accessing provider:\(AndroidStorageHelper.authority)\n"
                        + "java.lang.IllegalStateException: Could not find provider: \(AndroidStorageHelper.authority)\n")
            }
            return (0, "Result: Bundle[{writable=\(helperGranted), readable=\(helperGranted), ok=true, "
                    + "root=%2Fstorage%2Femulated%2F\(helperUser), version=\(helperVersion)}]\n", "")
        }
        if command == "appops set --uid \(package) MANAGE_EXTERNAL_STORAGE allow" {
            if helperInstalled && helperGrantWorks { helperGranted = true }
            return (0, "", "")
        }
        if command == "pm uninstall \(package)" {
            helperInstalled = false
            helperGranted = false
            return (0, "Success\n", "")
        }
        if command.hasPrefix("pm grant \(package) ") || command == "am force-stop \(package)" {
            return (0, "", "")
        }
        return nil
    }

    func configure(readable: Set<String> = [], writable: Set<String> = [], operation: String? = nil,
                   user: Int = 0, sdk: Int = 30, cancel: Bool = false, unknown: Bool = false,
                   firmware: String = "test_firmware", serviceFailures: Int = 0,
                   nonDirectories: Set<String> = [], mounted: Set<String>? = nil,
                   mountInfoFailure: Bool = false, targets: [String: String] = [:]) {
        readablePaths = readable
        writablePaths = writable
        workingOperation = operation
        userID = user
        self.sdk = sdk
        cancelAfterAllow = cancel
        unknownSnapshot = unknown
        self.firmware = firmware
        serviceFailuresRemaining = serviceFailures
        nonDirectoryPaths = nonDirectories
        mountedPaths = mounted ?? readable
        self.mountInfoFailure = mountInfoFailure
        self.targets = targets
    }

    private func target(for path: String) -> String {
        if let target = targets[path] { return target }
        if ["/sdcard", "/storage/self/primary", "/mnt/sdcard"].contains(path) {
            return "/storage/emulated/\(userID)"
        }
        return path
    }

    func command(_ command: String) -> AndroidStorageAccess.Result {
        commands.append(command)
        if let result = helperCommand(command) { return result }
        if command == "am get-current-user" {
            if serviceFailuresRemaining > 0 {
                serviceFailuresRemaining -= 1
                return (20, "cmd: Can't find service: activity", "")
            }
            return (0, "\(userID)\n", "")
        }
        if command == "getprop ro.build.version.sdk" { return (0, "\(sdk)\n", "") }
        if command == "getprop ro.build.display.id" { return (0, firmware + "\n", "") }
        let fixed = workingOperation.map { modes[$0] == "allow" } ?? false
        if command == AndroidStorageAccess.mountInfoCommand {
            if mountInfoFailure { return (1, "", "mountinfo: Permission denied") }
            let mounted = fixed ? mountedPaths.union(["/storage/emulated/\(userID)"]) : mountedPaths
            let records = mounted.sorted().enumerated().map { index, path in
                "\(100 + index) 20 0:100 / \(target(for: path)) rw,nosuid shared:10 master:5 - fuse /dev/fuse rw\n"
            }
            return (0, "20 1 0:20 / /mnt/user rw - tmpfs tmpfs rw\n"
                    + "21 1 0:21 / /mnt/runtime rw - tmpfs tmpfs rw\n"
                    + "22 1 0:22 / /storage rw - tmpfs tmpfs rw\n"
                    + records.joined(), "")
        }
        if command.hasPrefix("readlink -f '") {
            let path = String(command.dropFirst("readlink -f '".count).prefix { $0 != "'" })
            return (0, target(for: path) + "\n", "")
        }
        if command.hasPrefix("test -d '") {
            let path = String(command.dropFirst("test -d '".count).prefix { $0 != "'" })
            if nonDirectoryPaths.contains(path) { return (1, "", "") }
            return readablePaths.contains(path) || fixed
                ? (0, "", "") : (1, "", "ls: \(path): Permission denied\n")
        }
        if command.hasPrefix("afs_probe=") {
            let works = fixed || writablePaths.contains { command.contains("'\($0)/.afs-access-") }
            return works ? (0, "", "") : (1, "", "mktemp: Permission denied")
        }
        if command.hasPrefix("appops get --uid com.android.shell ") {
            let operation = String(command.split(separator: " ").last!)
            if unknownSnapshot { return (0, "Unrecognized firmware output", "") }
            return (0, "Uid mode: \(operation): \(modes[operation] ?? "default")\n", "")
        }
        if command.hasPrefix("appops set --uid com.android.shell ") {
            let parts = command.split(separator: " ")
            modes[String(parts[4])] = String(parts[5])
            if cancelAfterAllow && parts[5] == "allow" {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return (0, "", "")
        }
        return (1, "", "Unexpected command: \(command)")
    }

    func snapshot() -> ([String], [String: String]) { (commands, modes) }
    func waited() { readinessWaits += 1 }
    func waitCount() -> Int { readinessWaits }
}

@main
struct AndroidStorageAccessTests {
    static func require(_ value: Bool, _ message: String) {
        guard value else { fatalError(message) }
    }

    private static func access(_ device: DeviceFixture) -> AndroidStorageAccess {
        AndroidStorageAccess { await device.command($0) }
    }

    private static func accessWithHelper(_ device: DeviceFixture) -> AndroidStorageAccess {
        AndroidStorageAccess(run: { await device.command($0) }, installHelper: { await device.install() })
    }

    /// Output parsing and command construction for the helper app's provider.
    static func helperProtocolTests() throws {
        let encoded = AndroidStorageHelper.encode("/storage/emulated/0/My 'Game', v=2 & é")
        require(!encoded.contains("'") && !encoded.contains(" ") && !encoded.contains(",") && !encoded.contains("/"),
                "Encoded paths must be safe in single quotes, URIs and key=value output")
        require(encoded.removingPercentEncoding == "/storage/emulated/0/My 'Game', v=2 & é", "Encoding must round-trip")
        require(AndroidStorageHelper.callCommand("rename", ["/a b", "/c"])
                == "content call --uri content://\(AndroidStorageHelper.authority) --method rename --arg '%2Fa%20b %2Fc'",
                "Two paths travel as one space-separated argument")
        require(AndroidStorageHelper.readArgs("/x y") == ["exec-out", "content", "read", "--uri",
                "content://\(AndroidStorageHelper.authority)/file/%2Fx%20y"], "Reads stream through exec-out")

        // Exactly the provider's output on the Retroid Pocket 3, plus a hostile name.
        let listing = """
            Row: 0 n=Android, d=1, s=0, m=1665504083000
            Row: 1 n=bin%20data.bin, d=0, s=3000000, m=1797271064000
            Row: 2 n=a%2C%20b%3Dc's(1).txt, d=0, s=5, m=0
            """
        let entries = try AndroidStorageHelper.parseListing(listing, in: "/storage/emulated/0")
        require(entries.map(\.name) == ["Android", "bin data.bin", "a, b=c's(1).txt"], "Decode every listed name")
        require(entries[0].isDirectory && !entries[1].isDirectory, "Keep the directory flag")
        require(entries[1].size == 3_000_000 && entries[1].path == "/storage/emulated/0/bin data.bin", "Keep sizes and paths")
        require(entries[1].modificationDate == Date(timeIntervalSince1970: 1_797_271_064), "Convert millisecond timestamps")
        require(entries[2].modificationDate == nil, "An unknown timestamp is not 1970")
        require(try AndroidStorageHelper.parseListing("No result found.\n", in: "/x").isEmpty, "An empty folder is valid")

        let missing = "Error while accessing provider:\(AndroidStorageHelper.authority)\n"
            + "java.lang.IllegalStateException: No such file or directory\n\tat android.os.Parcel.createException\n"
        do { _ = try AndroidStorageHelper.parseListing(missing, in: "/x"); fatalError("Provider errors must throw") }
        catch let failure as AndroidStorageHelper.Failure { require(failure.message == "No such file or directory", "Report the provider's error") }
        do { _ = try AndroidStorageHelper.parseListing("garbled", in: "/x"); fatalError("Unparseable output is not an empty folder") }
        catch is AndroidStorageHelper.Failure { }

        let values = try AndroidStorageHelper.parseCall("Result: Bundle[{exists=true, m=1797271064000, s=3000000, ok=true, dir=false}]")
        require(values["exists"] == "true" && values["s"] == "3000000", "Parse call results")
        do { _ = try AndroidStorageHelper.parseCall("Result: Bundle[{ok=false, error=File%20exists}]"); fatalError("ok=false must throw") }
        catch let failure as AndroidStorageHelper.Failure { require(failure.message == "File exists", "Decode helper errors") }
        do { _ = try AndroidStorageHelper.parseCall("Error while accessing provider:\(AndroidStorageHelper.authority)\n"
                                                    + "java.lang.IllegalStateException: Could not find provider: x\n")
             fatalError("A missing helper must throw") }
        catch let failure as AndroidStorageHelper.Failure { require(failure.message.contains("not installed"), "Explain a missing helper") }

        require(AndroidStorageHelper.installSucceeded((0, "Performing Streamed Install\nSuccess\n", "")), "Recognize adb install success")
        require(!AndroidStorageHelper.installSucceeded((1, "", "adb: failed to install x.apk: Failure [INSTALL_FAILED_USER_RESTRICTED]")),
                "Recognize adb install failure")
        require(!AndroidStorageHelper.installSucceeded((0, "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]", "")),
                "Older adb versions report failures with exit code 0")

        AndroidStorageHelper.setActive(true, serial: "RP3")
        require(AndroidStorageHelper.isActive(serial: "RP3") && !AndroidStorageHelper.isActive(serial: "other")
                && !AndroidStorageHelper.isActive(serial: nil), "Route only the device that needs the helper")
        AndroidStorageHelper.setActive(false, serial: "RP3")
        require(!AndroidStorageHelper.isActive(serial: "RP3"), "Stop routing after discovery changes")
    }

    /// The Retroid Pocket 3 denies every mount to the shell user; only the helper app can recover.
    static func helperRecoveryTests() async throws {
        let retroidFirmware = "RP3_V1.0.0.75_20230110_190901_user"

        let retroid = DeviceFixture()
        await retroid.configure(firmware: retroidFirmware)
        let recovered = try await accessWithHelper(retroid).repair()
        require(recovered == AndroidStorageAccess.Storage(path: "/storage/emulated/0", userID: 0, viaHelper: true),
                "Fix storage access recovers the Retroid Pocket 3 through the helper")
        require(await retroid.installCount() == 1, "Install the helper once")
        let retroidCommands = await retroid.snapshot().0
        require(retroidCommands.contains("appops set --uid \(AndroidStorageHelper.packageName) MANAGE_EXTERNAL_STORAGE allow"),
                "Grant the helper all-files access")
        require(retroidCommands.contains("am force-stop \(AndroidStorageHelper.packageName)"),
                "Restart the helper so it gets the new storage view")
        require(!retroidCommands.contains { $0.hasPrefix("appops set --uid com.android.shell") },
                "Never change the shell user's permissions on this firmware")

        // Next connection: discovery reuses the working helper without installing anything.
        require(try await access(retroid).resolve().viaHelper, "Discovery reuses an installed helper")
        require(try await access(retroid).resolveWhenReady(verifyWrites: true).viaHelper, "A granted helper can write")
        require(await retroid.installCount() == 1, "Discovery never installs the helper")

        let notInstalled = DeviceFixture()
        await notInstalled.configure(firmware: retroidFirmware)
        do { _ = try await access(notInstalled).resolve(); fatalError("No helper means storage stays blocked") }
        catch AndroidStorageAccess.Failure.permissionDenied { }
        do { _ = try await access(notInstalled).repair(); fatalError("Without an installer, keep the firmware explanation") }
        catch AndroidStorageAccess.Failure.firmwareRestricted { }
        require(await notInstalled.installCount() == 0, "Only an explicit installer may install the helper")

        let readOnlyHelper = DeviceFixture()
        await readOnlyHelper.configure(firmware: retroidFirmware)
        await readOnlyHelper.configureHelper(installed: true, granted: false, grantWorks: false)
        do { _ = try await access(readOnlyHelper).resolve(); fatalError("A helper without storage access is not storage") }
        catch AndroidStorageAccess.Failure.permissionDenied { }
        do { _ = try await accessWithHelper(readOnlyHelper).repair(); fatalError("An ineffective grant is not a fix") }
        catch AndroidStorageAccess.Failure.helperFailed(let message) {
            require(message.contains("did not give it file access"), "Explain an ineffective grant")
        }

        let refused = DeviceFixture()
        await refused.configure(firmware: retroidFirmware)
        await refused.configureHelper(installResults: [(1, "", "adb: failed to install afs-helper.apk: Failure [INSTALL_FAILED_USER_RESTRICTED: Install canceled by user]")])
        do { _ = try await accessWithHelper(refused).repair(); fatalError("A refused install is not a fix") }
        catch AndroidStorageAccess.Failure.helperFailed(let message) {
            require(message.contains("INSTALL_FAILED_USER_RESTRICTED"), "Show why adb could not install the helper")
        }

        let resigned = DeviceFixture()
        await resigned.configure(firmware: retroidFirmware)
        await resigned.configureHelper(installed: true, version: 0,
                                       installResults: [(1, "", "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures do not match]")])
        require(try await accessWithHelper(resigned).repair().viaHelper, "Replace a helper signed by another build")
        require(await resigned.installCount() == 2, "Reinstall once after uninstalling the incompatible helper")
        require(await resigned.snapshot().0.contains("pm uninstall \(AndroidStorageHelper.packageName)"),
                "Uninstall only the helper itself")

        let outdated = DeviceFixture()
        await outdated.configure(firmware: retroidFirmware)
        await outdated.configureHelper(installed: true, granted: true, version: AndroidStorageHelper.version - 1)
        require(try await accessWithHelper(outdated).repair().viaHelper, "Use an updated helper")
        require(await outdated.installCount() == 1, "Update an outdated helper")

        // Generic Android 11 firmware: shell AppOps are tried first; the helper is the last resort.
        let appOpsFix = DeviceFixture()
        await appOpsFix.configure(operation: "MANAGE_EXTERNAL_STORAGE")
        require(try await accessWithHelper(appOpsFix).repair().viaHelper == false, "Prefer direct shell access when it works")
        require(await appOpsFix.installCount() == 0, "Do not install the helper when it is not needed")

        let otherBlocked = DeviceFixture()
        await otherBlocked.configure()
        require(try await accessWithHelper(otherBlocked).repair().viaHelper, "Other blocked firmware can use the helper too")
        let otherState = await otherBlocked.snapshot()
        require(otherState.1["MANAGE_EXTERNAL_STORAGE"] == "default" && otherState.1["LEGACY_STORAGE"] == "ignore",
                "Restore the shell's AppOps before falling back to the helper")

        // The helper serves Android user 0; never show it as another user's storage.
        let workProfile = DeviceFixture()
        await workProfile.configure(user: 10)
        do { _ = try await accessWithHelper(workProfile).repair(); fatalError("Another user's storage is not a fix") }
        catch AndroidStorageAccess.Failure.recoveryFailed { }
        do { _ = try await access(workProfile).resolve(); fatalError("Discovery must not cross Android users") }
        catch AndroidStorageAccess.Failure.permissionDenied { }

        let cancelled = DeviceFixture()
        await cancelled.configure(firmware: retroidFirmware)
        let task = Task { try await accessWithHelper(cancelled).repair() }
        task.cancel()
        do { _ = try await task.value; fatalError("Cancellation must propagate") }
        catch is CancellationError { }
    }

    static func main() async throws {
        let empty = DeviceFixture()
        await empty.configure(readable: ["/storage/emulated/0"], writable: ["/storage/emulated/0"])
        let emptyStorage = try await access(empty).repair()
        require(emptyStorage.path == "/storage/emulated/0", "Empty accessible storage must work")
        let emptyCommands = await empty.snapshot().0
        require(!emptyCommands.contains { $0.hasPrefix("appops set") }, "Healthy storage must not change permissions")

        let alias = DeviceFixture()
        await alias.configure(readable: ["/sdcard"], writable: ["/sdcard"])
        let aliasStorage = try await access(alias).repair()
        require(aliasStorage.path == "/sdcard", "Recover through an accessible alias")
        require(await alias.snapshot().1["MANAGE_EXTERNAL_STORAGE"] == "default", "Alias recovery must preserve AppOps")

        let writableAlias = DeviceFixture()
        await writableAlias.configure(readable: ["/storage/emulated/0", "/sdcard"], writable: ["/sdcard"])
        let writableStorage = try await access(writableAlias).repair()
        require(writableStorage.path == "/sdcard", "Read-only first candidate must not hide a writable alias")

        let profile = DeviceFixture()
        await profile.configure(readable: ["/storage/emulated/10"], user: 10)
        let profileStorage = try await access(profile).resolve()
        require(profileStorage.userID == 10 && profileStorage.path == "/storage/emulated/10", "Respect the active Android user")

        let retroid = DeviceFixture()
        await retroid.configure(operation: "MANAGE_EXTERNAL_STORAGE")
        let recovered = try await access(retroid).repair()
        require(recovered.path == "/storage/emulated/0", "All-files access should recover denied storage")
        let recoveredState = await retroid.snapshot()
        require(recoveredState.1["MANAGE_EXTERNAL_STORAGE"] == "allow", "Keep a verified working permission")
        require(recoveredState.1["LEGACY_STORAGE"] == "ignore", "Do not change unnecessary permissions")
        require(recoveredState.0.contains { $0.hasPrefix("afs_probe=") }, "Verify writes before reporting success")

        let legacy = DeviceFixture()
        await legacy.configure(operation: "LEGACY_STORAGE")
        _ = try await access(legacy).repair()
        let legacyState = await legacy.snapshot()
        require(legacyState.1["MANAGE_EXTERNAL_STORAGE"] == "default", "Restore unsuccessful all-files change")
        require(legacyState.1["LEGACY_STORAGE"] == "allow", "Support Android 11 legacy firmware")

        let blocked = DeviceFixture()
        do {
            _ = try await access(blocked).repair()
            fatalError("Blocked firmware must not report recovery")
        } catch AndroidStorageAccess.Failure.recoveryFailed { }
        let blockedState = await blocked.snapshot()
        require(blockedState.1["MANAGE_EXTERNAL_STORAGE"] == "default" && blockedState.1["LEGACY_STORAGE"] == "ignore",
                "Restore every unsuccessful change")

        let readOnly = DeviceFixture()
        await readOnly.configure(readable: ["/storage/emulated/0"])
        do {
            _ = try await access(readOnly).repair()
            fatalError("Read access alone must not count as a fix")
        } catch AndroidStorageAccess.Failure.recoveryFailed { }

        let unknown = DeviceFixture()
        await unknown.configure(unknown: true)
        do { _ = try await access(unknown).repair(); fatalError("Unknown firmware must fail clearly") }
        catch AndroidStorageAccess.Failure.recoveryFailed { }
        let unknownCommands = await unknown.snapshot().0
        require(!unknownCommands.contains { $0.hasPrefix("appops set") }, "Preserve settings when snapshot is unknown")

        let cancelled = DeviceFixture()
        await cancelled.configure(operation: "MANAGE_EXTERNAL_STORAGE", cancel: true)
        let task = Task { try await access(cancelled).repair() }
        do { _ = try await task.value; fatalError("Cancellation must propagate") }
        catch is CancellationError { }
        require(await cancelled.snapshot().1["MANAGE_EXTERNAL_STORAGE"] == "default", "Restore permissions on cancellation")

        let oldAndroid = DeviceFixture()
        await oldAndroid.configure(sdk: 28)
        do { _ = try await access(oldAndroid).repair(); fatalError("Unsupported firmware must fail clearly") }
        catch AndroidStorageAccess.Failure.recoveryFailed { }
        let oldCommands = await oldAndroid.snapshot().0
        require(!oldCommands.contains { $0.hasPrefix("appops set") }, "Do not send unsupported operations")

        require(AndroidStorageAccess.commandError((1, "ls: Permission denied\n", ""), fallback: "Generic") == "ls: Permission denied",
                "Preserve errors redirected to stdout")
        require(AndroidStorageAccess.appOpMode("No operations.\n", operation: "MANAGE_EXTERNAL_STORAGE") == "default",
                "Support unset AppOps")
        require(AndroidStorageAccess.appOpMode("LEGACY_STORAGE: foreground; time=+3s", operation: "LEGACY_STORAGE") == "foreground",
                "Preserve explicit modes")
        // A genuinely mounted runtime view can work on compatible firmware.
        let retroidFirmware = "RP3_V1.0.0.75_20230110_190901_user"
        let runtimeWrite = "/mnt/runtime/write/emulated/0"
        let runtimeFull = "/mnt/runtime/full/emulated/0"
        let runtimeRead = "/mnt/runtime/read/emulated/0"
        let retroidMount = DeviceFixture()
        await retroidMount.configure(readable: [runtimeWrite], writable: [runtimeWrite], firmware: retroidFirmware)
        let runtimeStorage = try await access(retroidMount).repair()
        require(runtimeStorage.path == runtimeWrite, "Use a writable runtime view when all public aliases are denied")
        require(await retroidMount.snapshot().0.allSatisfy { !$0.hasPrefix("appops set") },
                "Retroid mount recovery must not depend on ineffective AppOps changes")

        let fullMount = DeviceFixture()
        await fullMount.configure(readable: [runtimeWrite, runtimeFull], writable: [runtimeFull], firmware: retroidFirmware)
        require(try await access(fullMount).repair().path == runtimeFull, "Verify the full mount when the write view is read-only")

        let restrictedFirmware = DeviceFixture()
        await restrictedFirmware.configure(firmware: retroidFirmware)
        do { _ = try await access(restrictedFirmware).repair(); fatalError("Do not claim recovery when every mount is denied") }
        catch AndroidStorageAccess.Failure.firmwareRestricted { }
        require(await restrictedFirmware.snapshot().0.allSatisfy { !$0.hasPrefix("appops set") },
                "Do not repeat the permission experiments disproved by the reporter's log")

        let readMount = DeviceFixture()
        await readMount.configure(readable: [runtimeRead], firmware: retroidFirmware)
        require(try await access(readMount).resolve().path == runtimeRead, "Allow browsing through a readable view")
        do { _ = try await access(readMount).repair(); fatalError("A read-only mount is not a complete transfer fix") }
        catch AndroidStorageAccess.Failure.firmwareRestricted { }

        let starting = DeviceFixture()
        await starting.configure(readable: ["/storage/emulated/0", "/sdcard"], writable: ["/storage/emulated/0"], serviceFailures: 2)
        let startupStorage = try await access(starting).resolveWhenReady(verifyWrites: true, attempts: 3,
                                                                       wait: { await starting.waited() })
        require(startupStorage.path == "/storage/emulated/0", "Wait for Android's activity service before selecting a mount")
        require(await starting.waitCount() == 2, "Retry only while Android is starting")
        let startupCommands = await starting.snapshot().0
        require(Array(startupCommands.prefix(3)) == Array(repeating: "am get-current-user", count: 3),
                "Do not accept /sdcard while the Android service is missing")

        let dangling = DeviceFixture()
        await dangling.configure(readable: ["/sdcard", runtimeWrite], writable: [runtimeWrite],
                                 nonDirectories: ["/sdcard"])
        require(try await access(dangling).resolve().path == runtimeWrite,
                "A command-line symlink that ls can print is not a usable directory")

        // November 9 Retroid report: this directory is readable but ls yields
        // only '.' and '..'. Model an unmounted staging directory, including
        // successful writes, so mktemp alone cannot falsely report recovery.
        let userMount = "/mnt/user/0/emulated/0"
        let retroidStub = DeviceFixture()
        await retroidStub.configure(readable: [userMount], writable: [userMount], firmware: retroidFirmware, mounted: [])
        do { _ = try await access(retroidStub).resolve(); fatalError("Do not select the unmounted Retroid directory") }
        catch AndroidStorageAccess.Failure.permissionDenied { }
        do { _ = try await access(retroidStub).repair(); fatalError("Writable staging directories are not a storage fix") }
        catch AndroidStorageAccess.Failure.firmwareRestricted { }
        require(await retroidStub.snapshot().0.allSatisfy { !$0.hasPrefix("afs_probe=") && !$0.hasPrefix("appops set") },
                "Do not write to staging directories or repeat ineffective Retroid permission changes")

        let emptyMounted = DeviceFixture()
        await emptyMounted.configure(readable: [userMount], writable: [userMount])
        require(try await access(emptyMounted).repair().path == userMount,
                "An empty but mounted FUSE volume must still be usable")
        await emptyMounted.configure(readable: [userMount], mounted: [])
        do { try await access(emptyMounted).verifyMountedStorage(at: userMount); fatalError("Reject a mount lost after discovery") }
        catch AndroidStorageAccess.Failure.unavailable { }

        let missingMountInfo = DeviceFixture()
        await missingMountInfo.configure(readable: ["/storage/emulated/0"], mountInfoFailure: true)
        do { _ = try await access(missingMountInfo).repair(); fatalError("Missing mount metadata must not claim recovery") }
        catch AndroidStorageAccess.Failure.unavailable { }
        require(await missingMountInfo.snapshot().0.allSatisfy { !$0.hasPrefix("appops set") },
                "A diagnostic access failure does not justify changing storage permissions")

        let redirectedAlias = DeviceFixture()
        await redirectedAlias.configure(readable: ["/sdcard"], targets: ["/sdcard": "/mnt/user/0/emulated/0"])
        require(try await access(redirectedAlias).resolve().path == "/sdcard", "Resolve symlinks before matching storage mounts")

        let parentFuse = "100 20 0:100 / /mnt/user/0/emulated rw shared:10 - fuse /dev/fuse rw\n"
        require(AndroidStorageAccess.hasMountedStorage(at: userMount, mountInfo: parentFuse),
                "A FUSE volume commonly mounts at the parent of the user directory")
        let nestedStub = parentFuse + "101 100 0:101 / /mnt/user/0/emulated/0 rw - tmpfs tmpfs rw\n"
        require(!AndroidStorageAccess.hasMountedStorage(at: userMount, mountInfo: nestedStub),
                "The deepest tmpfs mount overrides a parent's FUSE storage identity")
        let siblingFuse = "100 20 0:100 / /mnt/user/0/emulated/01 rw - fuse /dev/fuse rw\n"
        require(!AndroidStorageAccess.hasMountedStorage(at: userMount, mountInfo: siblingFuse),
                "Match complete mount path components")
        require(!AndroidStorageAccess.hasMountedStorage(at: userMount, mountInfo: "truncated mount output"),
                "Malformed mount metadata cannot establish usable storage")
        let backingVolume = "100 20 179:0 /media/0 /storage/emulated/0 rw - ext4 /dev/block/dm-0 rw\n"
        require(AndroidStorageAccess.hasMountedStorage(at: "/storage/emulated/0", mountInfo: backingVolume),
                "Support firmware that bind-mounts a real backing volume")
        let sdcardfs = "100 20 0:100 / /mnt/runtime/write/emulated rw - sdcardfs /data/media rw\n"
        require(AndroidStorageAccess.hasMountedStorage(at: runtimeWrite, mountInfo: sdcardfs),
                "Support Android 11 sdcardfs permission views")

        let pathCases = [
            (runtimeWrite + "/DCIM/photo.jpg", "/storage/emulated/0/DCIM/photo.jpg"),
            (runtimeFull + "/Download", "/storage/emulated/0/Download"),
            ("/mnt/runtime/read/emulated/10/Music/song.mp3", "/storage/emulated/10/Music/song.mp3"),
            ("/mnt/user/0/primary/Pictures", "/storage/emulated/0/Pictures"),
            ("/mnt/user/10/emulated/10/Documents", "/storage/emulated/10/Documents"),
            ("/sdcard/Pictures", "/storage/emulated/0/Pictures")
        ]
        for (mountPath, canonical) in pathCases {
            require(AndroidStorageAccess.canonicalPath(mountPath) == canonical, "Normalize mounts for MediaStore: \(mountPath)")
            let root = AndroidStorageAccess.storageRoot(for: mountPath)!
            require(AndroidStorageAccess.path(canonical, through: root) == mountPath,
                    "Keep downloads and previews on the accessible mount: \(mountPath)")
        }
        require(AndroidStorageAccess.canonicalPath("/sdcard-backup/file") == "/sdcard-backup/file",
                "Do not rewrite similarly named directories")
        require(AndroidStorageAccess.path("/storage/1234-ABCD/file", through: runtimeWrite) == "/storage/1234-ABCD/file",
                "Do not redirect SD-card I/O to internal storage")
        try helperProtocolTests()
        try await helperRecoveryTests()
        print("Passed storage-access regression tests, including mounted, unmounted, and lost Retroid storage views, "
              + "and storage-helper recovery for firmware that denies every mount to adb.")
    }
}
