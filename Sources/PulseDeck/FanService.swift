import Darwin
import Foundation
import OSLog
import Security
import Telemetry

enum FanControlMode: String, CaseIterable, Identifiable {
    case system, manual, curve

    static let manualRPM = 1...Int(UInt16.max / 4)
    static let syncFansKey = "PulseDeck.Fans.syncManualFloors"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: return "System automatic"
        case .manual: return "Manual minimum speed"
        case .curve: return "Temperature curve"
        }
    }

    func request(fans: [FanReading], manual: [Int: Int], curve: FanCurve,
                 synchronizeManual: Bool = false) -> FanServiceRequest {
        switch self {
        case .system:
            return .system
        case .manual:
            if synchronizeManual, let range = Self.synchronizedManualRange(for: fans) {
                let floor = Self.synchronizedManualFloor(for: fans, values: manual, range: range)
                return .manual(Dictionary(uniqueKeysWithValues: fans.map { ($0.id, floor) }))
            }
            return .manual(Dictionary(uniqueKeysWithValues: fans.map { ($0.id, Self.manualFloor(for: $0, values: manual)) }))
        case .curve:
            return .curve(curve.rawValue)
        }
    }

    func powerRuleRequest(fans: [FanReading], manual: [Int: Int], curve: FanCurve) -> FanServiceRequest? {
        switch self {
        case .system:
            return .system
        case .curve:
            guard !fans.isEmpty else { return nil }
            return request(fans: fans, manual: manual, curve: curve)
        case .manual:
            guard !fans.isEmpty, fans.allSatisfy({ manual[$0.id] != nil }) else { return nil }
            let request = request(fans: fans, manual: manual, curve: curve)
            return request.mode != nil ? request : nil
        }
    }

    static func manualFloor(for fan: FanReading, values: [Int: Int]) -> Int {
        if let saved = values[fan.id] { return saved }
        guard let minimum = fan.minimumRPM, (0...Double(manualRPM.upperBound)).contains(minimum) else { return 0 }
        return max(manualRPM.lowerBound, Int(minimum.rounded(.down)))
    }

    static func manualSliderRange(for fan: FanReading) -> ClosedRange<Double>? {
        guard let maximum = fan.maximumRPM,
              (1...Double(UInt16.max) / 4).contains(maximum),
              maximum.rounded(.down) > Double(manualRPM.lowerBound) else { return nil }
        return Double(manualRPM.lowerBound)...maximum.rounded(.down)
    }

    static func synchronizedManualRange(for fans: [FanReading]) -> ClosedRange<Double>? {
        guard fans.count > 1 else { return nil }
        let ranges = fans.compactMap(manualSliderRange)
        guard ranges.count == fans.count, let maximum = ranges.map(\.upperBound).min() else { return nil }
        return Double(manualRPM.lowerBound)...maximum
    }

    static func synchronizedManualFloor(for fans: [FanReading], values: [Int: Int],
                                        range: ClosedRange<Double>) -> Int {
        let lowest = fans.map { manualFloor(for: $0, values: values) }.min() ?? manualRPM.lowerBound
        return min(max(lowest, Int(range.lowerBound)), Int(range.upperBound))
    }
}

enum FanServiceRequest: Codable, Equatable {
    case system
    case manual([Int: Int])
    case curve(String)

    var selection: FanControlMode {
        switch self {
        case .system: return .system
        case .manual: return .manual
        case .curve: return .curve
        }
    }

    func isManualAdjustment(from active: Self?) -> Bool {
        selection == .manual && active?.selection == .manual && self != active && mode != nil
    }

    var mode: FanControl.Mode? {
        switch self {
        case .system:
            return .system
        case .manual(let floors):
            guard !floors.isEmpty, floors.allSatisfy({
                (0..<Int(PDMaxFans)).contains($0.key) && FanControlMode.manualRPM.contains($0.value)
            }) else { return nil }
            return .manual(floors)
        case .curve(let raw):
            return FanCurve(rawValue: raw).map(FanControl.Mode.curve)
        }
    }
}

