import Foundation

public struct Settings: Sendable {
    public var python = "/usr/bin/python3"
    public var dnsScript = ""
    // Only for tests
    public var sshOptions: [String] = []
    public var certbotOptions: [String] = []
    public var curlOptions: [String] = []
    public var secondsBetweenLookups = 10
    public init() {}
}

public enum Event: Sendable {
    /// A new step begins. The one before is done
    case step(String)
    case line(String)
}

/// What a deployment will do. Nothing has been changed yet
public struct Plan: Sendable {
    /// The profile with the port and the proxy that were chosen
    public let profile: Profile
    public let facts: ServerFacts
    public let packages: [String]
    public let needsPassword: Bool
    public let text: String

    /// Secrets of the profile that the server does not have
    public var missingSecrets: [String] {
        let present = Set(facts["secrets"].split(separator: " ").map(String.init))
        return profile.variables.filter { $0.secret && !present.contains($0.name) }.map(\.name)
    }
}

public struct SiteStatus: Equatable, Sendable {
    /// "running", "exited" …, or empty if there is no container
    public var container = ""
    public var httpCode = 0
    public var hasPrevious = false
    public var image = ""
    public var started = ""
    /// Digests of the image that runs
    public var digests: Set<String> = []
    public var certificateUntil: Date?
    public var addresses: [String] = []
    public var error = ""
    /// State of the service of a site that the app has deployed: "active", "inactive", "failed" …, otherwise empty
    public var service = ""
    public init() {}

    /// What makes sense in this state
    public func actions(_ p: Profile) -> [ControlAction] {
        if p.isHealthOnly || !error.isEmpty { return [] }
        if !p.isExternal && service.isEmpty { return [] }
        if container.isEmpty && p.isExternal {
            // The app can't see the container, only whether it answers. If it doesn't, it may have ended or hang
            return p.controlCommand.isEmpty ? [] : answers ? [.stop, .restart] : [.start, .stop, .restart]
        }
        return container == "running" || service == "activating" ? [.stop, .restart] : [.start]
    }
    public var answers: Bool { (200..<400).contains(httpCode) }
}

/// Everything that the app does, without a window
public struct Deployer: Sendable {
    let settings: Settings
    let runner: CommandRunning
    let emit: @Sendable (Event) -> Void

    public init(settings: Settings, runner: CommandRunning = ProcessRunner(), emit: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.settings = settings
        self.runner = runner
        self.emit = emit
    }

    private func server(_ p: Profile) -> Server { Server(host: p.sshHost, runner: runner, options: settings.sshOptions, log: { [emit] in emit(.line($0)) }) }
    private var dns: DNS { DNS(runner: runner, python: settings.python, script: settings.dnsScript, log: { [emit] in emit(.line($0)) }) }

    /// Between two steps, a run can be stopped
    private func step(_ name: String) throws {
        if Task.isCancelled { throw DeployError("Stopped before the step \"\(name)\".") }
        emit(.step(name))
    }

    // MARK: Plan

