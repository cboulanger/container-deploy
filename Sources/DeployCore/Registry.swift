import Foundation

/// Whether the registry has a newer image for the tag of a site
public enum ImageUpdate: Equatable, Sendable {
    /// Private images, images that were built on the server, or no connection
    case unknown
    case current
    /// With the time at which the new image was built, if the image says so
    case available(built: Date?)

    public var isAvailable: Bool { if case .available = self { return true } else { return false } }
}

/// Asks a registry about images, without an account and without downloading them
struct Registry {
    let runner: CommandRunning
    let options: [String]

    private static let kinds = [
        "application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json",
    ].joined(separator: ", ")

    private struct Manifest: Decodable {
        struct Entry: Decodable {
            struct Platform: Decodable { var architecture: String?; var os: String? }
            var digest: String
            var platform: Platform?
        }
        var manifests: [Entry]?
        var config: Entry?
    }

    /// The parts of a name such as ghcr.io/owner/name:tag. Nil for images that are only on the server
    static func parts(_ reference: String) -> (host: String, name: String, tag: String)? {
        guard let slash = reference.firstIndex(of: "/") else { return nil }
        var host = String(reference[..<slash]), name = String(reference[reference.index(after: slash)...]), tag = "latest"
        if let colon = name.lastIndex(of: ":") { tag = String(name[name.index(after: colon)...]); name = String(name[..<colon]) }
        guard host.contains("."), Check.isImage(host + "/" + name), Check.isTag(tag) else { return nil }
        if host == "docker.io" { host = "registry-1.docker.io"; if !name.contains("/") { name = "library/" + name } }
        return (host, name, tag)
    }

    static func isDigest(_ text: String) -> Bool { text.hasPrefix("sha256:") && text.count == 71 && Check.only(String(text.dropFirst(7)), Set("0123456789abcdef")) }

    private func get(_ url: String, token: String, head: Bool = false) async throws -> (code: Int, headers: [String: String], body: String) {
        // The headers go to the standard error. The token comes through the standard input, so it is in no list of processes
        let fixed = ["-sS", "-L", "--proto", "=https", "-m", "20", "--max-filesize", "4000000", "-D", "/dev/stderr", "-H", "Accept: \(Self.kinds)", "-K", "-"]
        let input = token.isEmpty ? "" : "header = \"Authorization: Bearer \(token)\"\n"
        let result = try await runner.run("/usr/bin/curl", fixed + options + (head ? ["-I", "-o", "/dev/null"] : []) + [url], input: input, onLine: nil)
        guard result.status == 0 else { throw DeployError(result.reason) }
        var code = 0, headers: [String: String] = [:]
        for line in result.errors.split(whereSeparator: \.isNewline) {
            // Each redirect has its own headers. Only the last ones count
            if line.hasPrefix("HTTP/") { code = Int(line.split(separator: " ").dropFirst().first ?? "") ?? 0; headers = [:]
            } else if let colon = line.firstIndex(of: ":") { headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        }
        return (code, headers, result.output)
    }

    /// A token for everybody, from the address that the registry names
    private func token(_ challenge: String) async throws -> String {
        var values: [String: String] = [:]
        for part in challenge.dropFirst("Bearer ".count).split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
            if pair.count == 2 { values[pair[0]] = pair[1] }
        }
        guard challenge.hasPrefix("Bearer "), let realm = values["realm"], realm.hasPrefix("https://"), var address = URLComponents(string: realm) else { throw DeployError("The registry wants an account.") }
        address.queryItems = ["service", "scope"].compactMap { name in values[name].map { URLQueryItem(name: name, value: $0) } }
        struct Answer: Decodable { var token: String?; var access_token: String? }
        let reply = try await get(address.string ?? "", token: "")
        let answer = try JSONDecoder().decode(Answer.self, from: Data(reply.body.utf8))
        guard let token = answer.token ?? answer.access_token, token.allSatisfy({ $0.isASCII && !$0.isWhitespace && $0 != "\"" && $0 != "\\" }) else { throw DeployError("The registry gave no token.") }
        return token
    }

    /// `digests`: those of the image that runs
    func update(_ reference: String, digests: Set<String>) async -> ImageUpdate {
        guard let (host, name, tag) = Self.parts(reference), !digests.isEmpty else { return .unknown }
        let base = "https://\(host)/v2/\(name)"
        do {
            // This request does not count for the limits of Docker Hub
            var pass = "", first = try await get("\(base)/manifests/\(tag)", token: "", head: true)
            if first.code == 401 {
                pass = try await token(first.headers["www-authenticate"] ?? "")
                first = try await get("\(base)/manifests/\(tag)", token: pass, head: true)
            }
            guard first.code == 200, let digest = first.headers["docker-content-digest"], Self.isDigest(digest) else { return .unknown }
            if digests.contains(digest) { return .current }
            // An image for several processors: Podman may know only the digest of its own part
            let reply = try await get("\(base)/manifests/\(digest)", token: pass)
            guard reply.code == 200 else { return .unknown }
            var manifest = try JSONDecoder().decode(Manifest.self, from: Data(reply.body.utf8))
            if let entries = manifest.manifests {
                if entries.contains(where: { digests.contains($0.digest) }) { return .current }
                guard let part = entries.first(where: { $0.platform?.os == "linux" && $0.platform?.architecture == "amd64" }) ?? entries.first(where: { $0.platform?.os == "linux" }),
                      Self.isDigest(part.digest), let inner = try? await get("\(base)/manifests/\(part.digest)", token: pass), inner.code == 200,
                      let decoded = try? JSONDecoder().decode(Manifest.self, from: Data(inner.body.utf8)) else { return .available(built: nil) }
                manifest = decoded
            }
            guard let config = manifest.config?.digest, Self.isDigest(config), let blob = try? await get("\(base)/blobs/\(config)", token: pass), blob.code == 200 else { return .available(built: nil) }
            return .available(built: Self.built(blob.body))
        } catch { return .unknown }
    }

    static func built(_ config: String) -> Date? {
        struct Config: Decodable { var created: String? }
        guard let created = (try? JSONDecoder().decode(Config.self, from: Data(config.utf8)))?.created,
              let date = ISO8601DateFormatter().date(from: String(created.prefix(19)) + "Z") else { return nil }
        // Some tools write 1970 or the year 1 so that builds can be repeated
        return date.timeIntervalSince1970 > 1_000_000_000 ? date : nil
    }
}