final class FanServiceRuntime {
    typealias Telemetry = () -> (fans: [FanReading]?, sensors: [Sensor])

    private static let controlTimeout: Duration = .seconds(10)
    private let queue = DispatchQueue(label: "local.pulsedeck.monitor.fans.control")
    private let control: FanControl
    private let telemetry: Telemetry
    private let now: () -> ContinuousClock.Instant
    private var active: (owner: UUID, mode: FanControl.Mode, deadline: ContinuousClock.Instant)?
    private var recovering = true
    private var stopped = false

    init(control: FanControl, telemetry: @escaping Telemetry,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.control = control
        self.telemetry = telemetry
        self.now = now
    }

    func setMode(_ mode: FanControl.Mode, owner: UUID) -> String? {
        queue.sync {
            guard !stopped else { return "The fan service is stopping." }
            expireControl()
            if let active, active.owner != owner {
                return "Another PulseDeck window is controlling the fans."
            }
            if case .system = mode {
                return restore() ? nil : "The service is retrying fan restoration."
            }
            if recovering, !restore() {
                return "Restore the previous fan settings before starting a new session."
            }
            guard evaluate(mode) else {
                _ = restore()
                return "Fan control is unavailable with the current fan or temperature readings."
            }
            active = (owner, mode, now().advanced(by: Self.controlTimeout))
            return nil
        }
    }

    func disconnect(_ owner: UUID) {
        queue.sync {
            if active?.owner == owner { _ = restore() }
        }
    }

    func renewControl(_ owner: UUID) -> Bool {
        queue.sync {
            guard active?.owner == owner else { return false }
            let time = now()
            expireControl(at: time)
            guard active != nil else {
                _ = restore()
                return false
            }
            active?.deadline = time.advanced(by: Self.controlTimeout)
            return true
        }
    }

    func tick() {
        queue.sync {
            guard !stopped else { return }
            expireControl()
            if let active {
                if !evaluate(active.mode) { _ = restore() }
            } else if recovering {
                _ = restore()
            }
        }
    }

    private func expireControl(at time: ContinuousClock.Instant? = nil) {
        guard let active, (time ?? now()) >= active.deadline else { return }
        self.active = nil
        recovering = true
    }

    func stop() -> Bool {
        queue.sync {
            stopped = true
            return restore()
        }
    }

    private func restore() -> Bool {
        active = nil
        let update = try? control.apply(.system, fans: nil, sensors: [])
        recovering = update?.unresolvedRestores.isEmpty != true
        return !recovering
    }

    private func evaluate(_ mode: FanControl.Mode) -> Bool {
        let readings = telemetry()
        guard let fans = readings.fans, !fans.isEmpty else { return false }
        let selected: [FanReading]
        switch mode {
        case .system:
            return false
        case .manual(let requested):
            selected = fans.filter { requested[$0.id] != nil }
            guard selected.count == requested.count else { return false }
        case .curve(let curve):
            selected = fans
            guard curve.temperature(in: FanCurve.temperatures(from: readings.sensors)) != nil else { return false }
        }
        guard selected.allSatisfy({
            ($0.firmwareMode == .automatic || $0.firmwareMode == .system ||
                (control.session.permitsOwnedManualMode && $0.firmwareMode == .forced)) &&
                $0.minimumRPM != nil && $0.maximumRPM != nil
        }), let update = try? control.apply(mode, fans: selected, sensors: readings.sensors),
            update.unresolvedRestores.isEmpty, update.floors.count == selected.count else { return false }
        return update.floors.values.allSatisfy { $0 == PDFanFloorApplied || $0 == PDFanFloorUnchanged }
    }
}

@objc protocol FanServiceProtocol {
    func setMode(_ data: Data, reply: @escaping (String?) -> Void)
    func ownsControl(reply: @escaping (Bool) -> Void)
}

private final class FanServicePeer: NSObject, FanServiceProtocol {
    let id = UUID()
    let runtime: FanServiceRuntime
    private let lock = NSLock()
    private var connected = true

    init(runtime: FanServiceRuntime) {
        self.runtime = runtime
    }

