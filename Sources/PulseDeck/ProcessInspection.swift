import Darwin
import Foundation
import SwiftUI
import Telemetry

struct ProcessInspection {
    let executable: String?
    let directory: URL?
    let arguments: [String]?

    enum Failure: LocalizedError {
        case changed, protectedProcess

        var errorDescription: String? {
            switch self {
            case .changed: String(localized: "This process has exited or its identity could not be verified.")
            case .protectedProcess: String(localized: "This process cannot be terminated from PulseDeck.")
            }
        }
    }

    static func read(_ row: ProcessRow) -> Self? {
        guard matches(row) else { return nil }
        let result = Self(executable: path(row.id, size: Int(MAXPATHLEN) * 4, read: pd_process_path),
                          directory: directory(row.id), arguments: arguments(row.id))
        return matches(row) ? result : nil
    }

    static func workingDirectory(_ row: ProcessRow) -> URL? {
        guard matches(row), let result = directory(row.id), matches(row) else { return nil }
        return result
    }

    static func canSignal(_ row: ProcessRow) -> Bool {
        row.id > 1 && row.id != getpid() && row.hasStartTime
    }

    static func terminate(_ row: ProcessRow, force: Bool) throws {
        guard canSignal(row) else { throw Failure.protectedProcess }
        guard matches(row) else { throw Failure.changed }
        if kill(row.id, force ? SIGKILL : SIGTERM) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func matches(_ row: ProcessRow) -> Bool {
        guard row.id > 0, row.hasStartTime else { return false }
        let current = ProcessStart(native: pd_process_start(row.id), wall: pd_process_wall_start(row.id))
        return row.startTime.matches(current)
    }

    private static func directory(_ pid: Int32) -> URL? {
        guard let value = path(pid, size: Int(MAXPATHLEN), read: pd_process_working_directory),
              value.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    private static func path(_ pid: Int32, size: Int,
                             read: (Int32, UnsafeMutablePointer<CChar>?, Int) -> Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: size)
        let length = Int(read(pid, &buffer, buffer.count))
        guard length > 0, length < buffer.count else { return nil }
        return String(validatingUTF8: buffer)
    }

    private static func arguments(_ pid: Int32) -> [String]? {
        var buffer: UnsafeMutablePointer<CChar>?
        let count = pd_copy_process_arguments(pid, &buffer)
        guard let buffer else { return nil }
        defer { free(buffer) }
        return UnsafeBufferPointer(start: buffer, count: count - 1)
            .split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }
}

struct ProcessInspectionFields: View {
    let process: ProcessRow
    let openDirectory: () -> Void
    @State private var inspection: ProcessInspection?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            field("Executable", inspection?.executable)
            field("Working Directory", inspection?.directory?.path)
            if inspection?.directory != nil {
                Button("Open Working Directory", action: openDirectory).buttonStyle(.link)
            }
            field("Launch Arguments", inspection?.arguments?.map(\.debugDescription).joined(separator: "\n"))
        }
        .onAppear { inspection = ProcessInspection.read(process) }
    }

    private func field(_ title: LocalizedStringKey, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if let value {
                Text(verbatim: value)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Unavailable").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
