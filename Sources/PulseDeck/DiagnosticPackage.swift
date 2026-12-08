import AppKit
import CoreTransferable
import OSLog
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticPackage: Sendable {
    struct Issue: Codable, Sendable {
        var summary = ""
        var name = ""
        var email = ""
    }

    struct Hardware: Encodable {
        let model = Sampler.currentModel
        let installedMemoryBytes = ProcessInfo.processInfo.physicalMemory
        let logicalProcessors = ProcessInfo.processInfo.processorCount
    }

    enum ExportError: LocalizedError {
        case invalidAttachment(String), attachmentLimit, sampleUnavailable, compressionFailed

        var errorDescription: String? {
            switch self {
            case .invalidAttachment(let name):
                String(localized: "Could not attach the file \(name).")
            case .attachmentLimit:
                String(localized: "Attachments may total up to 20 MB.")
            case .sampleUnavailable:
                String(localized: "Could not collect a PulseDeck process sample. Turn off sampling to export the other diagnostics.")
            case .compressionFailed:
                String(localized: "Could not compress the diagnostic report.")
            }
        }
    }

    let report: DiagnosticReport
    var issue: Issue
    var includeHardware: Bool
    var includeProcessSample: Bool
    var attachments: [URL]

    func write(to destination: URL) throws {
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let contents = staging.appendingPathComponent("PulseDeck Diagnostics", isDirectory: true)
        try files.createDirectory(at: contents, withIntermediateDirectories: false)
        try report.write(to: contents.appendingPathComponent("diagnostics.json"))
        try DiagnosticReport.write(issue, to: contents.appendingPathComponent("issue.json"))
        if includeHardware {
            try DiagnosticReport.write(Hardware(), to: contents.appendingPathComponent("hardware.json"))
        }
        let logs = recentLogs()
        if !logs.isEmpty {
            try logs.write(to: contents.appendingPathComponent("pulsedeck.log"), atomically: true, encoding: .utf8)
        }
        if includeProcessSample {
            let output = contents.appendingPathComponent("process-sample.txt")
            let arguments = [String(ProcessInfo.processInfo.processIdentifier), "1", "10", "-file", output.path]
            guard run("/usr/bin/sample", arguments), files.fileExists(atPath: output.path) else {
                throw ExportError.sampleUnavailable
            }
        }
        try copyAttachments(to: contents.appendingPathComponent("attachments", isDirectory: true))
        let archive = staging.appendingPathComponent("diagnostics.zip")
        guard run("/usr/bin/ditto", ["-c", "-k", "--keepParent", contents.path, archive.path]) else {
            throw ExportError.compressionFailed
        }
        try Data(contentsOf: archive).write(to: destination, options: .atomic)
    }

    private func copyAttachments(to directory: URL) throws {
        let files = FileManager.default
        var remaining = 20_000_000
        for (index, attachment) in attachments.enumerated() {
            let name = attachment.lastPathComponent
            let input = open(attachment.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard input >= 0 else { throw ExportError.invalidAttachment(name) }
            let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? handle.close() }
            var status = stat()
            guard fstat(input, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                throw ExportError.invalidAttachment(name)
            }
            guard status.st_size <= remaining else { throw ExportError.attachmentLimit }
            let data = try handle.read(upToCount: remaining + 1) ?? Data()
            guard data.count <= remaining else { throw ExportError.attachmentLimit }
            remaining -= data.count
            let folder = directory.appendingPathComponent(String(index + 1), isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(name))
        }
    }

    private func recentLogs() -> String {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return "" }
        let cutoff = Date().addingTimeInterval(-900)
        let start = store.position(date: cutoff)
        let filter = NSPredicate(format: "subsystem == %@", "local.pulsedeck.monitor")
        guard let entries = try? store.getEntries(at: start, matching: filter) else { return "" }
        let date = ISO8601DateFormatter()
        return entries.compactMap { $0 as? OSLogEntryLog }
            .filter { $0.date >= cutoff && $0.subsystem == "local.pulsedeck.monitor" }.suffix(300).map { entry in
            "\(date.string(from: entry.date)) [\(entry.category)] \(entry.composedMessage)"
        }.joined(separator: "\n")
    }

    private func run(_ path: String, _ arguments: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationReason == .exit && task.terminationStatus == 0
    }
}

@MainActor final class DiagnosticPackageWindow {
    static let shared = DiagnosticPackageWindow()
    private var window: NSWindow?

    func show(monitor: Monitor) {
        if window?.isVisible != true {
            let controller = NSHostingController(rootView: DiagnosticPackageView(monitor: monitor))
            let report = NSWindow(contentViewController: controller)
            report.title = NSLocalizedString("PulseDeck Diagnostic Report", comment: "")
            report.styleMask = [.titled, .closable]
            report.isReleasedWhenClosed = false
            report.center()
            window = report
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct DiagnosticArchive: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .zip) { archive in
            SentTransferredFile(archive.url)
        }
    }
}

private struct DiagnosticPackageView: View {
    let monitor: Monitor
    @State private var issue = DiagnosticPackage.Issue()
    @State private var includeHardware = false
    @State private var includeProcessSample = false
    @State private var attachments: [URL] = []
    @State private var exporting = false
    @State private var archive: URL?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Describe the problem", text: $issue.summary, axis: .vertical).lineLimit(3...5)
                    HStack {
                        TextField("Name (optional)", text: $issue.name)
                        TextField("Email (optional)", text: $issue.email)
                    }
                    Toggle("Include hardware details", isOn: $includeHardware)
                    Toggle("Include a PulseDeck process sample", isOn: $includeProcessSample)
                    if includeProcessSample {
                        Text("The sample may include local file paths.").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Add Attachments…", action: addAttachments)
                    ForEach(attachments, id: \.self) { url in
                        HStack {
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Remove") { attachments.removeAll { $0 == url } }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(2)
            }
            .frame(height: 295)
            .disabled(exporting)
            Divider()
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                if let archive {
                    ShareLink(item: DiagnosticArchive(url: archive), preview: SharePreview(archive.lastPathComponent))
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([archive]) }
                }
                Spacer()
                if exporting { ProgressView().controlSize(.small) }
                Button("Export Report…", action: export)
                    .keyboardShortcut(.defaultAction)
                    .disabled(exporting)
            }
        }
        .padding(22)
        .frame(width: 545)
    }

    private func addAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.begin { response in
            guard response == .OK else { return }
            for url in panel.urls where !attachments.contains(url) { attachments.append(url) }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "PulseDeck Diagnostics.zip"
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            let package = DiagnosticPackage(report: DiagnosticReport.capture(from: monitor), issue: issue,
                                            includeHardware: includeHardware, includeProcessSample: includeProcessSample,
                                            attachments: attachments)
            exporting = true
            archive = nil
            failure = nil
            Task {
                defer { exporting = false }
                do {
                    try await Task.detached(priority: .utility) { try package.write(to: destination) }.value
                    archive = destination
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }
}
