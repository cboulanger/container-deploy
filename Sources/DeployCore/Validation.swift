import Foundation

public struct DeployError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    /// A saved password that sudo refuses must not be used again
    public static func isWrongPassword(_ message: String) -> Bool { message.contains("does not accept this password") }
}

/// Checks of everything that ends up in a shell, a configuration file or the arguments of a program
public enum Check {
    static let lower = Set("abcdefghijklmnopqrstuvwxyz")
    static let digits = Set("0123456789")
    static let alphanumeric = lower.union("ABCDEFGHIJKLMNOPQRSTUVWXYZ").union(digits)

    static func only(_ text: String, _ allowed: Set<Character>) -> Bool { !text.isEmpty && text.allSatisfy(allowed.contains) }

    public static func isDomain(_ text: String) -> Bool {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        return text.count <= 200 && labels.count >= 2 && labels.allSatisfy {
            $0.count <= 63 && only($0, lower.union(digits).union("-")) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
        } && !labels.last!.allSatisfy(digits.contains)
    }

    public static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 4 && parts.allSatisfy { only($0, digits) && $0.count <= 3 && Int($0)! <= 255 && ($0 == "0" || !$0.hasPrefix("0")) }
    }

    public static func isIPv6(_ text: String) -> Bool {
        guard only(text, Set("0123456789abcdefABCDEF:")), text.contains(":") else { return false }
        var address = in6_addr()
        return inet_pton(AF_INET6, text, &address) == 1
    }

    /// A name from ~/.ssh/config or user@address. It must not look like an option of ssh
    public static func isSSHHost(_ text: String) -> Bool {
        only(text, alphanumeric.union("._-@")) && !text.hasPrefix("-") && !text.contains("@-") && text.filter { $0 == "@" }.count <= 1
    }

    public static func isImage(_ text: String) -> Bool {
        only(text, lower.union(digits).union("._-/:")) && alphanumeric.contains(text.first!) && alphanumeric.contains(text.last!) && !text.contains("//")
            // A colon is allowed only for the port of a registry
            && !(text.split(separator: "/").last ?? "").contains(":")
    }

    public static func isTag(_ text: String) -> Bool {
        only(text, alphanumeric.union("._-")) && text.count <= 128 && !text.hasPrefix(".") && !text.hasPrefix("-")
    }

    static func isPath(_ text: String) -> Bool {
        text.hasPrefix("/") && only(text, alphanumeric.union("._-/+@ ")) && !text.split(separator: "/").contains("..")
    }

    static func isVolumeName(_ text: String) -> Bool {
        only(text, alphanumeric.union("._-")) && alphanumeric.contains(text.first!)
    }

    static func isVariableName(_ text: String) -> Bool {
        only(text, alphanumeric.union("_")) && !digits.contains(text.first!)
    }

    static func isSingleLine(_ text: String) -> Bool { !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }

    /// Host and port of the address of a health check, or nil if it is not valid
    static func healthAddress(_ text: String) -> (host: String, port: Int)? {
        guard only(text, alphanumeric.union("._-/+~%?=&,:")), let url = URLComponents(string: text), ["http", "https"].contains(url.scheme ?? ""),
              let host = url.host, isVolumeName(host), url.user == nil, (1...65535).contains(url.port ?? 80) else { return nil }
        return (host, url.port ?? (url.scheme == "https" ? 443 : 80))
    }

    /// Everything that is wrong with a profile, in words for the user
    public static func problems(of p: Profile) -> [String] {
        var found: [String] = []
        func require(_ valid: Bool, _ message: String) { if !valid { found.append(message) } }

        if p.isHealthOnly {
            require(isVolumeName(p.domain), "The name may contain only letters, digits, dots, hyphens and underscores.")
            require(isSSHHost(p.sshHost), "The SSH host must be a name from ~/.ssh/config, or user@address.")
            require(healthAddress(p.healthURL) != nil, "The address of the health check must have the form http://name:8000/health.")
            return found
        }
        require(isDomain(p.domain), "The domain must be a full name in lower case, such as app.example.org.")
        require(isIPv4(p.ipv4), "The IP address must have the form 203.0.113.10.")
        require(p.ipv6.isEmpty || isIPv6(p.ipv6), "The IPv6 address is not valid.")
        require(isSSHHost(p.sshHost), "The SSH host must be a name from ~/.ssh/config, or user@address.")
        require((0...65535).contains(p.hostPort) && (p.hostPort == 0 || p.hostPort >= 1024), "The port on the server must be between 1024 and 65535, or 0 for the next free one.")
        require(p.healthPath.hasPrefix("/") && only(p.healthPath, alphanumeric.union("._-/+~%?=&,:")), "The path of the health check must begin with / and be an ordinary path.")
        require((5...1800).contains(p.healthTimeout), "The time for the health check must be between 5 and 1800 seconds.")
        if p.isExternal {
            require(isSingleLine(p.updateCommand), "The update command must be a single line.")
            require(p.controlCommand.isEmpty || (isSingleLine(p.controlCommand) && p.controlCommand.contains("ACTION")), "The command to stop and start must be a single line with the word ACTION.")
            require(isSingleLine(p.logCommand), "The command for messages must be a single line.")
            require(p.containerName.isEmpty || isVolumeName(p.containerName), "The name of the container is not valid.")
            require(p.hostPort != 0, "Enter the port on the server, so that the app finds the container.")
            return found
        }
        require(isImage(p.image), "The image must be a name without a tag, such as ghcr.io/owner/name.")
        require(!isImage(p.image) || p.image.split(separator: "/").first.map { $0.contains(".") || $0.contains(":") || $0 == "localhost" } ?? false && p.image.contains("/"),
                "The image must begin with its registry, such as ghcr.io/owner/name or docker.io/library/name.")
        require(isTag(p.tag), "The tag is not valid.")
        require((1...65535).contains(p.containerPort), "The port in the container must be between 1 and 65535.")
        for v in p.volumes {
            require(v.source.hasPrefix("/") ? isPath(v.source) && v.source != "/" : isVolumeName(v.source), "\"\(v.source)\" is neither a path on the server nor a name for a volume.")
            require(isPath(v.target) && v.target != "/", "\"\(v.target)\" is not a path in the container.")
        }
        require(Set(p.volumes.map(\.target)).count == p.volumes.count, "Two volumes have the same path in the container.")
        for v in p.variables {
            require(isVariableName(v.name), "\"\(v.name)\" is not a name for an environment variable.")
            require(isSingleLine(v.value), "The value of \(v.name) must be a single line.")
        }
        require(Set(p.variables.map(\.name)).count == p.variables.count, "Two environment variables have the same name.")
        require(isSingleLine(p.backupCommand), "The backup command must be a single line.")
        require(p.memory.isEmpty || (only(p.memory, digits.union("bkmg")) && digits.contains(p.memory.first!) && p.memory.dropLast().allSatisfy(digits.contains)), "The memory limit must have the form 512m or 2g.")
        require(p.cpus.isEmpty || (only(p.cpus, digits.union(".")) && (Double(p.cpus) ?? 0) > 0), "The number of processors must be a number such as 1.5.")
        require(p.maxProcesses >= 0, "The number of processes can't be negative.")
        require((1...100_000).contains(p.maxUploadMB), "The largest upload must be between 1 and 100000 MB.")
        require((1...86_400).contains(p.readTimeout), "The longest answer must be between 1 and 86400 seconds.")
        require((0...94_608_000).contains(p.hstsSeconds), "HSTS must be between 0 seconds and three years.")
        require(isSingleLine(p.contentSecurityPolicy) && !p.contentSecurityPolicy.contains { "\"\\${}`".contains($0) }, "The Content-Security-Policy must be a single line without the characters \" \\ $ { } `.")
        require(isSingleLine(p.permissionsPolicy) && !p.permissionsPolicy.contains { "\"\\${}`".contains($0) }, "The Permissions-Policy must be a single line without the characters \" \\ $ { } `.")
        require((0...10_000).contains(p.requestsPerSecond), "The requests per second must be between 0 and 10000.")
        require(p.signInPathList.allSatisfy { $0.hasPrefix("/") && only($0, alphanumeric.union("._-/")) && $0 != "/" }, "The paths for signing in must begin with / and be separated by spaces.")
        require(Set(p.signInPathList).count == p.signInPathList.count, "A path for signing in appears twice.")
        require(p.certificateEmail.isEmpty || (only(p.certificateEmail, alphanumeric.union("._%+-@")) && p.certificateEmail.contains("@") && !p.certificateEmail.hasPrefix("-")), "The email address for Let's Encrypt is not valid.")
        if isSingleLine(p.extraOptions) {
            do {
                for word in try Shell.split(p.extraOptions) where ["--name", "--publish", "-p", "--rm", "--detach", "-d", "--env-file", "--cidfile", "--replace", "--sdnotify"].contains(String(word.split(separator: "=").first ?? "")) {
                    found.append("The app sets \(word) itself. Remove it from the options for Podman.")
                }
            } catch { found.append("The options for Podman contain a quotation mark that is not closed.") }
        } else { found.append("The options for Podman must be a single line.") }
        return found
    }

    public static func validate(_ profile: Profile) throws {
        let found = problems(of: profile)
        if !found.isEmpty { throw DeployError(found.joined(separator: "\n")) }
    }
}
