import Foundation
import SwiftUI
internal import Combine
import QuickShareCore

/// Persisted preferences for Quick Share receiving and saving behavior.
@MainActor
final class QuickShareSettings: ObservableObject {
    @AppStorage("quickShareReceiveEnabled") var isReceiveEnabled: Bool = true
    @AppStorage("quickShareDeviceName") var customDeviceName: String = ""
    @AppStorage("quickShareSaveDirectoryPath") var saveDirectoryPath: String = ""
    @AppStorage("quickShareNotificationsEnabled") var notificationsEnabled: Bool = true

    var effectiveDeviceName: String {
        Self.receiverName(customName: customDeviceName, computerName: Host.current().localizedName)
    }

    var defaultDeviceName: String {
        Self.receiverName(customName: "", computerName: Host.current().localizedName)
    }

    nonisolated static func receiverName(customName: String, computerName: String?) -> String {
        let computer = computerName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let macName = computer.flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
        let custom = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        // Match the name actually carried on the wire so the settings preview
        // and Android's displayed name cannot diverge. Android rejects senders
        // whose name is longer than this, so the limit applies to every name.
        let maxNameBytes = QuickShareEndpointInfo.maxDeviceNameByteCount
        let boundedCustom = QuickShareEndpointInfo.truncateUTF8PreservingBoundaries(custom, maxBytes: maxNameBytes)
        let matchesMac = normalizedName(custom) == normalizedName(macName)
            || normalizedName(boundedCustom) == normalizedName(macName)
        if boundedCustom.isEmpty || matchesMac {
            // Prefer the branded name; drop the prefix before cutting the
            // computer name short.
            let branded = "AndroidFileSync — \(macName)"
            let preferred = branded.utf8.count <= maxNameBytes ? branded : macName
            return QuickShareEndpointInfo.truncateUTF8PreservingBoundaries(preferred, maxBytes: maxNameBytes)
        }
        return boundedCustom
    }

    nonisolated private static func normalizedName(_ name: String) -> String {
        name.replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    var effectiveSaveDirectoryURL: URL {
        if !saveDirectoryPath.isEmpty {
            return URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
        }
        return Self.defaultDownloadsURL()
    }

    var saveDirectoryDisplayName: String {
        if saveDirectoryPath.isEmpty {
            return "Downloads"
        }
        let url = URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
        return url.lastPathComponent
    }

    func validateSaveDirectory() throws -> URL {
        let candidate = effectiveSaveDirectoryURL
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
              isDir.boolValue,
              FileManager.default.isWritableFile(atPath: resolved.path) else {
            // Fall back to system Downloads if a custom folder was deleted or became unwritable?
            // Only fall back when using default; explicit custom invalid path surfaces a clear error.
            if saveDirectoryPath.isEmpty {
                let downloads = Self.defaultDownloadsURL()
                try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
                return downloads
            }
            throw NSError(
                domain: "QuickShareSettings",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Saved destination folder \"\(candidate.lastPathComponent)\" is missing or not writable. Choose a new folder or reset to Downloads."]
            )
        }
        return resolved
    }

    static func defaultDownloadsURL() -> URL {
        (try? FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }
}
