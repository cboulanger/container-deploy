import Foundation

/// Profiles as JSON files, one for each
public struct ProfileStore: Sendable {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    /// Files that can't be read are reported, and never deleted
    public func load() -> (profiles: [Profile], problems: [String]) {
        var profiles: [Profile] = [], problems: [String] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            do { profiles.append(try JSONDecoder().decode(Profile.self, from: Data(contentsOf: url))) } catch { problems.append("\(url.lastPathComponent) can't be read: \(error.localizedDescription)") }
        }
        return (profiles.sorted { ($0.sshHost, $0.domain) < ($1.sshHost, $1.domain) }, problems)
    }

    public func save(_ profile: Profile) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(profile).write(to: file(profile.id), options: .atomic)
    }

    public func delete(_ profile: Profile) throws { try FileManager.default.removeItem(at: file(profile.id)) }
}
