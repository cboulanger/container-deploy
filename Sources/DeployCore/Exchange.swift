import Foundation

/// A file with one or more profiles, for another Mac or another person. It never has values of secrets
public struct ProfileFile: Codable {
    static let formatName = "container-deploy-profiles"
    var format = formatName
    var version = 1
    var profiles: [Profile]

    public static func data(_ profiles: [Profile]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(ProfileFile(profiles: profiles))
    }

    /// Reads such a file, or a single profile as the app stores it
    public static func profiles(_ data: Data) throws -> [Profile] {
        struct Head: Decodable { var format: String?; var version: Int?; var domain: String? }
        guard let head = try? JSONDecoder().decode(Head.self, from: data) else { throw DeployError("This file has no profiles of Container Deploy.") }
        var found: [Profile]
        if head.format == formatName {
            guard head.version == 1 else { throw DeployError("This file was written by a newer version of Container Deploy.") }
            found = try JSONDecoder().decode(ProfileFile.self, from: data).profiles
        } else if head.format == nil && head.domain != nil {
            found = [try JSONDecoder().decode(Profile.self, from: data)]
        } else { throw DeployError("This file has no profiles of Container Deploy.") }
        if found.isEmpty { throw DeployError("There is no profile in this file.") }
        // Somebody may have written one by hand
        for p in found.indices { for v in found[p].variables.indices where found[p].variables[v].secret { found[p].variables[v].value = "" } }
        return found
    }
}

/// One profile of a file, and what its import would do
public struct ImportItem: Identifiable, Sendable {
    public let id = UUID()
    /// With the ID that it gets here
    public let profile: Profile
    /// The present profile of the same domain, which the import replaces
    public let replaces: Profile?
    public let problems: [String]
    public var isSame: Bool { replaces == profile }

    /// What the profile would run on the server when the user starts an update, a deployment or looks at the messages
    public var commands: [(name: String, text: String)] {
        [("Update", profile.updateCommand), ("Messages", profile.logCommand), ("Backup", profile.backupCommand), ("Podman", profile.extraOptions)]
            .filter { !$0.1.isEmpty }.map { (name: $0.0, text: $0.1) }
    }

    /// The domain decides what belongs together, because the app has one profile for each
    public static func items(_ imported: [Profile], present: [Profile]) -> [ImportItem] {
        var domains = Set<String>(), ids = Set(present.map(\.id))
        var earlier: [Profile] = []
        return imported.map { original in
            var p = original
            var problems = Check.problems(of: p)
            let old = present.first { $0.domain == p.domain }
            if let old { p.id = old.id } else if !ids.insert(p.id).inserted { p.id = UUID(); ids.insert(p.id) }
            if !domains.insert(p.domain).inserted { problems.append("The file has \(p.domain) more than once.") }
            if p.hostPort != 0, let other = (present + earlier).first(where: { $0.domain != p.domain && $0.sshHost == p.sshHost && $0.hostPort == p.hostPort }) {
                problems.append("\(other.domain) uses the port \(p.hostPort) on the same server.")
            }
            earlier.append(p)
            return ImportItem(profile: p, replaces: old, problems: problems)
        }
    }
}