    /// Looks at the server and at the DNS records, and changes nothing. `taken` are ports of other profiles on the same server
    public func plan(_ original: Profile, taken: Set<Int> = []) async throws -> Plan {
        try Check.validate(original)
        if original.isExternal { throw DeployError("This site has its own update command, so the app does not deploy it.") }
        var p = original
        try step("Look at the server")
        let facts = ServerFacts(output: try await server(p).run(Scripts.facts(domain: p.domain), quiet: true).output)
        guard facts.has("systemd") else { throw DeployError("The server does not use systemd, which this app needs.") }

        if p.proxy == .automatic { p.proxy = facts.has("caddy_active") && !facts.has("nginx_active") ? .caddy : .nginx }
        if p.proxy == .nginx {
            if facts.has("caddy_active") { throw DeployError("Caddy runs on this server and uses the ports 80 and 443. Choose Caddy in the profile.") }
            if !facts["conflict"].isEmpty {
                let file = facts["conflict"]
                guard p.replaceSite else { throw DeployError("\(p.domain) is already configured in \(file), which this app did not write. If the app may replace it, allow this in the profile.") }
                guard facts["conflicts"] == "1" && facts.has("conflict_alone") else { throw DeployError("\(p.domain) is configured in \(file) together with other sites, or in several files. Remove it there first.") }
            }
        }
        if p.proxy == .caddy && facts.has("nginx_active") { throw DeployError("nginx runs on this server and uses the ports 80 and 443. Choose nginx in the profile.") }
        if p.proxy != .none && !facts.has("nginx_active") && !facts.has("caddy_active") && !facts.ports.isDisjoint(with: [80, 443]) {
            throw DeployError("Another program than nginx or Caddy uses the ports 80 or 443 on this server.")
        }

        let present = Int(facts["port"])
        // The port of the site that is replaced, which belongs to this one from now on
        let former = p.proxy == .nginx ? Int(facts["conflict_port"]) : nil
        if let former, facts.listening.contains(former) {
            throw DeployError("The former installation of \(p.domain) still runs on port \(former). Stop it first, so that two programs never use the same data.")
        }
        if p.hostPort == 0 {
            p.hostPort = present ?? former ?? (8001...8999).first { !facts.ports.contains($0) && !taken.contains($0) } ?? 0
            if p.hostPort == 0 { throw DeployError("There is no free port between 8001 and 8999 on the server.") }
        } else if p.hostPort != present && p.hostPort != former && facts.ports.contains(p.hostPort) {
            throw DeployError("The port \(p.hostPort) is already used on the server.")
        }

        var packages: [String] = []
        if facts["podman"].isEmpty { packages += ["podman", "uidmap", "slirp4netns", "dbus-user-session"] }
        if !facts.has("curl") { packages.append("curl") }
        if p.proxy == .nginx {
            if facts["nginx"].isEmpty { packages.append("nginx") }
            if !facts.has("certbot") { packages.append("certbot") }
        }
        if p.proxy == .caddy && !facts.has("caddy") { packages.append("caddy") }
        if !packages.isEmpty && !facts.has("apt") { throw DeployError("Install these programs on the server first: \(packages.joined(separator: ", ")).") }

        var text: [String] = []
        if p.manageDNS {
            try step("Look at the DNS records")
            let records = try await dns.records(p.domain)
            let conflicts = DNS.conflicts(records, p)
            if !conflicts.isEmpty { throw DeployError(conflicts.joined(separator: "\n") + "\nCorrect this at IONOS first.") }
            let changes = DNS.changes(records, p)
            text.append("DNS\n" + (changes.isEmpty ? "  Nothing to change" : changes.map { "  \(p.domain)  \($0.type)  \($0.from.map { "\($0) → " } ?? "new: ")\($0.to)" }.joined(separator: "\n")))
        } else { text.append("DNS\n  Not managed by this app") }

        let needsRoot = p.proxy != .none || !packages.isEmpty || !facts.has("linger")
        var rootSteps: [String] = []
        if !packages.isEmpty { rootSteps.append("install \(packages.joined(separator: ", "))") }
        if !facts.has("linger") { rootSteps.append("let the services of \(facts["user"]) start without a login") }
        switch p.proxy {
        case .nginx:
            if !facts["conflict"].isEmpty { rootSteps.append("put the former site \(facts["conflict"]) aside, into /var/lib/container-deploy/nginx. Special settings in it are not taken over") }
            rootSteps += ["write /etc/nginx/sites-available/zz-\(p.domain).conf, test it, reload nginx", "get a certificate with certbot, if there is none"]
        case .caddy: rootSteps += ["write /etc/caddy/sites/\(p.domain).caddy, test it, reload Caddy"]
        default: break
        }
        text.append("With administrator rights\n" + (rootSteps.isEmpty ? "  Nothing" : rootSteps.map { "  " + $0 }.joined(separator: "\n")))
        text.append("Container\n  image \(p.imageReference)\n  port 127.0.0.1:\(p.hostPort)\n  files in ~/container-deploy/\(p.domain)")
        text.append("Service \(p.unitName).service\n\n" + (try Files.unit(p, home: facts["home"], facts: facts)))
        if p.restartIfHung { text.append("Service \(p.unitName)-watch.service, started every minute\n\n" + Files.watch(p).service) }
        if p.proxy == .nginx { text.append("nginx\n\n" + Files.nginx(p, facts)) }
        if p.proxy == .caddy && (p.requestsPerSecond > 0 || !p.signInPathList.isEmpty) { text.append("Note\n  Caddy can't limit the number of requests, so these limits of the profile have no effect") }
        if p.proxy == .caddy { text.append("Caddy\n\n" + Files.caddy(p)) }
        return Plan(profile: p, facts: facts, packages: packages, needsPassword: needsRoot && facts["uid"] != "0" && !facts.has("sudo_free"), text: text.joined(separator: "\n\n"))
    }

