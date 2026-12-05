// Run with Logger.swift in an isolated CFFIXED_USER_HOME to exercise the actual
// app logger without changing the app's preferences or diagnostic file.
import Foundation
import Darwin

@main
struct QuickShareLogFileTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        precondition(support.path.hasPrefix(root.path + "/"), "Tests require an isolated CFFIXED_USER_HOME")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let preferencesKey = DiagnosticsControl.userDefaultsKey
        func setLogging(_ enabled: Bool) {
            UserDefaults.standard.setVolatileDomain([preferencesKey: enabled], forName: UserDefaults.argumentDomain)
            DiagnosticsControl.shared.isEnabled = enabled
        }
        let logURL = support.appendingPathComponent("AndroidFileSync/app.log")
        setLogging(false)
        AppLogger.log("DISABLED_MARKER")
        AppLogger.flush()
        precondition(!FileManager.default.fileExists(atPath: logURL.path))

        setLogging(true)
        AppLogger.log("[QuickShare] session=test role=outbound starting files=1")
        DispatchQueue.concurrentPerform(iterations: 50) { index in
            AppLogger.log("[QuickShare] session=test diagnostic=\(index)")
        }
        AppLogger.log("[QuickShare] session=test role=outbound finished phase=completed")
        AppLogger.flush()
        let contents = try String(contentsOf: logURL, encoding: .utf8)
        precondition(contents.contains("starting files=1"))
        precondition(contents.contains("finished phase=completed"))
        precondition(contents.components(separatedBy: "diagnostic=").count == 51)
        let permissions = try FileManager.default.attributesOfItem(atPath: logURL.path)[.posixPermissions] as! NSNumber
        precondition(permissions.intValue == 0o600)
        setLogging(false)
        AppLogger.log("DISABLED_MARKER")
        AppLogger.flush()
        let disabledContents = try String(contentsOf: logURL, encoding: .utf8)
        precondition(disabledContents == contents)

        let rotated = root.appendingPathComponent("rotation.log")
        for index in 0..<100 {
            try DiagnosticLogFile.append(Data("entry=\(index) \(String(repeating: "x", count: 80))\n".utf8), to: rotated, maxBytes: 512)
        }
        let rotatedContents = try String(contentsOf: rotated, encoding: .utf8)
        precondition(rotatedContents.contains("entry=99 "))
        precondition(!rotatedContents.contains("entry=0 "))
        precondition(rotatedContents.hasPrefix("entry="))
        precondition(rotatedContents.utf8.count < 1024)

        let protected = root.appendingPathComponent("protected.txt")
        let link = root.appendingPathComponent("symlink.log")
        try Data("unchanged".utf8).write(to: protected)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: protected)
        do {
            try DiagnosticLogFile.append(Data("must-not-write".utf8), to: link)
            preconditionFailure("Logger followed a symbolic link")
        } catch {}
        let protectedContents = try String(contentsOf: protected, encoding: .utf8)
        precondition(protectedContents == "unchanged")
        let archived = root.appendingPathComponent("previous-app.log")
        try FileManager.default.moveItem(at: logURL, to: archived)
        try FileManager.default.createSymbolicLink(at: logURL, withDestinationURL: protected)
        setLogging(true)
        AppLogger.log("MUST_NOT_REACH_PROTECTED_FILE")
        AppLogger.flush()
        precondition(AppLogger.fileWriteError != nil)
        let afterFailedWrite = try String(contentsOf: protected, encoding: .utf8)
        precondition(afterFailedWrite == "unchanged")
        Swift.print("PASS: opt-in persistence, flush, concurrent writes, disabled logging, private permissions, rotation, symlink rejection")
    }
}
