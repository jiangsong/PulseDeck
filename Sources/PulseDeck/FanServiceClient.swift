import AppKit
import ServiceManagement
import SwiftUI

@MainActor final class FanServiceClient: ObservableObject {
    private static let service = SMAppService.daemon(plistName: FanService.name + ".plist")
    private let registrationStatus: () -> SMAppService.Status?
    private let makeConnection: () throws -> NSXPCConnection
    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var requestID: UUID?
    private var applyingSelection: FanControlMode?
    private var pendingCurve: FanServiceRequest?
    private var checkID: UUID?
    private var heartbeat: Task<Void, Never>?
    private var restoringForRemoval = false
    @Published private(set) var registration: SMAppService.Status = .notRegistered
    @Published private(set) var appliedRequest: FanServiceRequest? {
        didSet {
            if appliedRequest == nil {
                heartbeat?.cancel()
                heartbeat = nil
            } else if heartbeat == nil {
                startHeartbeat()
            }
        }
    }
    @Published private(set) var isApplying = false
    @Published private(set) var message: String?
    private(set) var manualFloors: [Int: Int] = [:]

    var active: Bool { appliedRequest != nil }

    init(registrationStatus: (() -> SMAppService.Status?)? = nil,
         makeConnection: (() throws -> NSXPCConnection)? = nil) {
        self.registrationStatus = registrationStatus ?? {
            FanService.supportsFanControl ? Self.service.status : nil
        }
        self.makeConnection = makeConnection ?? {
            let connection = NSXPCConnection(machServiceName: FanService.name, options: .privileged)
            connection.setCodeSigningRequirement(try FanService.codeRequirement())
            return connection
        }
    }

    func refreshRegistration() {
        if let status = registrationStatus(), registration != status { registration = status }
    }

    func enable() {
        guard FanService.supportsFanControl else { return }
        message = nil
        do {
            try Self.service.register()
        } catch {
            message = error.localizedDescription
        }
        refreshRegistration()
        if registration == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func apply(_ request: FanServiceRequest) {
        guard !restoringForRemoval else { return }
        submit(request)
    }

    func restoreForRemoval() async throws {
        refreshRegistration()
        guard registration == .enabled else { return }
        guard !isApplying else {
            throw ApplicationRemoval.Failure(
                detail: String(localized: "Wait for the current fan setting to finish, then try again."))
        }
        restoringForRemoval = true
        defer { restoringForRemoval = false }
        var confirmed = false
        submit(.system) { confirmed = true }
        let deadline = ContinuousClock.now + .seconds(9)
        while isApplying, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard confirmed else {
            throw ApplicationRemoval.Failure(detail: message ??
                String(localized: "PulseDeck could not confirm that automatic fan control was restored."))
        }
    }

    private func submit(_ request: FanServiceRequest, onRestored: (() -> Void)? = nil) {
        refreshRegistration()
        guard registration == .enabled, request.mode != nil else { return }
        pendingCurve = nil
        do {
            let data = try JSONEncoder().encode(request)
            if connection == nil { try connect() }
            guard let connection, let connectionID else { return }
            let operation = UUID()
            requestID = operation
            applyingSelection = request.selection
            checkID = nil
            isApplying = true
            message = nil
            let remote = proxy(connection, id: connectionID)
            remote?.setMode(data) { [weak self] error in
                Task { @MainActor in
                    guard let self, self.requestID == operation else { return }
                    let pendingCurve = self.pendingCurve
                    self.pendingCurve = nil
                    self.requestID = nil
                    self.applyingSelection = nil
                    self.isApplying = false
                    self.message = error
                    if error != nil {
                        self.renewControl()
                    } else if case .system = request {
                        self.appliedRequest = nil
                        onRestored?()
                    } else {
                        self.appliedRequest = request
                        if case .manual(let floors) = request { self.manualFloors = floors }
                        if request.selection == .curve, let pendingCurve, pendingCurve != request {
                            self.apply(pendingCurve)
                        }
                    }
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.requestID == operation else { return }
                self.disconnect(message: "The fan service did not respond.")
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func updateActiveCurve(_ curve: FanCurve) {
        let request = FanServiceRequest.curve(curve.rawValue)
        if let applyingSelection {
            if applyingSelection == .curve { pendingCurve = request }
        } else if appliedRequest?.selection == .curve, appliedRequest != request {
            apply(request)
        }
    }

    private func startHeartbeat() {
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    return
                }
                guard let self else { return }
                self.renewControl()
            }
        }
    }

    private func renewControl() {
        guard active, !isApplying, checkID == nil, let connection, let connectionID else { return }
        let operation = UUID()
        checkID = operation
        proxy(connection, id: connectionID)?.ownsControl { [weak self] renewed in
            Task { @MainActor in
                guard let self, self.checkID == operation else { return }
                self.checkID = nil
                if !self.isApplying, !renewed {
                    self.appliedRequest = nil
                    if self.message == nil { self.message = "The fan service released control." }
                }
            }
        }
    }

    func disconnect(message: String? = nil) {
        connectionID = nil
        requestID = nil
        applyingSelection = nil
        pendingCurve = nil
        checkID = nil
        connection?.invalidate()
        connection = nil
        appliedRequest = nil
        isApplying = false
        self.message = message
    }

    private func connect() throws {
        let id = UUID()
        let connection = try makeConnection()
        connection.remoteObjectInterface = NSXPCInterface(with: FanServiceProtocol.self)
        let closed: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                self?.connectionLost(id)
            }
        }
        connection.interruptionHandler = closed
        connection.invalidationHandler = closed
        self.connection = connection
        connectionID = id
        connection.resume()
    }

