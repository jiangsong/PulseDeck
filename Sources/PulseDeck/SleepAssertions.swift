import Foundation
import IOKit.pwr_mgt

struct SleepAssertionOwner: Identifiable, Codable {
    struct Assertion: Hashable, Codable {
        enum Kind: String, Codable {
            case idleSystem = "PreventUserIdleSystemSleep"
            case idleDisplay = "PreventUserIdleDisplaySleep"
            case system = "PreventSystemSleep"

            init?(systemType: String) {
                switch systemType {
                case "NoIdleSleepAssertion": self = .idleSystem
                case "NoDisplaySleepAssertion": self = .idleDisplay
                default: self.init(rawValue: systemType)
                }
            }

            var label: String {
                switch self {
                case .idleSystem: NSLocalizedString("Idle sleep", comment: "Sleep assertion type")
                case .idleDisplay: NSLocalizedString("Display sleep", comment: "Sleep assertion type")
                case .system: NSLocalizedString("System sleep", comment: "Sleep assertion type")
                }
            }
        }

        let kind: Kind
        let reason: String?
        let onBehalfOf: Int32?
    }

    let id: Int32
    let name: String
    let assertions: [Assertion]

    static func read(processes: [ProcessRow]) -> [Self]? {
        var result: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&result)
        guard let raw = result?.takeRetainedValue() as NSDictionary?,
              status == kIOReturnSuccess,
              let byPID = raw as? [NSNumber: [[String: Any]]] else { return nil }
        return decode(byPID, processes: processes)
    }

    static func decode(_ byPID: [NSNumber: [[String: Any]]], processes: [ProcessRow]) -> [Self] {
        let names = Dictionary(processes.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return byPID.compactMap { key, records -> Self? in
            guard let pid = Int32(exactly: key.int64Value), pid > 0 else { return nil }
            var assertions: [Assertion] = []
            var seen: Set<Assertion> = []
            for record in records {
                guard (record["AssertLevel"] as? NSNumber)?.intValue == Int(kIOPMAssertionLevelOn),
                      let systemType = record["AssertType"] as? String,
                      let kind = Assertion.Kind(systemType: systemType) else { continue }
                let reason = (record["AssertName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let beneficiary = (record["AssertionOnBehalfOfPID"] as? NSNumber)
                    .flatMap { Int32(exactly: $0.int64Value) }.flatMap { $0 > 0 && $0 != pid ? $0 : nil }
                let assertion = Assertion(kind: kind, reason: reason.flatMap { $0.isEmpty ? nil : $0 },
                                          onBehalfOf: beneficiary)
                if seen.insert(assertion).inserted { assertions.append(assertion) }
            }
            guard !assertions.isEmpty else { return nil }
            let reportedName = records.compactMap { $0["Process Name"] as? String }.first { !$0.isEmpty }
            return Self(id: pid, name: reportedName ?? names[pid] ?? "Unknown process", assertions: assertions)
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var diagnosticLines: [String] {
        assertions.map { "pid \(id)(\(name)) \($0.kind.rawValue) named: \($0.reason ?? "—")" }
    }

    var relatedPIDs: [Int32] { [id] + assertions.compactMap(\.onBehalfOf) }
}
