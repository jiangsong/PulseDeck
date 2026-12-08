import Foundation
import SwiftUI

struct NetworkPingTarget: Hashable, Sendable {
    static let defaultsKey = "menuNetworkPingTarget"
    static let defaultHost = "1.1.1.1"

    let host: String
    let isIPv6: Bool

    init?(_ input: String) {
        let host = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.utf8.count <= 254 else { return nil }
        if host.contains(":") {
            let fields = host.split(separator: "%", omittingEmptySubsequences: false)
            var address = in6_addr()
            guard let literal = fields.first, inet_pton(AF_INET6, String(literal), &address) == 1,
                  fields.count <= 2,
                  fields.count == 1 || (!fields[1].isEmpty && fields[1].utf8.allSatisfy(Self.hostByte))
            else { return nil }
            isIPv6 = true
        } else {
            let name = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !name.isEmpty, name.utf8.count <= 253,
                  name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                          && label.utf8.allSatisfy(Self.hostByte)
                  }) else { return nil }
            isIPv6 = false
        }
        self.host = host
    }

    private static func hostByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
    }
}

struct NetworkPanelPingHosts: RawRepresentable {
    static let defaultsKey = "PulseDeck.Network.panelPingHosts"
    private(set) var hosts: [String] = []

    init() {}

    init?(rawValue: String) {
        guard let values = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)),
              values.allSatisfy({ NetworkPingTarget($0)?.host == $0 }),
              Set(values).count == values.count else { return nil }
        hosts = values
    }

    var rawValue: String {
        (try? JSONEncoder().encode(hosts)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    var targets: [NetworkPingTarget] { hosts.compactMap(NetworkPingTarget.init) }

    static func enabledTargets(in defaults: UserDefaults) -> [NetworkPingTarget] {
        guard let list = defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)),
              !list.hosts.isEmpty else { return [] }
        let layout = defaults.string(forKey: PanelLayout.defaultsKey).flatMap(PanelLayout.init(rawValue:)) ?? PanelLayout()
        return layout.isVisible(.networkPing, in: .network) ? list.targets : []
    }

    func canAdd(_ target: NetworkPingTarget) -> Bool {
        !hosts.contains(target.host)
    }

    mutating func add(_ target: NetworkPingTarget) {
        if canAdd(target) { hosts.append(target.host) }
    }

    mutating func remove(_ host: String) {
        hosts.removeAll { $0 == host }
    }

    mutating func move(_ host: String, by offset: Int) {
        guard let index = hosts.firstIndex(of: host), hosts.indices.contains(index + offset) else { return }
        hosts.swapAt(index, index + offset)
    }
}

struct NetworkPingReading: Equatable, Sendable {
    let target: NetworkPingTarget
    let milliseconds: Double?
    let checkedAt: Date

    var label: String {
        guard let milliseconds else { return "No reply" }
        return milliseconds.formatted(.number.precision(.fractionLength(milliseconds < 1 ? 3 : 1))) + " ms"
    }

    static func probe(_ target: NetworkPingTarget) async -> Self {
        var result = await run(target, ipv6: target.isIPv6)
        if !target.isIPv6, result.status == 68, !Task.isCancelled {
            result = await run(target, ipv6: true)
        }
        return Self(target: target, milliseconds: result.status == 0 ? milliseconds(in: result.output) : nil,
                    checkedAt: Date())
    }

    static func milliseconds(in output: String) -> Double? {
        for line in output.split(separator: "\n") where line.contains("icmp_seq=") {
            guard let range = line.range(of: " time="),
                  let number = line[range.upperBound...].split(separator: " ").first,
                  let milliseconds = Double(number), milliseconds.isFinite, milliseconds >= 0 else { continue }
            return milliseconds
        }
        return nil
    }

    private static let queue = DispatchQueue(label: "PulseDeck.NetworkPing", qos: .utility)

    private static func run(_ target: NetworkPingTarget, ipv6: Bool) async -> (status: Int32, output: String) {
        await withCheckedContinuation { continuation in
            queue.async {
                let process = Process()
                let pipe = Pipe()
                let timeout = DispatchWorkItem {
                    if process.isRunning { process.terminate() }
                }
                process.executableURL = URL(fileURLWithPath: ipv6 ? "/sbin/ping6" : "/sbin/ping")
                process.arguments = ["-n", "-c", "1"] + (ipv6 ? [] : ["-W", "1000"]) + [target.host]
                var environment = ProcessInfo.processInfo.environment
                environment["LC_ALL"] = "C"
                process.environment = environment
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                process.terminationHandler = { child in
                    timeout.cancel()
                    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    continuation.resume(returning: (child.terminationStatus, output))
                }
                do {
                    try process.run()
                    queue.asyncAfter(deadline: .now() + 3, execute: timeout)
                } catch {
                    continuation.resume(returning: (-1, ""))
                }
            }
        }
    }
}

struct NetworkPanelPingRows: View {
    let hosts: NetworkPanelPingHosts
    @ObservedObject var checks: NetworkChecks

    var body: some View {
        if hosts.hosts.isEmpty {
            Text("No Ping hosts configured.").foregroundStyle(.secondary)
        } else {
            ForEach(hosts.hosts, id: \.self) { host in
                let result = checks.panelPingReading(for: host)
                LabeledContent {
                    if let result {
                        if result.milliseconds != nil {
                            Text(result.label).monospacedDigit()
                        } else {
                            Text("No reply").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Checking…").foregroundStyle(.secondary)
                    }
                } label: {
                    Text(verbatim: host).lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }
}

struct NetworkPanelPingSettings: View {
    @Binding var hosts: NetworkPanelPingHosts
    @State private var input = ""

    var body: some View {
        let candidate = NetworkPingTarget(input)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(hosts.hosts, id: \.self) { host in
                HStack {
                    Text(verbatim: host).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Move up", systemImage: "chevron.up") { hosts.move(host, by: -1) }
                        .disabled(hosts.hosts.first == host)
                    Button("Move down", systemImage: "chevron.down") { hosts.move(host, by: 1) }
                        .disabled(hosts.hosts.last == host)
                    Button("Remove", systemImage: "minus.circle") { hosts.remove(host) }
                }
                .buttonStyle(.borderless)
            }
            HStack {
                TextField("Ping host", text: $input)
                    .onSubmit(add)
                    .accessibilityHint("Enter a hostname or IP address")
                Button("Add Ping host", action: add)
                    .disabled(candidate.map(hosts.canAdd) != true)
            }
            if !input.isEmpty && candidate == nil {
                Text("Enter a hostname or IP address.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func add() {
        guard let target = NetworkPingTarget(input), hosts.canAdd(target) else { return }
        hosts.add(target)
        input = ""
    }
}

struct NetworkPingTargetField: View {
    @Binding var target: String
    @State private var input = ""

    var body: some View {
        let candidate = NetworkPingTarget(input)
        HStack {
            TextField("Ping host", text: $input)
                .onSubmit(commit)
                .accessibilityHint("Enter a hostname or IP address")
            Button("Apply", action: commit)
                .disabled(candidate == nil || candidate?.host == target)
        }
        .onAppear { input = target }
        .onChange(of: target) { input = $0 }
        if candidate == nil {
            Text("Enter a hostname or IP address.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func commit() {
        guard let candidate = NetworkPingTarget(input) else { return }
        target = candidate.host
        input = candidate.host
    }
}
