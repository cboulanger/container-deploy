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

struct PasswordField: View {
    let host: String
    @Binding var password: String

    var body: some View {
        HStack {
            SecureField("Password for sudo on \(host)", text: $password).frame(maxWidth: 320)
            Text("Used only for this run, and not stored").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PlanView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let plan: Plan
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading) {
            Text("Plan for \(plan.profile.domain)").font(.headline)
            Text("Nothing has been changed yet.").foregroundStyle(.secondary)
            OutputText(text: plan.text, fromStart: true)
            if plan.needsPassword { PasswordField(host: plan.profile.sshHost, password: $password) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Deploy") {
                    dismiss()
                    model.deploy(plan, password: password)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(plan.needsPassword && password.isEmpty)
            }
        }
        .padding()
        .frame(width: 780, height: 520)
    }
}

/// Asks for the password before an update command that uses sudo
struct UpdateView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Update \(profile.domain)").font(.headline)
            Text(profile.updateCommand).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            PasswordField(host: profile.sshHost, password: $password)
            Text("sudo on the server reads the password from a file in memory, which is deleted when the command has ended.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Update") {
                    dismiss()
                    model.update(profile, password: password)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(password.isEmpty)
            }
        }
        .padding()
        .frame(width: 620)
    }
}

struct DeleteView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile
    @State private var fromServer = false
    @State private var deleteDNS = false
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete \(profile.domain)?").font(.headline)
            if profile.isExternal || profile.hostPort == 0 {
                Text("This deletes only the profile on this Mac. The server stays as it is.")
            } else {
                Picker("", selection: $fromServer) {
                    Text("Only the profile on this Mac. The site keeps running").tag(false)
                    Text("Also container, service, proxy site and certificate on the server").tag(true)
                }
                .pickerStyle(.radioGroup).labelsHidden()
                if fromServer {
                    if profile.manageDNS { Toggle("Delete the DNS record at IONOS too", isOn: $deleteDNS) }
                    Text("Data and backups stay on the server.").foregroundStyle(.secondary)
                    if profile.proxy != .none { PasswordField(host: profile.sshHost, password: $password) }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive) {
                    dismiss()
                    if fromServer { model.remove(profile, password: password, deleteDNS: deleteDNS) } else { model.forget(profile) }
                }
            }
        }
        .padding()
        .frame(width: 560)
    }
}
