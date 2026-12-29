import XCTest
@testable import DeployCore

func sample() -> Profile {
    var p = Profile()
    p.domain = "demo.example.org"; p.ipv4 = "203.0.113.10"; p.sshHost = "cloud@203.0.113.10"
    p.image = "ghcr.io/owner/name"; p.hostPort = 8003
    return p
}

final class CheckTests: XCTestCase {
    func testAcceptsAnOrdinaryProfile() {
        var p = sample()
        p.volumes = [Volume(source: "data", target: "/data"), Volume(source: "/srv/my files", target: "/files", readOnly: true)]
        p.variables = [Variable(name: "A_1", value: "it's $HOME \"x\"")]
        p.memory = "512m"; p.cpus = "1.5"; p.ipv6 = "2001:db8::1"; p.extraOptions = "--add-host \"a b:1.2.3.4\""
        XCTAssertEqual(Check.problems(of: p), [])
    }

    func testRefusesWhatCouldBeACommandOrAnOption() {
        let changes: [(String, (inout Profile) -> Void)] = [
            ("domain", { $0.domain = "a.org; reboot" }), ("domain newline", { $0.domain = "a.org\nx" }), ("domain dash", { $0.domain = "-a.org" }), ("domain upper", { $0.domain = "A.org" }),
            ("ip", { $0.ipv4 = "1.2.3" }), ("ip big", { $0.ipv4 = "1.2.3.400" }), ("ipv6", { $0.ipv6 = "::zz" }),
            ("ssh option", { $0.sshHost = "-oProxyCommand=x" }), ("ssh option 2", { $0.sshHost = "a@-oProxyCommand" }), ("ssh space", { $0.sshHost = "a b" }),
            ("image", { $0.image = "ghcr.io/a/$(x)" }), ("image option", { $0.image = "-x.io/a" }), ("image tag", { $0.image = "ghcr.io/a/b:1" }), ("no registry", { $0.image = "owner/name" }),
            ("tag", { $0.tag = "a b" }), ("port", { $0.containerPort = 0 }), ("host port", { $0.hostPort = 80 }),
            ("volume", { $0.volumes = [Volume(source: "a:b", target: "/x")] }), ("volume up", { $0.volumes = [Volume(source: "/a/../etc", target: "/x")] }), ("root", { $0.volumes = [Volume(source: "/", target: "/x")] }),
            ("target", { $0.volumes = [Volume(source: "a", target: "x")] }), ("variable", { $0.variables = [Variable(name: "A=B")] }), ("value", { $0.variables = [Variable(name: "A", value: "x\nB=y")] }),
            ("path", { $0.healthPath = "/ x" }), ("memory", { $0.memory = "lots" }), ("csp", { $0.contentSecurityPolicy = "x\"; evil" }), ("mail", { $0.certificateEmail = "-m@x" }),
            ("policy", { $0.permissionsPolicy = "x\"; evil" }), ("sign in", { $0.signInPaths = "/a {" }), ("sign in twice", { $0.signInPaths = "/a /a" }), ("requests", { $0.requestsPerSecond = -1 }),
            ("options", { $0.extraOptions = "--name x" }), ("quotation", { $0.extraOptions = "'x" }),
        ]
        for (name, change) in changes { var p = sample(); change(&p); XCTAssertEqual(Check.problems(of: p).count, 1, "\(name): \(Check.problems(of: p))") }
    }

    func testOwnUpdateCommandNeedsNoImage() {
        var p = sample(); p.image = ""; p.updateCommand = "~/x/manage.sh update"
        XCTAssertEqual(Check.problems(of: p), [])
        p.hostPort = 0
        XCTAssertEqual(Check.problems(of: p).count, 1)
    }
}

final class ProfileTests: XCTestCase {
    func testSecretsAreNeverWritten() throws {
        var p = sample(); p.variables = [Variable(name: "TOKEN", value: "hidden-value", secret: true), Variable(name: "B", value: "seen")]
        let json = String(decoding: try JSONEncoder().encode(p), as: UTF8.self)
        XCTAssertFalse(json.contains("hidden-value")); XCTAssertTrue(json.contains("seen"))
    }

