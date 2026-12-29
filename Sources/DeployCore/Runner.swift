import Foundation

public struct CommandResult: Sendable {
    public let status: Int32
    public let output: String
    public let errors: String
    public init(status: Int32, output: String, errors: String) { self.status = status; self.output = output; self.errors = errors }
    /// The last lines, which usually say what went wrong
    var reason: String {
        let text = (errors.isEmpty ? output : errors).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.split(separator: "\n").suffix(12).joined(separator: "\n")
    }
}

public typealias LineHandler = @Sendable (String) -> Void

/// Runs programs on this Mac. Tests replace it
public protocol CommandRunning: Sendable {
    func run(_ program: String, _ arguments: [String], input: String, onLine: LineHandler?) async throws -> CommandResult
}

/// Collects output in the background and hands on complete lines
private final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var all = Data(), rest = Data()
    private let onLine: LineHandler?
    init(_ onLine: LineHandler?) { self.onLine = onLine }

    func add(_ data: Data) {
        lock.lock()
        all.append(data)
        rest.append(data)
        var lines: [String] = []
        while let end = rest.firstIndex(of: 10) {
            lines.append(String(decoding: rest[rest.startIndex..<end], as: UTF8.self))
            rest = Data(rest[(end + 1)...])
        }
        lock.unlock()
        lines.forEach { onLine?($0) }
    }

    func finish() -> String {
        lock.lock(); defer { lock.unlock() }
        if !rest.isEmpty { onLine?(String(decoding: rest, as: UTF8.self)); rest = Data() }
        return String(decoding: all, as: UTF8.self)
    }
}

public struct ProcessRunner: CommandRunning {
    public init() { signal(SIGPIPE, SIG_IGN) }

    public func run(_ program: String, _ arguments: [String], input: String, onLine: LineHandler?) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                process.executableURL = URL(fileURLWithPath: program)
                process.arguments = arguments
                process.standardInput = stdin
                process.standardOutput = stdout
                process.standardError = stderr
                let out = Collector(onLine), err = Collector(onLine), group = DispatchGroup()
                do { try process.run() } catch {
                    continuation.resume(throwing: DeployError("\(program) can't be started: \(error.localizedDescription)"))
                    return
                }
                for (pipe, collector) in [(stdout, out), (stderr, err)] {
                    DispatchQueue.global().async(group: group) {
                        while true {
                            let data = pipe.fileHandleForReading.availableData
                            if data.isEmpty { break }
                            collector.add(data)
                        }
                    }
                }
                DispatchQueue.global().async(group: group) {
                    try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                    try? stdin.fileHandleForWriting.close()
                }
                group.wait()
                process.waitUntilExit()
                continuation.resume(returning: CommandResult(status: process.terminationStatus, output: out.finish(), errors: err.finish()))
            }
        }
    }
}

/// Runs scripts on a server, with the SSH configuration, keys and agent of the user
public struct Server: Sendable {
    let host: String
    let runner: CommandRunning
    let options: [String]
    let log: LineHandler

    private func ssh(_ command: String, input: String, quiet: Bool = false) async throws -> CommandResult {
        guard Check.isSSHHost(host) else { throw DeployError("The SSH host is not valid.") }
        let log = self.log
        let visible: LineHandler = { line in if !line.hasPrefix("fact ") { log(line) } }
        let show: LineHandler? = quiet ? nil : visible
        let fixed: [String] = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-T", "--"]
        let arguments: [String] = options + fixed + [host, command]
        let result = try await runner.run("/usr/bin/ssh", arguments, input: input, onLine: show)
        if result.status == 255 {
            throw DeployError("There is no SSH connection to \(host). \"ssh \(host)\" has to work in the Terminal without a password.\n\(result.reason)")
        }
        return result
    }

    /// Runs a script as the SSH user. It goes through the standard input, so nothing of it appears in a list of processes
    @discardableResult
    func run(_ script: String, quiet: Bool = false) async throws -> CommandResult {
        let result = try await ssh("sh -s", input: Scripts.preamble + script, quiet: quiet)
        if result.status != 0 { throw DeployError(result.reason.isEmpty ? "A command on the server failed." : result.reason) }
        return result
    }

    /// Runs a script with administrator rights
    @discardableResult
    func root(_ script: String, facts: ServerFacts, password: String) async throws -> CommandResult {
        if facts["uid"] == "0" { return try await run(script) }
        let place = try await run("file=$(mktemp)\nprintf %s \(Shell.quote(Shell.base64(Scripts.preamble + script))) | base64 -d >\"$file\"\necho \"fact path=$file\"\n", quiet: true)
        let path = ServerFacts(output: place.output)["path"]
        guard Check.isPath(path) else { throw DeployError("The server could not store the script.") }
        let outcome: Result<CommandResult, Error>
        do { outcome = .success(try await sudo("sh \(Shell.quote(path))", facts: facts, password: password)) } catch { outcome = .failure(error) }
        _ = try? await run("unlink \(Shell.quote(path))\n", quiet: true)
        let result = try outcome.get()
        if result.status != 0 { throw DeployError(result.reason.isEmpty ? "A command with administrator rights failed." : result.reason) }
        return result
    }

    private func sudo(_ command: String, facts: ServerFacts, password: String) async throws -> CommandResult {
        if facts.has("sudo_free") { return try await ssh("sudo -n \(command)", input: "") }
        // The password is the first line of the standard input. It is never part of a command
        return try await ssh("sudo -k -S -p '' \(command)", input: password + "\n")
    }

    func checkPassword(_ password: String, facts: ServerFacts) async throws {
        if facts["uid"] == "0" || facts.has("sudo_free") { return }
        guard !password.isEmpty, Check.isSingleLine(password) else { throw DeployError("Enter your password for sudo on \(host).") }
        if try await sudo("true 2>/dev/null", facts: facts, password: password).status != 0 {
            throw DeployError("sudo on \(host) does not accept this password, or you may not use sudo there.")
        }
    }
}
