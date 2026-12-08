import AppKit
import CoreFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor struct SettingsBackup {
    private static let format = "local.pulsedeck.settings"
    private static let version = 1
    private static let maximumSize = 2 * 1024 * 1024
    private let preferences: [String: Any]

    enum BackupError: LocalizedError {
        case invalidFile, unsupportedVersion, tooLarge, invalidPreference(String)

        var errorDescription: String? {
            switch self {
            case .invalidFile: "This file is not a PulseDeck settings backup."
            case .unsupportedVersion: "This backup uses a different settings format version."
            case .tooLarge: "The settings backup exceeds 2 MB."
            case .invalidPreference(let key): "The backup contains an invalid or unsupported setting: \(key)."
            }
        }
    }

    init(defaults: UserDefaults) {
        preferences = Self.schema.keys.reduce(into: [:]) { saved, key in
            saved[key] = defaults.object(forKey: key)
        }
    }

    static func containsAppPreferences(_ domain: [String: Any]) -> Bool {
        domain.keys.contains { schema[$0] != nil }
    }

    init(contentsOf url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maximumSize + 1) ?? Data()
        guard data.count <= Self.maximumSize else { throw BackupError.tooLarge }
        guard let archive = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              archive["format"] as? String == Self.format,
              let version = archive["version"], Self.integer(version),
              let values = archive["preferences"] as? [String: Any] else {
            throw BackupError.invalidFile
        }
        guard version as? Int == Self.version else { throw BackupError.unsupportedVersion }
        try Self.validate(values)
        preferences = values
    }

    func write(to url: URL) throws {
        try Self.validate(preferences)
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["format": Self.format, "version": Self.version, "preferences": preferences],
            format: .xml, options: 0
        )
        guard data.count <= Self.maximumSize else { throw BackupError.tooLarge }
        try data.write(to: url, options: .atomic)
    }

    func restore(in defaults: UserDefaults) {
        for key in Self.schema.keys {
            if let value = preferences[key] { defaults.set(value, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        MenuLayout.migrateCombinedMenu(defaults)
    }

    static func reset(in defaults: UserDefaults) {
        for key in schema.keys { defaults.removeObject(forKey: key) }
        MenuLayout.migrateCombinedMenu(defaults)
    }

    private static func validate(_ values: [String: Any]) throws {
        for (key, value) in values where schema[key]?(value) != true {
            throw BackupError.invalidPreference(key)
        }
    }

    private static func boolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func integer(_ value: Any) -> Bool {
        !boolean(value) && value as? Int != nil
    }

    private static func transferGraphWidth(_ value: Any) -> Bool {
        guard integer(value), let width = value as? Int else { return false }
        // Version 1 archives may contain widths up to the old 120-point limit.
        return (TransferHistoryGraphWidth.range.lowerBound...120).contains(width)
    }

    private static func raw<T: RawRepresentable>(_ type: T.Type) -> (Any) -> Bool {
        { value in
            if T.RawValue.self == Int.self, !integer(value) { return false }
            return (value as? T.RawValue).flatMap(T.init(rawValue:)) != nil
        }
    }

    private static func json<T: Decodable>(_ type: T.Type, where accept: @escaping (T) -> Bool = { _ in true }) -> (Any) -> Bool {
        { value in
            guard let data = value as? Data, let decoded = try? JSONDecoder().decode(type, from: data) else { return false }
            return accept(decoded)
        }
    }

    private static let schema: [String: (Any) -> Bool] = {
        let booleans = [
            AlertRules.enabledKey,
            GlobalShortcuts.screenshotShortcutDisabledKey,
            GlobalShortcuts.pastePinShortcutDisabledKey,
            GlobalShortcuts.togglePinsShortcutDisabledKey,
            MenuLayout.weatherVisibilityKey, MenuLayout.astronomyVisibilityKey,
            MenuLayout.networkVisibilityKey, "showPowerItem", "showClockItem", "showCPUItem",
            "showGPUItem", "showMemoryItem", "showDiskItem", "showTemperatureItem", "showFanItem",
            GraphicsMemoryMenu.visibilityKey,
            "PulseDeck.Sensors.showPins", MemoryMenuDisplay.percentageKey, MemoryMenuDisplay.labelsKey,
            "menuBatteryState", "menuBatteryCustomizeStates",
            MoonMenuPreference.clockKey, MoonMenuPreference.astronomyKey,
            "menuClockSeconds", MenuClockLayout.flashingSeparatorsKey, "cpuAlerts", CPUMenuDisplay.colorKey, VolumeVisibility.capacityKey,
            CPUMenuDisplay.backgroundKey,
            WeatherForecastMetric.dateKey, PlacesWeatherView.temperatureDecimalsKey,
            MenuLayout.weatherTemperatureDecimalsKey,
            PlacesCalendarWeek.visibilityKey, PlacesCalendarView.accessPromptKey, DriveStatus.monitoringKey,
            AccessoryBattery.monitoringKey,
            SensorPreferences.frequencyMonitoringKey, FanControlMode.syncFansKey,
            DiskDisplay.rateLabelsKey, DiskDisplay.capacityLabelsKey, NetworkDisplay.arrowsKey,
            NetworkDisplay.countryFlagVPNOnlyKey, IntelSMT.defaultsKey,
            AccessoryBatteryMenuSelection.macBatteryKey
        ]
        let strings = [
            "PulseDeck.Storage.disk", "PulseDeck.Storage.volume", NetworkInterfaceVisibility.selectionKey, "PulseDeck.Power.battery",
            "menuTemperatureSensor", "menuFanSensor", PlacesPreferences.selectionKey,
            DiskDisplay.activitySourceKey, NetworkMenuSource.defaultsKey, GraphicsMemoryMenu.sourceKey
        ]
        let ranges = ["activityRange", "transferRange", "diskRange", "volumeRange", "networkRange", "sensorRange", "batteryRange"]
        var validators: [String: (Any) -> Bool] = [
            MenuLayout.primaryKey: {
                let value = $0 as? String
                return value == MenuLayout.overviewItem || value == MenuLayout.overviewCPUItem
                    || value == "Combined" || raw(MenuMetric.self)($0)
            },
            MenuLayout.combinedKey: { value in
                guard let value = value as? String else { return false }
                return value.split(separator: ",").allSatisfy { CombinedMenuBarEntry(token: String($0)) != nil }
            },
            MenuLayout.combinedMenuKey: { value in
                guard let value = value as? String else { return false }
                return value.split(separator: ",").allSatisfy { CombinedSection(rawValue: String($0)) != nil }
            },
            CombinedDropdownSelection.volumesKey: raw(CombinedDropdownSelection.self),
            CombinedDropdownSelection.sensorsKey: raw(CombinedDropdownSelection.self),
            CombinedDropdownSelection.fansKey: raw(CombinedDropdownSelection.self),
            CombinedDropdownSelection.clocksKey: raw(CombinedDropdownSelection.self),
            MenuLayout.summaryKey: metricList,
            PanelAppLaunchers.defaultsKey: raw(PanelAppLaunchers.self),
            PanelSettingsLaunchers.defaultsKey: raw(PanelSettingsLaunchers.self),
            "statusStyle": raw(StatusStyle.self),
            MenuBarSpacing.defaultsKey: raw(MenuBarSpacing.self),
            MenuBarFontSize.defaultsKey: raw(MenuBarFontSize.self),
            MenuBarFontWeight.defaultsKey: raw(MenuBarFontWeight.self),
            MenuBarTypography.condensedKey: boolean,
            MenuBarTypographyOverrides.defaultsKey: raw(MenuBarTypographyOverrides.self),
            MenuLayout.combinedAppearanceKey(MenuBarTypographyOverrides.defaultsKey): raw(MenuBarTypographyOverrides.self),
            CPUMenuDisplay.defaultsKey: raw(CPUMenuDisplay.self),
            CPUMenuReadouts.defaultsKey: raw(CPUMenuReadouts.self),
            CPUMenuScope.defaultsKey: raw(CPUMenuScope.self),
            CPUUsageMode.defaultsKey: raw(CPUUsageMode.self),
            CPUCoreColors.defaultsKey: raw(CPUCoreColors.self),
            CPUCoreColors.panelKey: raw(CPUCoreColors.self),
            CPUPanelColors.defaultsKey: raw(CPUPanelColors.self),
            NetworkPanelColors.defaultsKey: raw(NetworkPanelColors.self),
            CPUMenuHistorySample.widthKey: {
                guard integer($0), let width = $0 as? Int else { return false }
                return CPUMenuHistorySample.widths.contains(width)
            },
            MemoryMenuDisplay.defaultsKey: raw(MemoryMenuDisplay.self),
            MemoryPagingColors.defaultsKey: raw(MemoryPagingColors.self),
            MemoryMenuDisplay.historyWidthKey: {
                guard integer($0), let width = $0 as? Int else { return false }
                return MemoryMenuDisplay.historyWidths.contains(width)
            },
            "menuDiskDisplay": raw(DiskDisplay.self),
            MenuVolumeSelection.defaultsKey: raw(MenuVolumeSelection.self),
            AccessoryBatteryMenuSelection.defaultsKey: raw(AccessoryBatteryMenuSelection.self),
            GPUMenuDisplay.defaultsKey: raw(GPUMenuDisplay.self),
            MenuGraphBackgrounds.defaultsKey: raw(MenuGraphBackgrounds.self),
            GraphicsMenuHistorySample.widthKey: {
                guard integer($0), let width = $0 as? Int else { return false }
                return GraphicsMenuHistorySample.widths.contains(width)
            },
            GraphicsMemoryMenuDisplay.defaultsKey: raw(GraphicsMemoryMenuDisplay.self),
            TemperatureMenuDisplay.defaultsKey: raw(TemperatureMenuDisplay.self),
            TransferMenuGraphStyle.diskKey: raw(TransferMenuGraphStyle.self),
            TransferMenuGraphStyle.networkKey: raw(TransferMenuGraphStyle.self),
            TransferHistoryGraphWidth.diskKey: transferGraphWidth,
            TransferHistoryGraphWidth.networkKey: transferGraphWidth,
            TransferHistoryGraphColors.diskKey: raw(TransferHistoryGraphColors.self),
            TransferHistoryGraphColors.networkKey: raw(TransferHistoryGraphColors.self),
            TransferActivityThreshold.diskKey: raw(TransferActivityThreshold.self),
            TransferActivityThreshold.networkKey: raw(TransferActivityThreshold.self),
            TransferIndicatorColors.diskArrowsKey: raw(TransferIndicatorColors.self),
            TransferIndicatorColors.diskDotsKey: raw(TransferIndicatorColors.self),
            TransferIndicatorColors.networkArrowsKey: raw(TransferIndicatorColors.self),
            TransferIndicatorColors.networkDotsKey: raw(TransferIndicatorColors.self),
            NetworkRateUnit.defaultsKey: raw(NetworkRateUnit.self),
            NetworkRatePrecision.defaultsKey: raw(NetworkRatePrecision.self),
            NetworkRateUnitLength.defaultsKey: raw(NetworkRateUnitLength.self),
            VPNIndicatorVisibility.defaultsKey: raw(VPNIndicatorVisibility.self),
            NetworkSamplingMethod.defaultsKey: raw(NetworkSamplingMethod.self),
            VolumeVisibility.defaultsKey: raw(VolumeVisibility.self),
            NetworkDisplay.defaultsKey: raw(NetworkDisplay.self),
            NetworkMenuReadouts.defaultsKey: raw(NetworkMenuReadouts.self),
            WiFiMenuColors.defaultsKey: raw(WiFiMenuColors.self),
            NetworkMenuTextColors.defaultsKey: raw(NetworkMenuTextColors.self),
            InternetStatusDotAppearance.defaultsKey: raw(InternetStatusDotAppearance.self),
            NetworkPingTarget.defaultsKey: { ($0 as? String).flatMap(NetworkPingTarget.init) != nil },
            InternetCheckEndpoint.defaultsKey: {
                guard let address = $0 as? String else { return false }
                return address.isEmpty || InternetCheckEndpoint(address) != nil
            },
            PublicIPDisplay.defaultsKey: raw(PublicIPDisplay.self),
            NetworkInterfaceVisibility.defaultsKey: raw(NetworkInterfaceVisibility.self),
            LocalAddressVisibility.defaultsKey: raw(LocalAddressVisibility.self),
            BatteryMenuStyle.defaultsKey: raw(BatteryMenuStyle.self),
            BatteryMenuColors.defaultsKey: raw(BatteryMenuColors.self),
            "menuBatteryDischargingStyle": raw(BatteryMenuStyle.self),
            "menuBatteryChargingStyle": raw(BatteryMenuStyle.self),
            "menuBatteryChargedStyle": raw(BatteryMenuStyle.self),
            "menuBatteryDischargingValue": raw(BatteryMenuValue.self),
            "menuBatteryChargingValue": raw(BatteryMenuValue.self),
            "monitorChartPalette": raw(ChartPalette.self),
            MenuBarGraphTheme.lightKey: raw(MenuBarGraphTheme.self),
            MenuBarGraphTheme.darkKey: raw(MenuBarGraphTheme.self),
            PanelAppearance.defaultsKey: raw(PanelAppearance.self),
            "PulseDeck.Activity.processGrouping": raw(ProcessGrouping.self),
            NetworkProcessRanking.groupingKey: raw(ProcessGrouping.self),
            DiskProcessActivity.groupingKey: raw(ProcessGrouping.self),
            DiskProcessOrder.defaultsKey: raw(DiskProcessOrder.self),
            NetworkTrafficOrder.defaultsKey: raw(NetworkTrafficOrder.self),
            NetworkHistoryChart.defaultsKey: raw(NetworkHistoryChart.self),
            NetworkBandwidthLayout.defaultsKey: raw(NetworkBandwidthLayout.self),
            NetworkPanelRateFormat.defaultsKey: raw(NetworkPanelRateFormat.self),
            "PulseDeck.Activity.processCPUScale": raw(ProcessCPUScale.self),
            ProcessMemoryDisplay.preferenceKey: raw(ProcessMemoryDisplay.self),
            ProcessRankingLimit.cpuKey: raw(ProcessRankingLimit.self),
            ProcessRankingLimit.gpuKey: raw(ProcessRankingLimit.self),
            ProcessRankingLimit.memoryKey: raw(ProcessRankingLimit.self),
            ProcessRankingLimit.diskKey: raw(ProcessRankingLimit.self),
            ProcessRankingLimit.networkKey: raw(ProcessRankingLimit.self),
            ProcessPowerRankingLimit.preferenceKey: raw(ProcessPowerRankingLimit.self),
            "PulseDeck.Storage.chart": raw(DiskChart.self),
            DiskActivityPresentation.defaultsKey: raw(DiskActivityPresentation.self),
            DiskActivityGraphVisibility.defaultsKey: raw(DiskActivityGraphVisibility.self),
            "PulseDeck.Storage.section": raw(StorageSection.self),
            "PulseDeck.Power.chart": raw(BatteryChart.self),
            PanelLayout.defaultsKey: raw(PanelLayout.self),
            NetworkPanelPingHosts.defaultsKey: raw(NetworkPanelPingHosts.self),
            "PulseDeck.Sensors.visibility": raw(SensorVisibility.self),
            SensorPreferences.temperatureUnitKey: raw(TemperatureUnit.self),
            "PulseDeck.Sensors.pins": raw(SensorPins.self),
            SensorPinLayout.defaultsKey: raw(SensorPinLayout.self),
            SensorDetailLevel.defaultsKey: raw(SensorDetailLevel.self),
            FanCurve.defaultsKey: raw(FanCurve.self),
            FanPowerPolicy.defaultsKey: raw(FanPowerPolicy.self),
            MenuClockLayout.defaultsKey: raw(MenuClockLayout.self),
            WorldClockOrder.defaultsKey: raw(WorldClockOrder.self),
            ClockFormat.worldKey: { ($0 as? String).map { $0.count <= ClockFormat.maximumPatternLength } == true },
            TelemetryInterval.defaultsKey: raw(TelemetryInterval.self),
            PlacesCalendarMode.preferenceKey: raw(PlacesCalendarMode.self),
            PlacesFirstWeekday.preferenceKey: raw(PlacesFirstWeekday.self),
            PlacesWeekNumberFormat.preferenceKey: raw(PlacesWeekNumberFormat.self),
            PlacesAgendaScope.preferenceKey: raw(PlacesAgendaScope.self),
            PlacesCalendarVisibility.preferenceKey: raw(PlacesCalendarVisibility.self),
            WeatherForecastMetric.defaultsKey: raw(WeatherForecastMetric.self),
            DailyForecastText.defaultsKey: raw(DailyForecastText.self),
            WeatherTemperatureUnit.defaultsKey: raw(WeatherTemperatureUnit.self),
            WeatherWindUnit.defaultsKey: raw(WeatherWindUnit.self),
            WeatherPressureUnit.defaultsKey: raw(WeatherPressureUnit.self),
            WeatherVisibilityUnit.defaultsKey: raw(WeatherVisibilityUnit.self),
            WeatherPrecipitationUnit.defaultsKey: raw(WeatherPrecipitationUnit.self),
            WeatherMenuValue.defaultsKey: raw(WeatherMenuValue.self),
            WeatherRefreshInterval.defaultsKey: raw(WeatherRefreshInterval.self),
            WeatherProvider.defaultsKey: raw(WeatherProvider.self),
            AccuWeather.panelEnabledKey: boolean,
            AccuWeather.menuEnabledKey: boolean,
            WeatherPanelSource.defaultsKey: raw(WeatherPanelSource.self),
            PlacesPreferences.placesKey: json([SavedPlace].self) { Set($0.map(\.id)).count == $0.count },
            AlertRules.defaultsKey: json([AlertRule].self) { Set($0.map(\.id)).count == $0.count },
            ScreenshotPreferences.defaultsKey: json(ScreenshotPreferences.self) { $0.isValid },
            AppLanguage.selectionKey: raw(AppLanguage.self),
            ScreenshotWindows.groupsKey: { ($0 as? [String])?.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } == true },
            GlobalShortcuts.defaultsKey: json([String: ShortcutKey].self) { shortcuts in
                let targets = Dictionary(uniqueKeysWithValues: ShortcutTarget.all.map { ($0.key, $0) })
                return shortcuts.allSatisfy { entry in
                    guard let target = targets[entry.key] else { return false }
                    return entry.value.isValid(for: target)
                }
            },
            "cpuAlertPercent": { !boolean($0) && ($0 as? Double)?.isFinite == true },
            "cpuAlertSeconds": integer
        ]
        for key in booleans { validators[key] = boolean }
        for key in strings { validators[key] = { $0 is String } }
        for name in ranges { validators["PulseDeck.History." + name] = raw(HistoryRange.self) }
        validators[MenuLayout.combinedAppearanceMigratedKey] = boolean
        for key in MenuLayout.scopedAppearanceKeys {
            validators[MenuLayout.combinedAppearanceKey(key)] = validators[key]!
        }
        return validators
    }()

    private static func metricList(_ value: Any) -> Bool {
        guard let value = value as? String else { return false }
        return value.split(separator: ",").allSatisfy { MenuMetric(rawValue: String($0)) != nil }
    }
}

@MainActor struct SettingsBackupControls: View {
    let onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Settings backup").font(.subheadline.weight(.semibold))
            HStack {
                Button("Export…", action: export)
                Button("Import…", action: restore)
                Button("Reset…", action: reset)
            }
            Text("Backups include saved locations and monitoring rules.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.title = "Export PulseDeck Settings"
        panel.allowedContentTypes = [.propertyList]
        panel.nameFieldStringValue = "PulseDeck Settings.plist"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try SettingsBackup(defaults: .standard).write(to: url) }
            catch { show(error) }
        }
    }

    private func restore() {
        let panel = NSOpenPanel()
        panel.title = "Import PulseDeck Settings"
        panel.allowedContentTypes = [.propertyList]
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let backup = try SettingsBackup(contentsOf: url)
                guard confirm("Replace PulseDeck settings?", button: "Import",
                              detail: "This replaces your current layout, saved locations, shortcuts and monitoring rules.") else { return }
                backup.restore(in: .standard)
                onChange()
            } catch { show(error) }
        }
    }

    private func reset() {
        NSApp.activate(ignoringOtherApps: true)
        guard confirm("Reset PulseDeck settings?", button: "Reset",
                      detail: "This returns your preferences to their initial values and removes your saved locations, shortcuts and monitoring rules. Your recorded history remains available.") else { return }
        SettingsBackup.reset(in: .standard)
        onChange()
    }

    private func confirm(_ title: String, button: String, detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: button)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func show(_ error: Error) {
        NSAlert(error: error).runModal()
    }
}
