import SwiftUI

struct DriveHealthView: View {
    let enabled: Bool
    let drives: [DriveStatus]
    var temperatureUnit: TemperatureUnit = .celsius

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Drive health").font(.headline)
            if !enabled {
                Text("S.M.A.R.T. monitoring is off.").foregroundStyle(.secondary)
            } else if drives.isEmpty {
                Text("No drive health readings available.").foregroundStyle(.secondary)
            } else {
                ForEach(drives) { drive in
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(drive.name + " · S.M.A.R.T.", value: drive.health)
                        if let temperature = drive.smartTemperatureCelsius {
                            LabeledContent("Drive temperature", value: temperatureUnit.text(temperature, decimals: 1))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 10)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
