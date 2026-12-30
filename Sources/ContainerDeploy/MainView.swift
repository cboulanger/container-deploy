import AppKit
import DeployCore
import SwiftUI

struct MainView: View {
    @EnvironmentObject private var model: Model

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.servers, id: \.name) { server in
                    Section(server.name) {
                        ForEach(server.profiles) { SiteRow(profile: $0).tag($0.id) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .safeAreaInset(edge: .bottom) { buttons }
        } detail: {
            if let profile = model.selected { SiteView(profile: profile).id(profile.id) } else if model.selection.count > 1 {
                ContentUnavailableView {
                    Label("\(model.selection.count) profiles selected", systemImage: "shippingbox")
                } actions: { Button("Export…") { model.askForExport() } }
            } else {
                ContentUnavailableView {
                    Label("No profile", systemImage: "shippingbox")
                } description: { Text("A profile describes one site on one of your servers.") } actions: {
                    Button("New Profile") { model.edit(nil) }
                    Button("Import Profiles…") { model.chooseImport() }
                }
            }
        }
        .toolbar {
            Button { model.refresh() } label: { Label("Check all sites", systemImage: "arrow.clockwise") }.help("Check all sites")
        }
        .sheet(item: $model.sheet) { sheet in
            Group {
                switch sheet {
                case .editor(let profile, let isNew): EditorView(profile: profile, isNew: isNew)
                case .plan(let plan): PlanView(plan: plan)
                case .logs(let profile, let text): TextSheet(title: "Messages of \(profile.domain)", text: text)
                case .output(let id): TextSheet(title: model.runs[id]?.title ?? "", text: (model.runs[id]?.lines ?? []).joined(separator: "\n"), file: model.runs[id]?.logFile)
                case .delete(let profile): DeleteView(profile: profile)
                case .remove(let p): RemoveView(profile: p)
                case .password(let profile, let action): UpdateView(profile: profile, action: action)
                case .importing(let items): ImportView(items: items)
                case .exporting(let ids): ExportView(chosen: ids)
                }
            }
            .environmentObject(model)
        }
        .alert("Container Deploy", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("OK") {}
        } message: { Text(model.problem ?? "") }
    }

    private var buttons: some View {
        HStack {
            Button { model.edit(nil) } label: { Image(systemName: "plus") }.help("New profile")
            Button { if let p = model.selected { model.duplicate(p) } } label: { Image(systemName: "plus.square.on.square") }.help("Duplicate").disabled(model.selected == nil)
            Button { if let p = model.selected { model.sheet = .delete(p) } } label: { Image(systemName: "trash") }.help("Delete")
                .disabled(model.selected.map(model.isBusy) ?? true)
            Spacer()
            Button { model.chooseImport() } label: { Image(systemName: "square.and.arrow.down") }.help("Import profiles")
            Button { model.askForExport() } label: { Image(systemName: "square.and.arrow.up") }.help("Export profiles").disabled(model.profiles.isEmpty)
        }
        .buttonStyle(.borderless)
        .padding(10)
        .background(.bar)
    }
}

/// Colour and words for the state of a site
struct SiteState {
    let color: Color
    let text: String

    init(_ profile: Profile, _ status: SiteStatus?, checking: Bool, running: Bool) {
        guard let status else {
            (color, text) = (.secondary, running ? "working" : checking ? "checking" : profile.hostPort == 0 && !profile.isExternal ? "not deployed yet" : "unknown")
            return
        }
        if running { (color, text) = (.accentColor, "working") } else if !status.error.isEmpty { (color, text) = (.red, "no connection")
        } else if profile.isExternal && status.container.isEmpty {
            // Containers of root and services without a container can't be seen, only whether they answer
            (color, text) = status.answers ? (.green, "running") : (.red, "does not answer")
        } else if status.container == "running" && status.answers { (color, text) = (.green, "running")
        } else if status.container == "running" { (color, text) = (.orange, "running, but does not answer")
        } else if status.container.isEmpty {
            switch status.service {
            case "": (color, text) = (.secondary, "not deployed yet")
            case "inactive": (color, text) = (.secondary, "stopped")
            case "failed": (color, text) = (.red, "failed")
            default: (color, text) = (.orange, "starting")
            }
        } else { (color, text) = (.red, status.container == "exited" ? "stopped" : status.container) }
    }
}

/// Shows that the registry has a newer image
struct UpdateBadge: View {
    let update: ImageUpdate?
    var short = false

    var body: some View {
        if case .available(let built) = update {
            let time = built.map { "built " + $0.formatted(date: .abbreviated, time: .shortened) }
            // Not a Label, whose icon gets the colour of the list
            HStack(spacing: 4) {
                Image(systemName: "arrow.up")
                Text(short ? "Update" : ["Update available", time].compactMap { $0 }.joined(separator: ", "))
            }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Color.blue, in: Capsule())
                .fixedSize()
                .help(["The registry has a newer image for this tag", time].compactMap { $0 }.joined(separator: ", "))
        }
    }
}

struct SiteRow: View {
    @EnvironmentObject private var model: Model
    let profile: Profile

    var body: some View {
        let state = SiteState(profile, model.statuses[profile.id], checking: model.checking.contains(profile.id), running: model.runs[profile.id]?.state == .running)
        HStack(alignment: .firstTextBaseline) {
            Circle().fill(state.color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.domain)
                Text(state.text).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            UpdateBadge(update: model.updates[profile.id], short: true)
        }
        .padding(.vertical, 2)
    }
}

struct SiteView: View {
    @EnvironmentObject private var model: Model
    let profile: Profile

