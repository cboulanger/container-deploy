import Foundation

/// The API key of IONOS in the macOS keychain, in the entry that ionos-dns.py reads and `ionos-dns.py login` writes
public struct IonosKey: Sendable {
    static let service = "ionos-dns-api"
    let runner: CommandRunning
    let settings: Settings
    let user: String

    public init(settings: Settings, runner: CommandRunning = ProcessRunner(), user: String = NSUserName()) {
        self.settings = settings
        self.runner = runner
        self.user = user
    }

    private func security(_ arguments: [String], input: String = "") async throws -> CommandResult {
        try await runner.run("/usr/bin/security", arguments, input: input, onLine: nil)
    }

    /// Does not read the key
    public func isSaved() async -> Bool {
        (try? await security(["find-generic-password", "-s", Self.service, "-a", user]))?.status == 0
    }

    public static func isValid(_ key: String) -> Bool {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && !parts.contains("") && Check.only(key, Check.alphanumeric.union("._-+/="))
    }

    public func save(_ key: String) async throws {
        guard Self.isValid(key) else { throw DeployError("The API key must have the form prefix.secret, without spaces.") }
        guard Check.only(user, Check.alphanumeric.union("._-")) else { throw DeployError("The name of your account has characters that this app can't use here. Use \"ionos-dns.py login\" in the Terminal.") }
        // Through the standard input, so that the key is in no list of processes
        _ = try await security(["-i"], input: "add-generic-password -U -s \(Self.service) -a \"\(user)\" -w \"\(key)\"\n")
        guard await isSaved() else { throw DeployError("The keychain did not take the key.") }
    }

    public func remove() async throws {
        let result = try await security(["delete-generic-password", "-s", Self.service, "-a", user])
        if result.status != 0, await isSaved() { throw DeployError(result.reason) }
    }

    /// Asks IONOS with the saved key, and returns the domains
    public func domains() async throws -> [String] {
        try await DNS(runner: runner, python: settings.python, script: settings.dnsScript, log: { _ in }).zones()
    }
}
