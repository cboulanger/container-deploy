import AppKit
import DeployCore
import SwiftUI

struct TextSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let text: String
    var file: URL?

    var body: some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            OutputText(text: text)
            HStack {
                if let file { Button("Show File") { NSWorkspace.shared.activateFileViewerSelecting([file]) } }
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 780, height: 520)
    }
}

/// Long text with a fixed width, which starts at its end
struct OutputText: NSViewRepresentable {
    let text: String
    var fromStart = false

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            view.textContainerInset = NSSize(width: 6, height: 6)
            view.string = text
            if !fromStart { DispatchQueue.main.async { view.scrollToEndOfDocument(nil) } }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let view = scroll.documentView as? NSTextView, view.string != text { view.string = text }
    }
}

/// What the user has entered, or that the keychain has the password
struct SudoPassword: Sendable {
    var text = ""
    var save = false
    var isSaved = false
    var isMissing: Bool { text.isEmpty && !isSaved }

    static func saved() -> SudoPassword { SudoPassword(isSaved: true) }

    /// macOS may show a question, so this must not run on the main thread
    func value(for host: String) throws -> String { isSaved ? try Keychain.read(host) : text }
}

struct PasswordField: View {
    let host: String
    @Binding var password: SudoPassword

    var body: some View {
        HStack {
            if password.isSaved {
                Label("The password for sudo on \(host) comes from the keychain", systemImage: "key").foregroundStyle(.secondary)
                Button("Enter Another") { password.isSaved = false }.controlSize(.small)
            } else {
                SecureField("Password for sudo on \(host)", text: $password.text).frame(maxWidth: 320)
                Toggle("Save in the keychain", isOn: $password.save).toggleStyle(.checkbox)
            }
        }
        .onAppear { password.isSaved = Keychain.has(host) }
    }
}

struct PlanView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let plan: Plan
    @State private var password = SudoPassword()
    @State private var secrets: [String: String] = [:]

    var body: some View {
        let missing = model.missingSecrets(plan)
        VStack(alignment: .leading) {
            Text("Plan for \(plan.profile.domain)").font(.headline)
            Text("Nothing has been changed yet.").foregroundStyle(.secondary)
            OutputText(text: plan.text, fromStart: true)
            if !missing.isEmpty {
                Text("The server doesn't have these secrets yet. They are stored only there:").foregroundStyle(.secondary)
                ForEach(missing, id: \.self) { name in
                    SecureField(name, text: Binding(get: { secrets[name] ?? "" }, set: { secrets[name] = $0 }), prompt: Text(name)).frame(maxWidth: 420)
                }
            }
            if plan.needsPassword { PasswordField(host: plan.profile.sshHost, password: $password) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Deploy") {
                    dismiss()
                    model.deploy(plan, password: password, entered: secrets)
                }
                .keyboardShortcut(.defaultAction)
                .disabled((plan.needsPassword && password.isMissing) || missing.contains { (secrets[$0] ?? "").isEmpty })
            }
        }
        .padding()
        .frame(width: 780, height: 520)
    }
}

struct ExportView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    @State var chosen: Set<UUID>

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export profiles").font(.headline)
            List(model.profiles) { profile in
                Toggle(isOn: Binding(get: { chosen.contains(profile.id) }, set: { if $0 { chosen.insert(profile.id) } else { chosen.remove(profile.id) } })) {
                    Text(profile.domain)
                    Text(profile.sshHost).font(.caption).foregroundStyle(.secondary)
                }
                .toggleStyle(.checkbox)
            }
            Text("The file has names of servers, paths and commands, but no values of secrets.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Select All") { chosen = Set(model.profiles.map(\.id)) }
                Button("Select None") { chosen = [] }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") {
                    dismiss()
                    model.export(chosen)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding()
        .frame(width: 520, height: 420)
    }
}

