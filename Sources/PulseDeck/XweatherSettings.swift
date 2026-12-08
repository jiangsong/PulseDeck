import SwiftUI

struct XweatherSettings: View {
    @State private var clientID = ""
    @State private var secret = ""
    @State private var message: String?

    var body: some View {
        DisclosureGroup("Xweather credentials") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Client ID", text: $clientID)
                SecureField("Client secret", text: $secret)
                HStack {
                    Button("Save to Keychain", action: save)
                        .disabled(clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Remove saved credentials", action: remove)
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 6)
        }
    }

    private func save() {
        let credentials = Xweather.Credentials(clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
                                              secret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            try credentials.save()
            clientID = ""
            secret = ""
            message = String(localized: "Xweather credentials saved.")
        } catch {
            message = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try Xweather.Credentials.remove()
            clientID = ""
            secret = ""
            message = String(localized: "Xweather credentials removed.")
        } catch {
            message = error.localizedDescription
        }
    }
}
