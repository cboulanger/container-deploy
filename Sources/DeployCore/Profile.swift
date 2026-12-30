import Foundation

public enum ProxyChoice: String, Codable, CaseIterable, Sendable {
    /// The one that is running on the server, otherwise nginx
    case automatic
    case nginx
    case caddy
    /// The app leaves the web server alone
    case none
}

public struct Volume: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    /// Name of a volume, or a path on the server
    public var source = ""
    public var target = ""
    public var readOnly = false

    public init(source: String = "", target: String = "", readOnly: Bool = false) {
        self.source = source
        self.target = target
        self.readOnly = readOnly
    }

    enum CodingKeys: String, CodingKey { case source, target, readOnly }
}

public struct Variable: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name = ""
    /// Always empty in the profile if the variable is secret
    public var value = ""
    public var secret = false

    public init(name: String = "", value: String = "", secret: Bool = false) {
        self.name = name
        self.value = value
        self.secret = secret
    }

    enum CodingKeys: String, CodingKey { case name, value, secret }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        // The last line of defence: secrets are never written to the Mac's disk
        try container.encode(secret ? "" : value, forKey: .value)
        try container.encode(secret, forKey: .secret)
    }
}

/// What can be done with a container besides an update. The words are those of systemctl and podman
public enum ControlAction: String, Sendable, CaseIterable {
    case start, stop, restart
}

