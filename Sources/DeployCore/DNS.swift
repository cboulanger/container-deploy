import Foundation

/// DNS records at IONOS, through ionos-dns.py
public struct DNS: Sendable {
    struct Record: Decodable { let name: String; let type: String; let content: String; let disabled: Bool? }

    let runner: CommandRunning
    let python: String
    let script: String
    let log: LineHandler

    private func call(_ arguments: [String], show: Bool) async throws -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: python) else { throw DeployError("Python is missing at \(python). \"xcode-select --install\" installs it.") }
        let result = try await runner.run(python, ["-I", script] + arguments, input: "", onLine: show ? log : nil)
        if result.status != 0 && result.reason.contains("No API key found") {
            throw DeployError("The API key of IONOS is missing. Enter it in the settings of the app (⌘,), or switch off \"Set the DNS record at IONOS\" in the profile.")
        }
        if result.status != 0 { throw DeployError(result.reason) }
        return result
    }

    func zones() async throws -> [String] {
        try await call(["zones"], show: false).output.split(whereSeparator: \.isNewline).map(String.init)
    }

    func records(_ domain: String) async throws -> [Record] {
        let result = try await call(["list", domain, "--json"], show: false)
        return try JSONDecoder().decode([Record].self, from: Data(result.output.utf8)).filter { $0.disabled != true }
    }

    /// Finds what would keep visitors or Let's Encrypt from reaching the server
    static func conflicts(_ records: [Record], _ p: Profile) -> [String] {
        var found = records.filter { $0.type == "CNAME" }.map { "\(p.domain) is an alias (CNAME) of \($0.content)." }
        let v4 = records.filter { $0.type == "A" }, v6 = records.filter { $0.type == "AAAA" }
        if v4.count > 1 { found.append("\(p.domain) has several A records: \(v4.map(\.content).joined(separator: ", ")).") }
        if p.ipv6.isEmpty && !v6.isEmpty { found.append("\(p.domain) has an AAAA record for \(v6[0].content), but the profile has no IPv6 address.") }
        if v6.count > 1 { found.append("\(p.domain) has several AAAA records.") }
        return found
    }

    /// What would be changed, for the plan
    static func changes(_ records: [Record], _ p: Profile) -> [(type: String, from: String?, to: String)] {
        [("A", p.ipv4), ("AAAA", p.ipv6)].compactMap { type, wanted in
            let present = records.first { $0.type == type }?.content
            return wanted.isEmpty || present?.lowercased() == wanted.lowercased() ? nil : (type, present, wanted)
        }
    }

    func set(_ domain: String, _ type: String, _ content: String) async throws {
        _ = try await call(["set", domain, type, content, "--ttl", "3600", "--yes"], show: true)
    }

    func delete(_ domain: String, _ type: String) async throws { _ = try await call(["delete", domain, type, "--yes"], show: true) }

    // MARK: What the world sees

    static func dig(_ runner: CommandRunning, _ arguments: [String]) async -> [String] {
        let program = FileManager.default.isExecutableFile(atPath: "/usr/bin/dig") ? "/usr/bin/dig" : "/usr/local/bin/dig"
        guard let result = try? await runner.run(program, ["+short", "+time=4", "+tries=2"] + arguments, input: "", onLine: nil), result.status == 0 else { return [] }
        return result.output.split(separator: "\n").map(String.init).filter { !$0.hasPrefix(";") }
    }

    /// Asks the name servers of the domain itself, like Let's Encrypt. Others may remember former answers
    static func lookup(_ runner: CommandRunning, _ domain: String, _ type: String) async -> [String] {
        var labels = domain.split(separator: ".")
        while labels.count >= 2 {
            if let server = await dig(runner, ["NS", labels.joined(separator: ".")]).first(where: { $0.hasSuffix(".") }) {
                return await dig(runner, ["@" + server, type, domain])
            }
            labels.removeFirst()
        }
        return []
    }
}
