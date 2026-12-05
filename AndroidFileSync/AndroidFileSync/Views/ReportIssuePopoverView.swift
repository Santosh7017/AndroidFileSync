//
//  ReportIssuePopoverView.swift
//  AndroidFileSync
//

import SwiftUI
import AppKit

struct ReportIssuePopoverView: View {
    @ObservedObject var diagnosticsControl: DiagnosticsControl
    @State private var logErrorMessage: String?

    private let githubIssueURL = URL(string: "https://github.com/Santosh7017/AndroidFileSync/issues/new")!

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .font(.title3)
                    .foregroundColor(.orange)
                Text("Report an Issue")
                    .font(.headline)
            }

            Divider()

            // Logging toggle
            Toggle(isOn: Binding(
                get: { diagnosticsControl.isEnabled },
                set: { diagnosticsControl.isEnabled = $0 }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Logging")
                        .font(.subheadline.weight(.medium))
                    Text("Enable before retrying the issue, then use View Logs in Finder. Quick Share hides names, addresses, file paths, and credentials. ADB logs may include device details.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)

            // View Logs button (only when logging enabled)
            if diagnosticsControl.isEnabled {
                Button {
                    AppLogger.flush()
                    guard let url = AppLogger.logFileURL, AppLogger.fileWriteError == nil else {
                        logErrorMessage = AppLogger.fileWriteError ?? "The diagnostic log is unavailable. Retry with logging enabled."
                        return
                    }
                    NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
                } label: {
                    Label("View Logs in Finder", systemImage: "doc.text.magnifyingglass")
                        .font(.subheadline)
                }
                .buttonStyle(.plain)
                .foregroundColor(.blue)
            }

            Divider()

            // Report Issue button
            Button {
                NSWorkspace.shared.open(githubIssueURL)
            } label: {
                HStack {
                    Spacer()
                    Label("Report Issue on GitHub", systemImage: "arrow.up.right.square")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                }
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .foregroundColor(.accentColor)
        }
        .padding(16)
        .frame(width: 280)
        .alert("Logs Unavailable", isPresented: Binding(
            get: { logErrorMessage != nil },
            set: { if !$0 { logErrorMessage = nil } }
        )) {
            Button("OK") { logErrorMessage = nil }
        } message: {
            Text(logErrorMessage ?? "")
        }
    }
}