    private var status: SiteStatus? { model.statuses[profile.id] }
    private var run: Run? { model.runs[profile.id] }
    private var isDeployed: Bool { !(status?.container ?? "").isEmpty || !(status?.service ?? "").isEmpty }
    @State private var asksToStop = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(profile.domain).font(.title2.bold()).textSelection(.enabled)
                actions
                if let error = status?.error, !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if model.hasNewSecrets(profile) {
                    Label("New secrets are not on the server yet. Apply the changes before you quit.", systemImage: "key").foregroundStyle(.orange)
                }
                state
                if let run { RunView(profile: profile, run: run) }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !profile.isHealthOnly {
                HStack {
                    if profile.onlyShown {
                        // Nothing to deploy or update here
                    } else if isDeployed || profile.isExternal {
                        Button("Update") { model.askAndUpdate(profile) }.buttonStyle(.borderedProminent).help("Download and start the newest image of the tag")
                        if !profile.isExternal { Button("Apply Changes…") { model.preparePlan(profile) }.help("Bring the server up to date with the profile") }
                    } else {
                        Button("Deploy…") { model.preparePlan(profile) }.buttonStyle(.borderedProminent)
                    }
                    Button("Open") { if let url = URL(string: "https://\(profile.domain)") { NSWorkspace.shared.open(url) } }
                    Button("Logs") { model.showLogs(profile) }.disabled(!isDeployed && profile.logCommand.isEmpty)
                }
            }
            HStack {
                ForEach(status?.actions(profile) ?? [], id: \.self) { action in
                    Button(action == .stop ? "Stop…" : action.title) { if action == .stop { asksToStop = true } else { model.askAndControl(profile, action) } }
                }
                Button("Edit Profile") { model.edit(profile) }
                if profile.isOnServer { Button("Remove…", role: .destructive) { model.sheet = .remove(profile) }.help("Remove everything from the server except the data") }
            }
        }
        .disabled(model.isBusy(profile))
        .confirmationDialog("Stop \(profile.domain)?", isPresented: $asksToStop) {
            Button("Stop", role: .destructive) { model.askAndControl(profile, .stop) }
        } message: {
            Text("The site is offline until you start it again." + " It may also start when the server restarts.")
        }
    }

    private var state: some View {
        let shown = SiteState(profile, status, checking: model.checking.contains(profile.id), running: false)
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
            row("State") {
                Circle().fill(shown.color).frame(width: 8, height: 8)
                Text(shown.text)
                if model.checking.contains(profile.id) { ProgressView().controlSize(.mini) }
            }
            if !profile.isExternal || !(status?.image ?? "").isEmpty { row("Image") { Text(profile.isExternal ? status?.image ?? "" : profile.imageReference).textSelection(.enabled)
                UpdateBadge(update: model.updates[profile.id])
                if model.updates[profile.id] == .current { Text("newest version").foregroundStyle(.secondary) }
            } }
            if let started = status?.started, !started.isEmpty { row("Started") { Text(started + " (server time)") } }
            if profile.isHealthOnly {
                row("Health check") { Text(profile.healthURL).textSelection(.enabled) }
                row("Answer") { Text(status.map { $0.httpCode == 0 ? "None" : "HTTP \($0.httpCode)" } ?? "") }
                row("Server") { Text(profile.sshHost).textSelection(.enabled) }
            } else {
                row("Port") { Text(profile.hostPort == 0 ? "chosen at the first deployment" : "127.0.0.1:" + String(profile.hostPort)) }
                row("HTTPS") {
                    if let until = status?.certificateUntil {
                        let days = Int(until.timeIntervalSinceNow / 86_400)
                        Text(days < 0 ? "The certificate has expired" : "Certificate valid for \(days) days").foregroundStyle(days < 10 ? Color.red : .primary)
                    } else { Text("No certificate for this domain").foregroundStyle(.secondary) }
                }
                row("DNS") {
                    let addresses = status?.addresses ?? []
                    Text(addresses.isEmpty ? "No address" : addresses.joined(separator: ", "))
                    if !addresses.isEmpty && addresses != [profile.ipv4] { Text("instead of \(profile.ipv4)").foregroundStyle(.orange) }
                }
                row("Updated by") {
                    if profile.onlyShown { Text("hand, not by this app")
                    } else if profile.isExternal {
                        Text(profile.updateCommand).textSelection(.enabled)
                        Text("on the server").foregroundStyle(.secondary)
                    } else { Text("this app") }
                }
            }
        }
    }

    private func row(_ name: String, @ViewBuilder _ content: () -> some View) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            HStack { content() }
        }
    }
}

struct RunView: View {
    @EnvironmentObject private var model: Model
    let profile: Profile
    let run: Run

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(run.title).bold()
                    Spacer()
                    if run.state == .running { Button("Stop After This Step") { model.stop(profile) }.controlSize(.small) }
                    Button("Show All Output") { model.sheet = .output(profile.id) }.controlSize(.small)
                }
                ForEach(Array(run.steps.enumerated()), id: \.offset) { index, name in
                    HStack {
                        if index < run.steps.count - 1 || run.state == .done { Image(systemName: "checkmark").foregroundStyle(.green)
                        } else if run.state == .failed { Image(systemName: "xmark").foregroundStyle(.red) } else { ProgressView().controlSize(.mini) }
                        Text(name)
                    }
                }
                if !run.message.isEmpty {
                    Text(run.message).foregroundStyle(run.state == .failed ? Color.red : .primary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if run.offersRollBack && model.statuses[profile.id]?.hasPrevious == true {
                    HStack {
                        Button("Back to the Previous Image") { model.rollBack(profile) }
                        Text("It may refuse data that the new version has changed.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }
}