    func setMode(_ data: Data, reply: @escaping (String?) -> Void) {
        guard data.count <= 16_384, let request = try? JSONDecoder().decode(FanServiceRequest.self, from: data),
              let mode = request.mode else {
            reply("Invalid fan control settings.")
            return
        }
        lock.lock()
        let result = connected ? runtime.setMode(mode, owner: id) : "The fan service connection closed."
        lock.unlock()
        reply(result)
    }

    func close() {
        lock.lock()
        connected = false
        runtime.disconnect(id)
        lock.unlock()
    }

    func ownsControl(reply: @escaping (Bool) -> Void) {
        let renewed = lock.withLock { connected && runtime.renewControl(id) }
        reply(renewed)
    }
}

final class FanService: NSObject, NSXPCListenerDelegate {
    static let name = "local.pulsedeck.monitor.fans"
    private let runtime: FanServiceRuntime
    private static let logger = Logger(subsystem: "local.pulsedeck.monitor", category: "FanService")

    enum StartupError: Error {
        case unsupportedHost, missingSignature, invalidStateDirectory
    }

    private static let controlCapability = pd_smc_fan_control_capability()
    static let hasTargetSpeedKeys = controlCapability == PDFanControlTargetKeys
    static let usesExperimentalTargetControl: Bool = {
        #if PULSEDECK_EXPERIMENTAL_FAN_TARGET && arch(arm64)
        return hasTargetSpeedKeys
        #else
        return false
        #endif
    }()
    static let supportsFanControl = controlCapability == PDFanControlMinimum || usesExperimentalTargetControl

    init(runtime: FanServiceRuntime) {
        self.runtime = runtime
    }

    static func codeRequirement() throws -> String {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var source: CFString?
        let flags = SecCSFlags()
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, flags, &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, flags, &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, flags, &source) == errSecSuccess, let source else {
            throw StartupError.missingSignature
        }
        return source as String
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let peer = FanServicePeer(runtime: runtime)
        connection.exportedInterface = NSXPCInterface(with: FanServiceProtocol.self)
        connection.exportedObject = peer
        connection.interruptionHandler = { peer.close() }
        connection.invalidationHandler = { peer.close() }
        connection.resume()
        return true
    }

    static func run() throws -> Never {
        guard geteuid() == 0 else { throw StartupError.unsupportedHost }
        #if arch(x86_64)
        guard supportsFanControl else { throw StartupError.unsupportedHost }
        #endif
        let requirement = try codeRequirement()
        let directory = URL(fileURLWithPath: "/var/db/\(name)", isDirectory: true)
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw StartupError.invalidStateDirectory }
        var state = stat()
        guard lstat(directory.path, &state) == 0, state.st_uid == 0,
              (state.st_mode & S_IFMT) == S_IFDIR, (state.st_mode & 0o777) == 0o700 else {
            throw StartupError.invalidStateDirectory
        }

        let session: any FanSpeedSession
        if usesExperimentalTargetControl {
            session = try FanTargetSession(directory: directory)
        } else {
            // Recover an interrupted experimental session when replacing a test build.
            if FileManager.default.fileExists(atPath: directory.appendingPathComponent("fan-targets.json").path) {
                let target = try FanTargetSession(directory: directory)
                guard try target.restore(except: []).isEmpty else {
                    throw FanFloorSession.Error.recoveryRequired
                }
            }
            session = try FanFloorSession(directory: directory)
        }
        let runtime = FanServiceRuntime(control: FanControl(session: session),
                                        telemetry: Sampler.fanTelemetry)
        let delegate = FanService(runtime: runtime)
        let listener = NSXPCListener(machServiceName: name)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = delegate

        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termination.setEventHandler {
            listener.invalidate()
            if !runtime.stop() {
                logger.error("Fan restoration remains pending in the service journal.")
            }
            exit(0)
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3), leeway: .milliseconds(250))
        timer.setEventHandler { runtime.tick() }
        runtime.tick()
        listener.resume()
        termination.resume()
        timer.resume()
        withExtendedLifetime((listener, delegate, termination, timer)) { dispatchMain() }
    }
}