    // MARK: Deployment

    /// `secrets`: new values of secret variables. Those that are not named stay as they are on the server
    public func deploy(_ plan: Plan, password: String, secrets: [String: String]) async throws {
        let p = plan.profile, server = server(p)
        var facts = plan.facts
        let needsRoot = p.proxy != .none || !plan.packages.isEmpty || !facts.has("linger")
        for (name, value) in secrets where !Check.isSingleLine(value) { throw DeployError("The value of \(name) must be a single line.") }
        if needsRoot {
            try step("Check the password")
            try await server.checkPassword(password, facts: facts)
        }

        if p.manageDNS {
            try step("Set the DNS record")
            let records = try await dns.records(p.domain)
            guard DNS.conflicts(records, p).isEmpty else { throw DeployError("The DNS records have changed since the plan. Start again.") }
            for change in DNS.changes(records, p) { try await dns.set(p.domain, change.type, change.to) }
            try step("Wait for the DNS record")
            try await waitForDNS(p)
        }

        if !plan.packages.isEmpty || !facts.has("linger") {
            try step("Prepare the server")
            try await server.root(Scripts.prepare(packages: plan.packages, user: facts["user"]), facts: facts, password: password)
            // Versions of nginx are known only now
            facts = ServerFacts(output: try await server.run(Scripts.facts(domain: p.domain), quiet: true).output)
        }

        try step("Download the image")
        try await server.run(Scripts.waitForUserServices)
        let pulled = try await pull(p, server)

        try step("Write the files")
        let given = p.variables.filter(\.secret).compactMap { v in secrets[v.name].map { "\(v.name)=\($0)\n" } }.joined()
        let written = try await server.run(Scripts.files(
            domain: p.domain, unitName: p.unitName, unit: Files.unit(p, home: facts["home"], facts: facts), variables: Files.environment(p.variables),
            secretNames: p.variables.filter(\.secret).map(\.name), secrets: given,
            image: p.imageReference, volumes: p.volumes, watch: p.restartIfHung ? Files.watch(p) : nil))
        let changed = ServerFacts(output: written.output).has("changed")

        if pulled.has("same") && pulled.has("active") && !changed {
            emit(.line("The container is up to date and keeps running"))
        } else {
            if !pulled.has("same") { try await backup(p, server, active: pulled.has("active")) }
            try await start(p, server, image: p.imageReference)
        }

        switch p.proxy {
        case .nginx:
            try step("Set up nginx and the certificate")
            var rsa = facts; rsa.values["rsa"] = "1"
            try await server.root(Scripts.nginx(domain: p.domain, first: Files.nginxFirst(p, facts), ecdsa: Files.nginx(p, facts), rsa: Files.nginx(p, rsa),
                                                email: p.certificateEmail, certbotOptions: settings.certbotOptions, replaced: facts["conflict"]), facts: facts, password: password)
        case .caddy:
            try step("Set up Caddy")
            try await server.root(Scripts.caddy(domain: p.domain, site: Files.caddy(p)), facts: facts, password: password)
        default: break
        }
        if p.proxy != .none {
            try step("Check the site from outside")
            try await checkOutside(p)
        }
    }