    private func proxy(_ connection: NSXPCConnection, id: UUID) -> FanServiceProtocol? {
        connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
            Task { @MainActor in
                self?.connectionLost(id)
            }
        } as? FanServiceProtocol
    }

    private func connectionLost(_ id: UUID) {
        guard connectionID == id else { return }
        disconnect(message: "The fan service connection closed.")
    }
}

struct FanControlSettings: View {
    @ObservedObject var client: FanServiceClient
    let sensors: [Sensor]
    let fans: [FanReading]
    let isPaused: Bool
    @AppStorage(FanCurve.defaultsKey) private var curve = FanCurve()
    @AppStorage(FanControlMode.syncFansKey) private var syncFans = false
    @State private var mode: FanControlMode = .system
    @State private var manual: [Int: Int] = [:]
    @State private var pendingManualEdit: FanServiceRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch client.registration {
            case .enabled:
                Picker("Fan mode", selection: Binding(
                    get: { mode },
                    set: {
                        mode = $0
                        pendingManualEdit = nil
                    }
                )) {
                    ForEach(FanControlMode.allCases) { Text($0.title).tag($0) }
                }
                if mode == .manual {
                    Group {
                        if let range = synchronizedRange {
                            Toggle("Sync fans", isOn: Binding(get: { syncFans }, set: {
                                pendingManualEdit = nil
                                syncFans = $0
                            }))
                            .help("Use the same requested minimum for all fans. Each fan retains its own firmware minimum.")
                            if syncFans {
                                manualControl(name: "All fans", floor: synchronizedFloor(in: range), range: range)
                            }
                        }
                        if !syncFans || synchronizedRange == nil {
                            ForEach(fans) { fan in
                                manualControl(name: fan.name, floor: individualFloor(for: fan),
                                              range: FanControlMode.manualSliderRange(for: fan))
                            }
                        }
                    }
                    .disabled(isPaused || client.isApplying)
                } else if mode == .curve {
                    FanCurveSettings(sensors: sensors, fans: fans, isPreview: false)
                }
                HStack {
                    Button(mode == .manual && !isManualActive ? "Enable manual control" : "Apply fan mode") {
                        pendingManualEdit = nil
                        client.apply(request)
                    }
                        .disabled(isPaused || client.isApplying || request.mode == nil || (fans.isEmpty && mode != .system))
                    if client.active && mode != .system {
                        Button("Use system automatic") {
                            pendingManualEdit = nil
                            mode = .system
                            client.apply(.system)
                        }
                        .disabled(client.isApplying)
                    }
                }
                if let applied = client.appliedRequest {
                    LabeledContent("Active fan mode", value: applied.selection.title)
                        .foregroundStyle(.secondary)
                }
            default:
                FanServiceRegistration(client: client, isPaused: isPaused)
            }
            if client.registration == .enabled, let message = client.message {
                Text(message).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            client.refreshRegistration()
            manual = client.manualFloors
            mode = client.appliedRequest?.selection ?? .system
        }
        .onDisappear { pendingManualEdit = nil }
        .onChange(of: isPaused || !isManualActive) { disabled in
            if disabled { pendingManualEdit = nil }
        }
        .onChange(of: curve) { saved in
            if !isPaused { client.updateActiveCurve(saved) }
        }
        .task(id: liveManualRequest) {
            guard let update = liveManualRequest else { return }
            do {
                try await Task.sleep(for: .milliseconds(160))
            } catch {
                return
            }
            guard !Task.isCancelled, liveManualRequest == update else { return }
            pendingManualEdit = nil
            client.apply(update)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            client.refreshRegistration()
        }
    }

    private var synchronizedRange: ClosedRange<Double>? {
        FanControlMode.synchronizedManualRange(for: fans)
    }

    private func individualFloor(for fan: FanReading) -> Binding<Int> {
        Binding(
            get: { FanControlMode.manualFloor(for: fan, values: manual) },
            set: { value in
                manual[fan.id] = value
                if isManualActive { pendingManualEdit = request }
            }
        )
    }

    private func synchronizedFloor(in range: ClosedRange<Double>) -> Binding<Int> {
        Binding(
            get: { FanControlMode.synchronizedManualFloor(for: fans, values: manual, range: range) },
            set: { value in
                let floor = min(max(value, Int(range.lowerBound)), Int(range.upperBound))
                for fan in fans { manual[fan.id] = floor }
                if isManualActive { pendingManualEdit = request }
            }
        )
    }

    private func manualControl(name: String, floor: Binding<Int>, range: ClosedRange<Double>?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(LocalizedStringKey(name))
                Spacer()
                TextField("Minimum RPM", value: floor, format: .number.grouping(.never))
                    .frame(maxWidth: 85)
                    .accessibilityLabel("\(name) minimum RPM")
                Text("RPM").foregroundStyle(.secondary)
            }
            if let range {
                Slider(value: Binding(
                    get: { min(max(Double(floor.wrappedValue), range.lowerBound), range.upperBound) },
                    set: { floor.wrappedValue = Int($0) }
                ), in: range, step: 1) {
                    Text("\(name) minimum RPM")
                }
                .labelsHidden()
                .help("Set the requested minimum. The fan service preserves the system minimum.")
            }
        }
    }

    private var isManualActive: Bool {
        client.appliedRequest?.selection == .manual
    }

    private var liveManualRequest: FanServiceRequest? {
        guard mode == .manual, !isPaused, !client.isApplying, client.registration == .enabled,
              let pendingManualEdit, pendingManualEdit == request,
              pendingManualEdit.isManualAdjustment(from: client.appliedRequest) else { return nil }
        return pendingManualEdit
    }

    private var request: FanServiceRequest {
        mode.request(fans: fans, manual: manual, curve: curve, synchronizeManual: syncFans)
    }
}

struct FanServiceRegistration: View {
    @ObservedObject var client: FanServiceClient
    let isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch client.registration.registrationStatus(bundledDaemon: FanService.name) {
            case .enabled:
                Text("Fan service enabled").foregroundStyle(.secondary)
            case .requiresApproval:
                Button("Approve fan service in System Settings") { client.openApprovalSettings() }
            case .notRegistered:
                Button("Enable fan control") { client.enable() }.disabled(isPaused)
            default:
                Text("The background fan service is unavailable.").foregroundStyle(.secondary)
            }
            if let message = client.message { Text(message).foregroundStyle(.secondary) }
        }
        .onAppear(perform: client.refreshRegistration)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            client.refreshRegistration()
        }
    }
}