    func testReadsAProfileWithFewFields() throws {
        let p = try JSONDecoder().decode(Profile.self, from: Data(#"{"domain":"a.org","unknown":1}"#.utf8))
        XCTAssertEqual(p.domain, "a.org"); XCTAssertEqual(p.tag, "latest"); XCTAssertEqual(p.maxUploadMB, 10)
    }

    func testDuplicateSharesNothing() {
        var p = sample(); p.volumes = [Volume(source: "/srv/a", target: "/data")]; p.variables = [Variable(name: "T", value: "x", secret: true)]; p.updateCommand = "x"
        let copy = p.duplicated()
        XCTAssertNotEqual(copy.id, p.id); XCTAssertEqual(copy.domain, ""); XCTAssertEqual(copy.hostPort, 0); XCTAssertEqual(copy.variables[0].value, "")
        XCTAssertEqual(copy.volumes[0].source, "/srv/a-copy"); XCTAssertEqual(copy.image, p.image); XCTAssertEqual(copy.updateCommand, "")
    }

    func testStore() throws {
        let store = ProfileStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        XCTAssertEqual(store.load().profiles, [])
        try store.save(sample())
        try Data("broken".utf8).write(to: store.directory.appendingPathComponent("x.json"))
        XCTAssertEqual(store.load().profiles.map(\.domain), ["demo.example.org"]); XCTAssertEqual(store.load().problems.count, 1)
        try store.delete(store.load().profiles[0])
        XCTAssertEqual(store.load().profiles, [])
    }
}

final class FilesTests: XCTestCase {
    func testShell() throws {
        XCTAssertEqual(Shell.quote("it's $x"), "'it'\\''s $x'")
        XCTAssertEqual(try Shell.split("--a 'b c'  d\\ e \"f'g\" ''"), ["--a", "b c", "d e", "f'g", ""])
        XCTAssertThrowsError(try Shell.split("'a"))
        XCTAssertEqual(Files.systemdQuote("a%b$c\"d\\"), "\"a%%b$$c\\\"d\\\\\"")
    }

    func testUnit() throws {
        var p = sample(); p.volumes = [Volume(source: "/srv/a", target: "/data", readOnly: true)]; p.strictContainer = true; p.memory = "1g"
        let unit = try Files.unit(p, home: "/home/cloud", facts: ServerFacts(["selinux": "1"]))
        for text in ["\"127.0.0.1:8003:8000\"", "\"no-new-privileges\"", "\"/srv/a:/data:ro,Z\"", "\"--cap-drop\" \"all\"", "\"--memory\" \"1g\"", "\"localhost/container-deploy/demo.example.org:current\""] {
            XCTAssertTrue(unit.contains(text), "\(text) in \(unit)")
        }
        XCTAssertTrue(unit.hasPrefix(Files.marker))
    }

    func testNginxForDifferentVersions() {
        let p = sample()
        let old = Files.nginx(p, ServerFacts(["nginx": "1.18.0", "nginx_tls": "1"]))
        XCTAssertFalse(old.contains("http2"), "would change other sites"); XCTAssertFalse(old.contains("[::]"))
        XCTAssertTrue(Files.nginx(p, ServerFacts(["nginx": "1.18.0"])).contains("listen 443 ssl http2;"))
        XCTAssertTrue(Files.nginx(p, ServerFacts(["nginx": "1.18.0", "nginx_tls": "1", "nginx_http2": "1"])).contains("listen 443 ssl http2;"))
        let new = Files.nginx(p, ServerFacts(["nginx": "1.29.3", "ipv6": "1", "pqc": "1", "rsa": "1"]))
        for text in ["http2 on;", "listen [::]:443 ssl;", "X25519MLKEM768", "ECDHE-RSA-AES128", "listen [::]:80;"] { XCTAssertTrue(new.contains(text), text) }
        XCTAssertTrue(old.contains("ssl_protocols TLSv1.2 TLSv1.3;")); XCTAssertFalse(old.contains("ECDHE-RSA"))
        XCTAssertTrue(old.contains("X-Forwarded-For $remote_addr;")); XCTAssertTrue(old.contains("proxy_buffering off;"))
    }
}

extension FilesTests {
    func testNginxLimits() {
        var p = sample()
        XCTAssertFalse(Files.nginx(p, ServerFacts()).contains("limit_"))
        p.requestsPerSecond = 50; p.signInPaths = "/api/login  /api/token"; p.permissionsPolicy = "camera=()"
        let text = Files.nginx(p, ServerFacts())
        for part in ["zone=cd_demo_example_org_all:10m rate=50r/s;", "zone=cd_demo_example_org_all burst=200 nodelay;", "location = /api/login {", "location = /api/token {", "limit_conn cd_demo_example_org_conn 100;", "add_header Permissions-Policy \"camera=()\" always;", "proxy_hide_header Permissions-Policy;"] {
            XCTAssertTrue(text.contains(part), "\(part) in \(text)")
        }
    }
}

/// Answers instead of real programs
final class FakeRunner: CommandRunning, @unchecked Sendable {
    var calls: [(program: String, arguments: [String], input: String)] = []
    let answer: (String, [String], String) -> CommandResult
    private let lock = NSLock()
    init(_ answer: @escaping (String, [String], String) -> CommandResult) { self.answer = answer }
    func run(_ program: String, _ arguments: [String], input: String, onLine: LineHandler?) async throws -> CommandResult {
        lock.withLock { calls.append((program, arguments, input)) }
        return answer(program, arguments, input)
    }
}

final class DeployerTests: XCTestCase {
    static let facts = "fact uid=1000\nfact user=cloud\nfact home=/home/cloud\nfact podman=3.4.4\nfact nginx=1.18.0\nfact nginx_active=1\nfact certbot=1\nfact curl=1\nfact systemd=1\nfact linger=1\nfact ports=22 80 443 8001 8003\n"

    func plan(_ p: Profile, facts: String = facts, records: String = "[]", taken: Set<Int> = []) async throws -> Plan {
        var settings = Settings(); settings.python = "/bin/sh"
        let runner = FakeRunner { program, _, _ in CommandResult(status: 0, output: program == "/usr/bin/ssh" ? facts : records, errors: "") }
        return try await Deployer(settings: settings, runner: runner).plan(p, taken: taken)
    }

    func message(_ work: () async throws -> Void) async -> String { do { try await work(); return "" } catch { return error.localizedDescription } }

    func testPlanChoosesPortAndProxy() async throws {
        var p = sample(); p.hostPort = 0
        let made = try await plan(p, taken: [8002])
        XCTAssertEqual(made.profile.hostPort, 8004); XCTAssertEqual(made.profile.proxy, .nginx); XCTAssertTrue(made.needsPassword); XCTAssertEqual(made.packages, [])
        XCTAssertTrue(made.text.contains("new: 203.0.113.10"))
    }

    func testPlanRefusesConflicts() async {
        let p = sample()
        let inUse = await message { _ = try await plan(p) }
        XCTAssertTrue(inUse.contains("8003 is already used"))
        var q = p; q.hostPort = 0
        let foreign = await message { _ = try await plan(q, facts: Self.facts + "fact conflict=/etc/nginx/sites-enabled/x\n") }
        XCTAssertTrue(foreign.contains("did not write"))
        q.proxy = .caddy
        let caddy = await message { _ = try await plan(q) }
        XCTAssertTrue(caddy.contains("Choose nginx"))
        q.proxy = .nginx
        let alias = await message { _ = try await plan(q, records: #"[{"name":"demo.example.org","type":"CNAME","content":"x.org"}]"#) }
        XCTAssertTrue(alias.contains("alias"))
        let v6 = await message { _ = try await plan(q, records: #"[{"name":"demo.example.org","type":"AAAA","content":"::1"}]"#) }
        XCTAssertTrue(v6.contains("no IPv6"))
    }

    func testPasswordAndSecretsAreNeverArguments() async throws {
        var p = sample(); p.hostPort = 0; p.manageDNS = false; p.variables = [Variable(name: "TOKEN", secret: true)]
        let runner = FakeRunner { program, arguments, input in
            if program == "/usr/bin/curl" { return CommandResult(status: 0, output: "HTTP/1.1 200 OK\r\nStrict-Transport-Security: max-age=63072000\r\nLocation: https://demo.example.org/x\r\n", errors: "") }
            return CommandResult(status: 0, output: Self.facts + "fact path=/tmp/x\n", errors: "")
        }
        let deployer = Deployer(settings: Settings(), runner: runner)
        try await deployer.deploy(try await deployer.plan(p), password: "sudo-password", secrets: ["TOKEN": "secret-value"])
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains { $0.contains("sudo-password") || $0.contains("secret-value") } })
        XCTAssertTrue(runner.calls.contains { $0.arguments.last!.hasPrefix("sudo -k -S") && $0.input == "sudo-password\n" })
    }

    func testReplacesAFormerSiteOnlyIfAllowed() async throws {
        var p = sample(); p.manageDNS = false; p.hostPort = 0
        let former = Self.facts + "fact conflict=/etc/nginx/sites-enabled/x\nfact conflicts=1\nfact conflict_alone=1\nfact conflict_port=8001\n"
        let refused = await message { _ = try await plan(p, facts: former) }
        XCTAssertTrue(refused.contains("allow this in the profile"))
        p.replaceSite = true
        let made = try await plan(p, facts: former)
        XCTAssertEqual(made.profile.hostPort, 8001); XCTAssertTrue(made.text.contains("aside"))
        let running = await message { _ = try await plan(p, facts: former + "fact listening=22 8001\n") }
        XCTAssertTrue(running.contains("Stop it first"))
        let shared = await message { _ = try await plan(p, facts: former + "fact conflict_alone=0\n") }
        XCTAssertTrue(shared.contains("together with other sites"))
    }

    func testUpdateCommandWithPassword() async throws {
        var p = sample(); p.updateCommand = "sudo ./update.sh"; p.updateNeedsPassword = true
        let runner = FakeRunner { _, _, _ in CommandResult(status: 0, output: "", errors: "") }
        let deployer = Deployer(settings: Settings(), runner: runner)
        let missing = await message { try await deployer.update(p) }
        XCTAssertTrue(missing.contains("Enter your password"))
        XCTAssertEqual(runner.calls.count, 0)
        try await deployer.update(p, password: "sudo-password")
        XCTAssertTrue(runner.calls[0].input.contains("sudo-password"))
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains { $0.contains("sudo-password") } })
    }

    func testNamesOfACertificate() {
        XCTAssertEqual(Deployer.names("  X509v3 Subject Alternative Name: \n    DNS:a.org, DNS:*.B.org\n  Other: x"), ["a.org", "*.b.org"])
    }

    func testDates() { XCTAssertNotNil(Deployer.date("Mar  3 09:05:01 2027 GMT")) }
}