/// Describes one site
public struct Profile: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var domain = ""
    public var ipv4 = ""
    public var ipv6 = ""
    public var manageDNS = true
    public var sshHost = ""
    public var image = ""
    public var tag = "latest"
    public var containerPort = 8000
    /// 0: the app chooses the next free one
    public var hostPort = 0
    public var proxy = ProxyChoice.automatic
    public var volumes: [Volume] = []
    public var variables: [Variable] = []
    public var healthPath = "/"
    public var healthTimeout = 90
    public var backupCommand = ""
    public var memory = ""
    public var cpus = ""
    public var maxProcesses = 0
    public var maxUploadMB = 10
    public var readTimeout = 60
    public var extraOptions = ""
    /// Not empty: the site is managed by something else, and this command updates it
    public var updateCommand = ""
    public var strictContainer = false
    public var tls13Only = false
    public var hstsSeconds = 63_072_000
    public var contentSecurityPolicy = ""
    public var certificateEmail = ""
    /// For each address of a client. 0: no limit. Only nginx
    public var requestsPerSecond = 0
    /// Paths for signing in, separated by spaces, with 10 attempts per minute for each address. Only nginx
    public var signInPaths = ""
    public var permissionsPolicy = ""
    /// The update command calls sudo, which asks for the password
    public var updateNeedsPassword = false
    /// Shows the messages of a site with its own update command, for example with journalctl
    public var logCommand = ""
    /// An nginx site for the same domain that this app did not write may be put aside
    public var replaceSite = false
    /// Restarts the container if it runs but does not answer any more
    public var restartIfHung = false
    /// The site is managed by something else, and the app only shows its state and messages
    public var onlyShown = false
    /// Name of the container of a site that the app does not manage. Empty: the one that has the port
    public var containerName = ""
    /// Not empty: the app only asks this address, from the server, and does nothing else. The host can be the name of a container
    public var healthURL = ""
    /// Stops and starts a site that the app does not manage. The word ACTION stands for stop, start or restart
    public var controlCommand = ""

    public init() {}

    /// Missing fields get their defaults, so that profiles of older versions can be read
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) throws -> T {
            try c.decodeIfPresent(T.self, forKey: key) ?? fallback
        }
        id = try read(.id, id)
        domain = try read(.domain, domain)
        ipv4 = try read(.ipv4, ipv4)
        ipv6 = try read(.ipv6, ipv6)
        manageDNS = try read(.manageDNS, manageDNS)
        sshHost = try read(.sshHost, sshHost)
        image = try read(.image, image)
        tag = try read(.tag, tag)
        containerPort = try read(.containerPort, containerPort)
        hostPort = try read(.hostPort, hostPort)
        proxy = try read(.proxy, proxy)
        volumes = try read(.volumes, volumes)
        variables = try read(.variables, variables)
        healthPath = try read(.healthPath, healthPath)
        healthTimeout = try read(.healthTimeout, healthTimeout)
        backupCommand = try read(.backupCommand, backupCommand)
        memory = try read(.memory, memory)
        cpus = try read(.cpus, cpus)
        maxProcesses = try read(.maxProcesses, maxProcesses)
        maxUploadMB = try read(.maxUploadMB, maxUploadMB)
        readTimeout = try read(.readTimeout, readTimeout)
        extraOptions = try read(.extraOptions, extraOptions)
        updateCommand = try read(.updateCommand, updateCommand)
        strictContainer = try read(.strictContainer, strictContainer)
        tls13Only = try read(.tls13Only, tls13Only)
        hstsSeconds = try read(.hstsSeconds, hstsSeconds)
        contentSecurityPolicy = try read(.contentSecurityPolicy, contentSecurityPolicy)
        certificateEmail = try read(.certificateEmail, certificateEmail)
        requestsPerSecond = try read(.requestsPerSecond, requestsPerSecond)
        signInPaths = try read(.signInPaths, signInPaths)
        permissionsPolicy = try read(.permissionsPolicy, permissionsPolicy)
        updateNeedsPassword = try read(.updateNeedsPassword, updateNeedsPassword)
        logCommand = try read(.logCommand, logCommand)
        replaceSite = try read(.replaceSite, replaceSite)
        restartIfHung = try read(.restartIfHung, restartIfHung)
        onlyShown = try read(.onlyShown, onlyShown)
        containerName = try read(.containerName, containerName)
        healthURL = try read(.healthURL, healthURL)
        controlCommand = try read(.controlCommand, controlCommand)
    }

    /// The site has its own command for updates or none, so the app never touches its container, proxy or DNS record
    public var isExternal: Bool { onlyShown || isHealthOnly || !updateCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// A service without a site of its own, such as the database of another container
    public var isHealthOnly: Bool { !healthURL.isEmpty }

    /// Stopping and starting calls sudo, which asks for the password
    public var controlNeedsPassword: Bool { isExternal && updateNeedsPassword && controlCommand.contains("sudo") }

    /// The app has chosen a port, so it has deployed the site or tried to
    public var isOnServer: Bool { !isExternal && hostPort != 0 }

    var signInPathList: [String] { signInPaths.split(separator: " ").map(String.init) }

    public var imageReference: String { "\(image):\(tag)" }
    /// Name of the container and of its service on the server
    public var unitName: String { "container-deploy-\(domain)" }
    /// The container to look at. Empty: the one that has the port
    var shownContainer: String { isExternal ? containerName : unitName }
    /// The unit starts this local tag, so that nothing but the app changes the version
    public var currentImage: String { "localhost/container-deploy/\(domain):current" }
    public var previousImage: String { "localhost/container-deploy/\(domain):previous" }

    /// A copy without what must not be shared: domain, port, secrets and the places of the data
    public func duplicated() -> Profile {
        var copy = self
        copy.id = UUID()
        copy.domain = ""
        copy.hostPort = 0
        copy.variables = variables.map { Variable(name: $0.name, value: $0.secret ? "" : $0.value, secret: $0.secret) }
        copy.volumes = volumes.map { Volume(source: $0.source.isEmpty ? "" : $0.source + "-copy", target: $0.target, readOnly: $0.readOnly) }
        // The command belongs to the original site
        copy.updateCommand = ""
        copy.updateNeedsPassword = false
        copy.logCommand = ""
        copy.onlyShown = false
        copy.containerName = ""
        copy.healthURL = ""
        copy.controlCommand = ""
        copy.replaceSite = false
        return copy
    }
}
