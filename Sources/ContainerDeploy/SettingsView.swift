import DeployCore
import SwiftUI

/// What the app keeps in the keychain
struct SettingsView: View {
    @EnvironmentObject private var model: Model
    @State private var key = ""
    @State private var isSaved = false
    @State private var isBusy = false
    @State private var message = ""
    @State private var failed = false
    @State private var hosts: [String] = []

    var body: some View {
        Form {
            Section {
                if isSaved {
                    HStack {
                        Label("An API key is saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Spacer()
                        Button("Check") { run { try await domains() } }
                        Button("Remove") { run { try await model.ionosKey.remove(); return "The key is removed." } }
                    }
                }
                HStack {
                    SecureField(isSaved ? "Another key" : "API key", text: $key, prompt: Text("prefix.secret"))
                    Button("Save") {
                        let new = key.trimmingCharacters(in: .whitespacesAndNewlines)
                        run {
                            try await model.ionosKey.save(new)
                            key = ""
                            return try await domains()
                        }
                    }
                    .disabled(key.isEmpty)
                }
                if !message.isEmpty { Text(message).foregroundStyle(failed ? Color.red : .secondary).textSelection(.enabled) }
            } header: { Text("IONOS") } footer: {
                HStack(spacing: 4) {
                    Text("For DNS records. You can create a key at").foregroundStyle(.secondary)
                    Link("developer.hosting.ionos.de", destination: URL(string: "https://developer.hosting.ionos.de/keys")!)
                }
            }
            .disabled(isBusy)
            Section {
                if hosts.isEmpty { Text("No password is saved").foregroundStyle(.secondary) }
                ForEach(hosts, id: \.self) { host in
                    HStack {
                        Text(host)
                        Spacer()
                        Button("Remove") {
                            do { try Keychain.remove(host) } catch { message = error.localizedDescription; failed = true }
                            look()
                        }
                    }
                }
            } header: { Text("Passwords for sudo") } footer: {
                Text("To save one, tick \"Save in the keychain\" where the app asks for it. After you build the app again, macOS asks once whether it may read them.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 420)
        .task { look(); isSaved = await model.ionosKey.isSaved() }
    }

    private func look() { hosts = model.servers.map(\.name).filter(Keychain.has) }

    private func domains() async throws -> String {
        let found = try await model.ionosKey.domains()
        return "The key works, for \(found.joined(separator: ", "))."
    }

    private func run(_ work: @escaping @MainActor () async throws -> String) {
        isBusy = true
        message = ""
        Task {
            do { message = try await work(); failed = false } catch { message = error.localizedDescription; failed = true }
            isSaved = await model.ionosKey.isSaved()
            isBusy = false
        }
    }
}
