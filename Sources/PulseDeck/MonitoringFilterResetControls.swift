import SwiftUI

struct MonitoringFilterResetControls: View {
    @Binding var volumes: Set<String>
    @Binding var sensors: Set<String>
    @Binding var interfaces: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Hidden Items").font(.headline)
            resetButton("Show all volumes", hidden: $volumes)
            resetButton("Show all sensors", hidden: $sensors)
            resetButton("Show all network interfaces", hidden: $interfaces)
        }
    }

    private func resetButton(_ title: String, hidden: Binding<Set<String>>) -> some View {
        Button(title) { hidden.wrappedValue.removeAll() }
            .disabled(hidden.wrappedValue.isEmpty)
    }
}