    private func waitForDNS(_ p: Profile) async throws {
        for (type, wanted) in [("A", p.ipv4), ("AAAA", p.ipv6)] where !wanted.isEmpty {
            var last: [String] = []
            for attempt in 0..<30 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: UInt64(settings.secondsBetweenLookups) * 1_000_000_000) }
                if Task.isCancelled { throw DeployError("Stopped while waiting for the DNS record.") }
                last = await DNS.lookup(runner, p.domain, type)
                if last.map({ $0.lowercased() }) == [wanted.lowercased()] { emit(.line("\(p.domain) has the address \(wanted)")); break }
            }
            if last.map({ $0.lowercased() }) != [wanted.lowercased()] {
                throw DeployError("The name servers do not know the new address yet (answer: \(last.isEmpty ? "none" : last.joined(separator: ", "))). Try again in some minutes.")
            }
        }
    }

    private func pull(_ p: Profile, _ server: Server) async throws -> ServerFacts {
        ServerFacts(output: try await server.run(Scripts.pull(image: p.imageReference, current: p.currentImage, unit: p.unitName)).output)
    }

    private func backup(_ p: Profile, _ server: Server, active: Bool) async throws {
        guard !p.backupCommand.isEmpty else { return }
        guard active else { emit(.line("The container does not run, so there is no backup before this start")); return }
        try step("Save the data")
        try await server.run(Scripts.backup(domain: p.domain, container: p.unitName, command: p.backupCommand))
    }

    private func start(_ p: Profile, _ server: Server, image: String) async throws {
        try step("Start the container")
        try await server.run(Scripts.start(image: image, current: p.currentImage, previous: p.previousImage, unit: p.unitName))
        try await health(p, server)
    }

    private func health(_ p: Profile, _ server: Server) async throws {
        try step("Wait for the application")
        try await server.run(Scripts.health(domain: p.domain, port: p.hostPort, path: p.healthPath, timeout: p.healthTimeout, container: p.shownContainer))
    }

    // MARK: Update

    /// Returns false if the newest version was running already
    @discardableResult
    public func update(_ p: Profile, password: String = "") async throws -> Bool {
        try Check.validate(p)
        if p.onlyShown || p.isHealthOnly { throw DeployError("The app only shows this site. It is updated by hand.") }
        let server = server(p)
        if p.isExternal {
            try step("Run the update command on the server \(p.sshHost)")
            if p.updateNeedsPassword && (password.isEmpty || !Check.isSingleLine(password)) { throw DeployError("Enter your password for sudo on \(p.sshHost).") }
            try await server.run(Scripts.updateCommand(p.updateCommand, password: p.updateNeedsPassword ? password : nil))
            try await health(p, server)
            return true
        }
        guard p.hostPort != 0 else { throw DeployError("This site is not deployed yet.") }
        try step("Download the image")
        let pulled = try await pull(p, server)
        if pulled.has("same") && pulled.has("active") {
            emit(.line("This is the newest version already. The container keeps running"))
            return false
        }
        if !pulled.has("same") { try await backup(p, server, active: pulled.has("active")) }
        try await start(p, server, image: p.imageReference)
        return true
    }

    public func rollBack(_ p: Profile) async throws {
        try Check.validate(p)
        try await start(p, server(p), image: p.previousImage)
    }

    // MARK: Stop and start

    public func control(_ p: Profile, _ action: ControlAction, password: String = "") async throws {
        try Check.validate(p)
        if p.isHealthOnly { throw DeployError("The app only checks whether this service answers.") }
        let server = server(p)
        try step(["start": "Start the container", "stop": "Stop the container", "restart": "Restart the container"][action.rawValue]!)
        if p.isExternal && !p.controlCommand.isEmpty {
            if p.controlNeedsPassword && (password.isEmpty || !Check.isSingleLine(password)) { throw DeployError("Enter your password for sudo on \(p.sshHost).") }
            try await server.run(Scripts.updateCommand(p.controlCommand.replacingOccurrences(of: "ACTION", with: action.rawValue), password: p.controlNeedsPassword ? password : nil))
        } else {
            try await server.run(p.isExternal ? Scripts.control(container: p.shownContainer, port: p.hostPort, action) : Scripts.control(unit: p.unitName, action))
        }
        if action != .stop { try await health(p, server) }
    }

    // MARK: Removal

    /// Removes everything of the site from the server except its data and backups. Returns where they are
    public func remove(_ p: Profile, password: String, deleteDNS: Bool) async throws -> [String] {
        try Check.validate(p)
        if p.isExternal { throw DeployError("This site is not managed by the app.") }
        let server = server(p)
        try step("Look at the server")
        let facts = ServerFacts(output: try await server.run(Scripts.facts(domain: p.domain), quiet: true).output)
        // The unit goes last, so that a removal that has failed halfway can be repeated
        guard facts.has("installed") else { throw DeployError("This app has not deployed \(p.domain) on \(p.sshHost), so there is nothing to remove.") }
        // Before anything is changed, because it fails if the key is missing
        let records = deleteDNS ? try await dns.records(p.domain).filter { ($0.type == "A" && $0.content == p.ipv4) || ($0.type == "AAAA" && $0.content.lowercased() == p.ipv6.lowercased()) } : []
        let proxy = p.proxy == .automatic ? (facts.has("caddy_active") ? ProxyChoice.caddy : .nginx) : p.proxy
        if proxy != .none {
            try step("Check the password")
            try await server.checkPassword(password, facts: facts)
            try step("Remove the site and the certificate from \(proxy == .caddy ? "Caddy" : "nginx")")
            try await server.root(proxy == .caddy ? Scripts.removeCaddy(domain: p.domain) : Scripts.removeNginx(domain: p.domain), facts: facts, password: password)
        }
        if !records.isEmpty {
            try step("Delete the DNS record")
            for record in records { try await dns.delete(p.domain, record.type) }
        }
        try step("Remove the container, its service, settings and image")
        let removed = ServerFacts(output: try await server.run(Scripts.removeContainer(domain: p.domain, unit: p.unitName, image: p.imageReference)).output)
        return p.volumes.map(\.source) + (removed.has("backups") ? ["~/container-deploy/\(p.domain)/backups"] : [])
    }

    // MARK: Looking

    public func logs(_ p: Profile, lines: Int = 300) async throws -> String {
        try Check.validate(p)
        if p.isHealthOnly { throw DeployError("The app only checks whether this service answers.") }
        if p.isExternal && !p.logCommand.isEmpty { return try await server(p).run(Scripts.ownCommand(p.logCommand), quiet: true).output }
        return try await server(p).run(Scripts.logs(container: p.shownContainer, port: p.hostPort, lines: lines), quiet: true).output
    }

    /// The state of all sites on one server, with one connection
    public func status(_ profiles: [Profile]) async -> [UUID: SiteStatus] {
        let valid = profiles.filter { Check.problems(of: $0).isEmpty && ($0.hostPort != 0 || $0.isHealthOnly) }
        guard let first = valid.first else { return [:] }
        var found: [UUID: SiteStatus] = [:]
        do {
            let output = try await server(first).run(Scripts.status(valid.filter { !$0.isHealthOnly }.map { ($0.domain, $0.shownContainer, $0.hostPort, $0.healthPath) }) + Scripts.addresses(valid.filter(\.isHealthOnly).map { ($0.domain, $0.healthURL) }), quiet: true).output
            let facts = ServerFacts(output: output)
            for p in valid {
                let parts = facts[p.domain].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                var status = SiteStatus()
                if parts.count >= 3 { status.container = parts[0]; status.httpCode = Int(parts[1]) ?? 0; status.hasPrevious = parts[2] == "1" }
                if parts.count >= 5 { status.image = parts[3]; status.started = String(parts[4].prefix(16)) }
                if parts.count >= 6 { status.digests = Set(parts[5].split(separator: " ").compactMap { $0.split(separator: "@").last.map(String.init) }.filter(Registry.isDigest)) }
                if parts.count >= 7 { status.service = parts[6] }
                found[p.id] = status
            }
        } catch {
            for p in valid { var s = SiteStatus(); s.error = error.localizedDescription; found[p.id] = s }
        }
        await withTaskGroup(of: (UUID, [String], Date?).self) { group in
            for p in valid where !p.isHealthOnly { group.addTask { (p.id, await DNS.dig(runner, ["A", p.domain]), await certificate(p)) } }
            for await (id, addresses, until) in group { found[id]?.addresses = addresses; found[id]?.certificateUntil = until }
        }
        return found
    }

    /// Asks the registry whether an update would bring another image than the one that runs
    public func imageUpdate(_ p: Profile, _ status: SiteStatus) async -> ImageUpdate {
        await Registry(runner: runner, options: settings.curlOptions).update(p.isExternal ? status.image : p.imageReference, digests: status.digests)
    }

    private func certificate(_ p: Profile) async -> Date? {
        guard let shown = try? await runner.run("/usr/bin/openssl", ["s_client", "-connect", "\(p.ipv4):443", "-servername", p.domain], input: "", onLine: nil),
              let begin = shown.output.range(of: "-----BEGIN CERTIFICATE-----"), let end = shown.output.range(of: "-----END CERTIFICATE-----"),
              let dates = try? await runner.run("/usr/bin/openssl", ["x509", "-noout", "-text", "-enddate"], input: shown.output[begin.lowerBound..<end.upperBound] + "\n", onLine: nil),
              // Not the certificate of another site on the server. The openssl of macOS has no -checkhost
              Self.names(dates.output).contains(where: { $0 == p.domain || $0 == "*." + p.domain.split(separator: ".").dropFirst().joined(separator: ".") }),
              let line = dates.output.split(separator: "\n").first(where: { $0.hasPrefix("notAfter=") }) else { return nil }
        return Self.date(String(line.dropFirst(9)))
    }

    /// The domains in the text form of a certificate
    static func names(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).filter { $0.hasPrefix("DNS:") }.map { $0.dropFirst(4).lowercased() }
    }

    static func date(_ text: String) -> Date? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "GMT")
        format.dateFormat = "MMM d HH:mm:ss yyyy 'GMT'"
        return format.date(from: text.split(separator: " ").joined(separator: " "))
    }

    /// Checks redirect, certificate, header and TLS versions from this Mac, without its memory of DNS answers
    func checkOutside(_ p: Profile) async throws {
        func curl(_ arguments: [String]) async throws -> CommandResult {
            let fixed: [String] = ["-sS", "-m", "20", "-o", "/dev/null", "-D", "-", "--resolve", "\(p.domain):80:\(p.ipv4)", "--resolve", "\(p.domain):443:\(p.ipv4)"]
            return try await runner.run("/usr/bin/curl", fixed + settings.curlOptions + arguments, input: "", onLine: nil)
        }
        func value(_ name: String, _ text: String) -> String? {
            text.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        let url = "https://\(p.domain)\(p.healthPath)"
        var secure = CommandResult(status: -1, output: "", errors: "")
        // Caddy needs some seconds for a new certificate
        for attempt in 0..<20 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            secure = try await curl([url])
            if secure.status == 0 || p.proxy == .nginx { break }
        }
        guard secure.status == 0 else { throw DeployError("\(url) can't be reached with HTTPS.\n\(secure.reason)") }
        let code = Int(secure.output.split(separator: " ").dropFirst().first ?? "") ?? 0
        guard (200..<400).contains(code) else { throw DeployError("\(url) answers with the error \(code).") }
        emit(.line("HTTPS works, the certificate is valid"))
        if p.hstsSeconds > 0 {
            guard value("strict-transport-security", secure.output) == "max-age=\(p.hstsSeconds)" else { throw DeployError("The header Strict-Transport-Security is missing.") }
            emit(.line("Browsers are told to use only HTTPS"))
        }
        let plain = try await curl(["http://\(p.domain)/x"])
        guard plain.status == 0, value("location", plain.output) == "https://\(p.domain)/x" else { throw DeployError("HTTP is not redirected to HTTPS.") }
        emit(.line("HTTP is redirected to HTTPS"))
        if p.tls13Only {
            let old = try await curl(["--tls-max", "1.2", url])
            emit(.line(old.status == 0 ? "Note: the server still accepts TLS 1.2, because another site on it allows this. nginx separates them from version 1.29.2 on" : "Only TLS 1.3 is accepted"))
        }
    }
}
