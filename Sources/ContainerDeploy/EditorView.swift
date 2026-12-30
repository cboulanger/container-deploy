import DeployCore
import SwiftUI

struct EditorView: View {
    @EnvironmentObject private var model: Model
    @Environment(\.dismiss) private var dismiss
    @State var profile: Profile
    let isNew: Bool
    private enum Management { case app, command, hand, health }
    @State private var management: Management
    private var external: Bool { management != .app }
    @State private var problems: [String] = []

    init(profile: Profile, isNew: Bool) {
        _profile = State(initialValue: profile)
        _management = State(initialValue: profile.isHealthOnly ? .health : profile.onlyShown ? .hand : profile.isExternal ? .command : .app)
        self.isNew = isNew
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                site
                if management == .health { healthOnly } else if external { ownCommand } else {
                    container
                    volumes
                    variables
                    updates
                    proxy
                    limits
                }
            }
            .formStyle(.grouped)
            Divider()
            if !problems.isEmpty {
                ScrollView {
                    Text(problems.joined(separator: "\n")).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 90).padding([.horizontal, .top])
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 640, height: 540)
        .navigationTitle(isNew ? "New Profile" : "Edit Profile")
    }

    private func save() {
        var edited = profile
        edited.onlyShown = management == .hand
        if management != .command { edited.updateCommand = "" }
        if !external || management == .health { edited.updateNeedsPassword = false; edited.controlCommand = "" }
        if !external || management == .health { edited.containerName = "" }
        if management == .health { edited.hostPort = 0; edited.logCommand = "" } else { edited.healthURL = "" }
        for path in [\Profile.domain, \.ipv4, \.ipv6, \.sshHost, \.image, \.tag, \.healthPath, \.memory, \.cpus, \.certificateEmail, \.updateCommand, \.logCommand, \.containerName, \.healthURL, \.controlCommand, \.signInPaths, \.permissionsPolicy] {
            edited[keyPath: path] = edited[keyPath: path].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        problems = Check.problems(of: edited)
        if management == .command && !edited.isExternal { problems.append("Enter the update command.") }
        if management == .health && !edited.isHealthOnly { problems = ["Enter the address of the health check."] }
        guard problems.isEmpty else { return }
        if let problem = model.save(edited) { problems = [problem] } else { dismiss() }
    }

    private func number(_ title: String, _ value: Binding<Int>) -> some View {
        TextField(title, value: value, format: .number.grouping(.never))
    }

    private var site: some View {
        Section("Site") {
            if management == .health { TextField("Name", text: $profile.domain, prompt: Text("app-database")) } else {
                TextField("Domain", text: $profile.domain, prompt: Text("app.example.org"))
                TextField("IP address", text: $profile.ipv4, prompt: Text("203.0.113.10"))
                TextField("IPv6 address", text: $profile.ipv6, prompt: Text("optional"))
            }
            TextField("SSH host", text: $profile.sshHost, prompt: Text("name from ~/.ssh/config, or user@address"))
            Picker("Container", selection: $management) {
                Text("Managed by this app").tag(Management.app)
                Text("Has its own update command").tag(Management.command)
                Text("Only shown, updated by hand").tag(Management.hand)
                Text("Only its health check").tag(Management.health)
            }
            if !external { Toggle("Set the DNS record at IONOS", isOn: $profile.manageDNS) }
        }
    }

    private var ownCommand: some View {
        Section {
            if management == .command {
                TextField("Update command on the server", text: $profile.updateCommand, prompt: Text("~/app.example.org/manage.sh update"))
            }
            TextField("Command to stop and start", text: $profile.controlCommand, prompt: Text("optional, such as sudo systemctl ACTION NAME"))
            Toggle("sudo asks for the password", isOn: $profile.updateNeedsPassword)
            TextField("Name of the container", text: $profile.containerName, prompt: Text("optional, otherwise the one that has the port"))
            TextField("Command for messages on the server", text: $profile.logCommand, prompt: Text("optional, such as journalctl -u NAME -n 300"))
            number("Port on the server", $profile.hostPort)
            health
        } footer: { Text((management == .command ? "The app runs this command on the server and shows the state." : "The app shows the state and the messages.") + " It never touches the web server or the DNS record. In the command to stop and start, ACTION stands for stop, start or restart. You need it only for containers of root and services without a container.").foregroundStyle(.secondary) }
    }

    private var healthOnly: some View {
        Section {
            TextField("Address", text: $profile.healthURL, prompt: Text("http://database:6333/healthz"))
        } footer: { Text("The server asks this address. The host can be the name of a container in a network of Podman, localhost, or any other host.").foregroundStyle(.secondary) }
    }

    @ViewBuilder private var health: some View {
        TextField("Health check", text: $profile.healthPath, prompt: Text("/"))
        number("Seconds to wait for it", $profile.healthTimeout)
    }

    private var container: some View {
        Section("Image") {
            TextField("Image", text: $profile.image, prompt: Text("ghcr.io/owner/name or docker.io/owner/name"))
            TextField("Tag", text: $profile.tag)
            number("Port in the container", $profile.containerPort)
            number("Port on the server (0: next free one)", $profile.hostPort)
            health
        }
    }

    private var volumes: some View {
        Section("Volumes") {
            ForEach($profile.volumes) { $volume in
                HStack {
                    TextField("", text: $volume.source, prompt: Text("name, or path on the server")).labelsHidden()
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("", text: $volume.target, prompt: Text("/path/in/container")).labelsHidden()
                    Toggle("Read only", isOn: $volume.readOnly).toggleStyle(.checkbox)
                    Button { profile.volumes.removeAll { $0.id == volume.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
            }
            Button("Add Volume") { profile.volumes.append(Volume()) }
        }
    }

    private var variables: some View {
        Section {
            ForEach($profile.variables) { $variable in
                HStack {
                    TextField("", text: $variable.name, prompt: Text("NAME")).labelsHidden().frame(width: 170)
                    if variable.secret { SecureField("", text: $variable.value, prompt: Text(isNew ? "value" : "new value, or empty to keep it")).labelsHidden()
                    } else { TextField("", text: $variable.value, prompt: Text("value")).labelsHidden() }
                    Toggle("Secret", isOn: $variable.secret).toggleStyle(.checkbox)
                    Button { profile.variables.removeAll { $0.id == variable.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
            }
            Button("Add Variable") { profile.variables.append(Variable()) }
        } header: { Text("Environment variables") } footer: { Text("Secrets are stored only on the server.").foregroundStyle(.secondary) }
    }

    private var updates: some View {
        Section {
            TextField("Backup command", text: $profile.backupCommand, prompt: Text("optional, such as python -m bibliograph backup"))
        } header: { Text("Updates") } footer: {
            Text("Runs in the container before each update. What it writes to its standard output is saved on the server, the last seven are kept.").foregroundStyle(.secondary)
        }
    }

    private var proxy: some View {
        Section("Web server and HTTPS") {
            Picker("Web server", selection: $profile.proxy) {
                Text("The one that is running").tag(ProxyChoice.automatic)
                Text("nginx and certbot").tag(ProxyChoice.nginx)
                Text("Caddy").tag(ProxyChoice.caddy)
                Text("None, I do this myself").tag(ProxyChoice.none)
            }
            if profile.proxy != .none {
                number("Largest upload in MB", $profile.maxUploadMB)
                number("Longest answer in seconds", $profile.readTimeout)
                if profile.proxy != .caddy { Toggle("Replace an nginx site of this domain that the app did not write", isOn: $profile.replaceSite) }
                TextField("Email for Let's Encrypt", text: $profile.certificateEmail, prompt: Text("optional"))
                Toggle("Only TLS 1.3", isOn: $profile.tls13Only)
                number("HSTS in seconds", $profile.hstsSeconds)
                TextField("Content-Security-Policy", text: $profile.contentSecurityPolicy, prompt: Text("optional"))
                TextField("Permissions-Policy", text: $profile.permissionsPolicy, prompt: Text("optional, such as camera=(), microphone=()"))
                if profile.proxy != .caddy {
                    number("Requests per second and visitor (0: no limit)", $profile.requestsPerSecond)
                    TextField("Paths for signing in, 10 attempts a minute", text: $profile.signInPaths, prompt: Text("optional, such as /api/login"))
                }
            }
        }
    }

    private var limits: some View {
        Section("Container") {
            TextField("Memory", text: $profile.memory, prompt: Text("no limit, or such as 1g"))
            TextField("Processors", text: $profile.cpus, prompt: Text("no limit, or such as 1.5"))
            Toggle("Restart it if it does not answer any more", isOn: $profile.restartIfHung)
            number("Processes (0: default of Podman)", $profile.maxProcesses)
            Toggle("Strict: no capabilities, read-only file system", isOn: $profile.strictContainer)
            TextField("More options for Podman", text: $profile.extraOptions, prompt: Text("such as --add-host name:address"))
        }
    }
}