/// Shows what is in a file before anything of it is stored
struct ImportView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let items: [ImportItem]
    /// Profiles that replace a present one are only imported if the user chooses them
    @State private var chosen: Set<UUID>

    init(items: [ImportItem]) {
        self.items = items
        _chosen = State(initialValue: Set(items.filter { $0.problems.isEmpty && $0.replaces == nil }.map(\.id)))
    }

    private var ready: [ImportItem] { items.filter { chosen.contains($0.id) && model.canImport($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import profiles").font(.headline)
            Text("The profiles are only stored on this Mac. Read the commands before you import a file from somebody else: the app runs them on your server when you start an update or a deployment.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(items) { item in
                Toggle(isOn: Binding(get: { chosen.contains(item.id) && model.canImport(item) }, set: { if $0 { chosen.insert(item.id) } else { chosen.remove(item.id) } })) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(item.profile.domain).bold()
                            Text(state(item)).foregroundStyle(item.replaces != nil && !item.isSame ? Color.orange : .secondary)
                        }
                        Text(item.profile.sshHost + (item.profile.isExternal ? "" : ", " + item.profile.imageReference)).font(.caption).foregroundStyle(.secondary)
                        ForEach(item.commands, id: \.name) { command in
                            Text("\(command.name): \(command.text)").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                        ForEach(item.problems, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(!model.canImport(item))
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    dismiss()
                    model.importItems(ready)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(ready.isEmpty)
            }
        }
        .padding()
        .frame(width: 680, height: 500)
    }

    private func state(_ item: ImportItem) -> String {
        if !item.problems.isEmpty { return "can't be imported" }
        return item.replaces == nil ? "new" : item.isSame ? "the same as here" : "replaces the present profile"
    }
}

/// Asks for the password before an update command that uses sudo
struct UpdateView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile
    /// nil: update
    let action: ControlAction?
    private var title: String { action?.title ?? "Update" }
    @State private var password = SudoPassword()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(title) \(profile.domain)").font(.headline)
            Text("This command runs on the server \(profile.sshHost):")
            Text(action.map { profile.controlCommand.replacingOccurrences(of: "ACTION", with: $0.rawValue) } ?? profile.updateCommand).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            PasswordField(host: profile.sshHost, password: $password)
            Text("sudo on the server reads the password from a file in memory, which is deleted when the command has ended.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(title) {
                    dismiss()
                    if let action { model.control(profile, action, password: password) } else { model.update(profile, password: password) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(password.isMissing)
            }
        }
        .padding()
        .frame(width: 620)
    }
}

/// Deletes a profile. The server stays as it is
struct DeleteView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete the profile \(profile.domain)?").font(.headline)
            Text("This deletes only the profile on this Mac. The server stays as it is.")
            if profile.isOnServer { Text("The site keeps running. To remove it from the server, use \"Remove…\" instead.").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete Profile", role: .destructive) { dismiss(); model.forget(profile) }
            }
        }
        .padding()
        .frame(width: 520)
    }
}

/// Removes a site from the server, except its data
struct RemoveView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile
    @State private var password = SudoPassword()
    @State private var deleteDNS = false
    @State private var hasKey = false
    @State private var deleteProfile = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove \(profile.domain) from \(profile.sshHost)?").font(.headline)
            Text("The site goes offline at once.")
            GroupBox("This is removed") {
                VStack(alignment: .leading, spacing: 4) {
                    line("Container, its service and its image, unless another site uses the image")
                    line("Environment variables and secrets on the server")
                    if profile.proxy != .none { line("Site of the web server, and the certificate") }
                    Toggle("DNS record at IONOS", isOn: $deleteDNS).disabled(!hasKey)
                    if !hasKey { Text("For this, enter the API key in the settings (⌘,)").font(.caption).foregroundStyle(.secondary) }
                    Toggle("Profile on this Mac", isOn: $deleteProfile)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            GroupBox("This stays on the server") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(profile.volumes) { Text($0.source).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                    Text("Backups in ~/container-deploy/\(profile.domain)/backups, if there are any").textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            if profile.proxy != .none { PasswordField(host: profile.sshHost, password: $password) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) {
                    dismiss()
                    model.remove(profile, password: password, deleteDNS: deleteDNS && hasKey, deleteProfile: deleteProfile)
                }
                .disabled(profile.proxy != .none && password.isMissing)
            }
        }
        .padding()
        .frame(width: 600)
        .task { hasKey = await model.ionosKey.isSaved(); deleteDNS = hasKey }
    }

    private func line(_ text: String) -> some View { Label(text, systemImage: "checkmark") }
}
