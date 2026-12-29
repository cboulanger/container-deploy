import Foundation

/// What the server said about itself
public struct ServerFacts: Equatable, Sendable {
    public var values: [String: String] = [:]
    public init(_ values: [String: String] = [:]) { self.values = values }

    init(output: String) {
        for line in output.split(separator: "\n") where line.hasPrefix("fact ") {
            let pair = line.dropFirst(5).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
        }
    }

    subscript(_ key: String) -> String { values[key] ?? "" }
    func has(_ key: String) -> Bool { self[key] == "1" }
    var ports: Set<Int> { Set(self["ports"].split(separator: " ").compactMap { Int($0) }) }
    var listening: Set<Int> { Set(self["listening"].split(separator: " ").compactMap { Int($0) }) }
    var nginxVersion: [Int] { self["nginx"].split(separator: ".").compactMap { Int($0) } }
    func nginxAtLeast(_ version: [Int]) -> Bool { !nginxVersion.lexicographicallyPrecedes(version) }
}

/// The files that the app writes on the server
public enum Files {
    /// The app overwrites only files with this first line
    public static let marker = "# Written by Container Deploy. Changes will be overwritten"

    // MARK: systemd

    /// Quotes an argument for ExecStart, where % and $ have a meaning
    static func systemdQuote(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "$", with: "$$")
        return "\"\(escaped)\""
    }

    /// The user service that runs the container, in the form of "podman generate systemd --new", which Podman 3.4 knows too
    public static func unit(_ p: Profile, home: String, facts: ServerFacts = ServerFacts()) throws -> String {
        let directory = "\(home)/container-deploy/\(p.domain)"
        var options = [
            "--name", p.unitName,
            "--label", "container-deploy=\(p.domain)",
            "--publish", "127.0.0.1:\(p.hostPort):\(p.containerPort)",
            "--env-file", "\(directory)/variables.env",
            "--env-file", "\(directory)/secrets.env",
            "--security-opt", "no-new-privileges",
            // Keeps the messages of containers that have ended
            "--log-driver", "journald",
        ]
        for v in p.volumes {
            var mode = v.readOnly ? ["ro"] : []
            if facts.has("selinux") && v.source.hasPrefix("/") { mode.append("Z") }
            options += ["--volume", "\(v.source):\(v.target)" + (mode.isEmpty ? "" : ":" + mode.joined(separator: ","))]
        }
        if !p.memory.isEmpty { options += ["--memory", p.memory] }
        if !p.cpus.isEmpty { options += ["--cpus", p.cpus] }
        if p.maxProcesses > 0 { options += ["--pids-limit", String(p.maxProcesses)] }
        if p.strictContainer { options += ["--cap-drop", "all", "--read-only", "--tmpfs", "/tmp"] }
        options += try Shell.split(p.extraOptions)
        let podman = facts["podman_path"].isEmpty ? "/usr/bin/podman" : facts["podman_path"]
        return """
        \(marker)
        [Unit]
        Description=\(p.domain)
        Wants=network-online.target
        After=network-online.target
        RequiresMountsFor=%t/containers

        [Service]
        Environment=PODMAN_SYSTEMD_UNIT=%n
        Restart=always
        RestartSec=5
        TimeoutStartSec=120
        TimeoutStopSec=70
        ExecStartPre=/bin/rm -f %t/%n.ctr-id
        ExecStart=\(podman) run --cidfile=%t/%n.ctr-id --cgroups=no-conmon --rm --sdnotify=conmon --replace --detach --pull=never \\
            \(options.map(systemdQuote).joined(separator: " ")) \\
            \(systemdQuote(p.currentImage))
        ExecStop=\(podman) stop --ignore --cidfile=%t/%n.ctr-id
        ExecStopPost=\(podman) rm -f --ignore --cidfile=%t/%n.ctr-id
        Type=notify
        NotifyAccess=all

        [Install]
        WantedBy=default.target

        """
    }

    /// Looks every minute whether the container still answers. Podman restarts containers that hang only from version 4.3 on
    public static func watch(_ p: Profile) -> (service: String, timer: String) {
        let url = "http://127.0.0.1:\(p.hostPort)\(p.healthPath)"
        let script = """
        started=$(systemctl --user show -p ActiveEnterTimestampMonotonic --value \(p.unitName).service); \
        [ "$(systemctl --user is-active \(p.unitName).service)" = active ] || exit 0; \
        [ $(($(cut -d. -f1 /proc/uptime) - started / 1000000)) -gt \(p.healthTimeout + 60) ] || exit 0; \
        for i in 1 2 3; do curl -fs -m 10 -o /dev/null -H 'Host: \(p.domain)' -H 'X-Forwarded-Proto: https' '\(url)' && exit 0; sleep 10; done; \
        echo 'The application does not answer and is restarted'; exec systemctl --user restart \(p.unitName).service
        """
        return ("""
        \(marker)
        [Unit]
        Description=Restarts \(p.domain) if it does not answer

        [Service]
        Type=oneshot
        TimeoutStartSec=300
        ExecStart=/bin/sh -c \(systemdQuote(script))

        """, """
        \(marker)
        [Unit]
        Description=Checks \(p.domain) every minute

        [Timer]
        OnActiveSec=60
        OnUnitInactiveSec=60

        [Install]
        WantedBy=timers.target

        """)
    }

    // MARK: Proxy

    static func headers(_ p: Profile) -> [(String, String)] {
        var list: [(String, String)] = []
        if p.hstsSeconds > 0 { list.append(("Strict-Transport-Security", "max-age=\(p.hstsSeconds)")) }
        list += [("X-Content-Type-Options", "nosniff"), ("Referrer-Policy", "strict-origin-when-cross-origin"), ("X-Frame-Options", "SAMEORIGIN")]
        if !p.contentSecurityPolicy.isEmpty { list.append(("Content-Security-Policy", p.contentSecurityPolicy)) }
        if !p.permissionsPolicy.isEmpty { list.append(("Permissions-Policy", p.permissionsPolicy)) }
        return list
    }

    static func nginxRedirect(_ p: Profile, _ facts: ServerFacts) -> String {
        """
        server {
            listen 80;\(facts.has("ipv6") ? "\n    listen [::]:80;" : "")
            server_name \(p.domain);
            server_tokens off;
            location ^~ /.well-known/acme-challenge/ {
                root /var/www/container-deploy;
                default_type text/plain;
            }
            location / {
                return 301 https://\(p.domain)$request_uri;
            }
        }

        """
    }

    /// Without a certificate: only the redirect and the place where certbot answers Let's Encrypt
    public static func nginxFirst(_ p: Profile, _ facts: ServerFacts) -> String { marker + "\n" + nginxRedirect(p, facts) }

    public static func nginx(_ p: Profile, _ facts: ServerFacts) -> String {
        // From 1.25.1 on, HTTP/2 is a setting of the site. Before, it belongs to the port, so it is only
        // used if this does not change other sites
        let own = facts.nginxAtLeast([1, 25, 1])
        let onPort = !own && (facts.has("nginx_http2") || !facts.has("nginx_tls"))
        let listen = "443 ssl\(onPort ? " http2" : "")"
        // An existing certificate may still have an RSA key
        let kinds = facts.has("rsa") ? ["ECDSA", "RSA"] : ["ECDSA"]
        let ciphers = kinds.flatMap { k in ["AES128-GCM-SHA256", "AES256-GCM-SHA384", "CHACHA20-POLY1305"].map { "ECDHE-\(k)-\($0)" } }
        let hidden = (["X-Powered-By", "Strict-Transport-Security", "X-Content-Type-Options", "Referrer-Policy", "X-Frame-Options"]
            + (p.contentSecurityPolicy.isEmpty ? [] : ["Content-Security-Policy"]) + (p.permissionsPolicy.isEmpty ? [] : ["Permissions-Policy"])).map { "    proxy_hide_header \($0);\n" }.joined()
        let session = "cd_" + p.domain.map { $0 == "." || $0 == "-" ? "_" : String($0) }.joined()
        let paths = p.signInPathList
        var zones = "", limits = ""
        if !paths.isEmpty { zones += "limit_req_zone $binary_remote_addr zone=\(session)_signin:10m rate=10r/m;\n" }
        if p.requestsPerSecond > 0 {
            zones += "limit_req_zone $binary_remote_addr zone=\(session)_all:10m rate=\(p.requestsPerSecond)r/s;\nlimit_conn_zone $binary_remote_addr zone=\(session)_conn:10m;\n"
            limits += "    limit_conn \(session)_conn 100;\n    limit_conn_status 429;\n"
        }
        if !zones.isEmpty { limits += "    limit_req_status 429;\n\n" }
        let pass = """
                proxy_pass http://127.0.0.1:\(p.hostPort);
                proxy_http_version 1.1;
                proxy_set_header Host $host;
                proxy_set_header X-Real-IP $remote_addr;
                # Overwritten, so that clients can't invent an address
                proxy_set_header X-Forwarded-For $remote_addr;
                proxy_set_header X-Forwarded-Host $host;
                proxy_set_header X-Forwarded-Proto https;
                proxy_set_header Forwarded "";
                proxy_set_header Connection "";
                # Live events reach the browser at once
                proxy_buffering off;
                proxy_read_timeout \(p.readTimeout)s;
                proxy_send_timeout \(p.readTimeout)s;
            }
        """
        // Pages load many files at once, so four seconds' worth of requests may come together
        let all = p.requestsPerSecond > 0 ? "        limit_req zone=\(session)_all burst=\(p.requestsPerSecond * 4) nodelay;\n" : ""
        let places = (paths.map { "    location = \($0) {\n        limit_req zone=\(session)_signin burst=10 nodelay;\n\(pass)\n" } + ["    location / {\n\(all)\(pass)"]).joined(separator: "\n")
        return """
        \(marker)
        \(zones)\(nginxRedirect(p, facts))
        server {
            listen \(listen);\(facts.has("ipv6") ? "\n    listen [::]:\(listen);" : "")\(own ? "\n    http2 on;" : "")
            server_name \(p.domain);
            server_tokens off;

            ssl_certificate     /etc/letsencrypt/live/\(p.domain)/fullchain.pem;
            ssl_certificate_key /etc/letsencrypt/live/\(p.domain)/privkey.pem;
            # Before nginx 1.29.2, the versions of the first site on this port apply to all of them
            ssl_protocols \(p.tls13Only ? "" : "TLSv1.2 ")TLSv1.3;
            ssl_ciphers \(ciphers.joined(separator: ":"));
            ssl_prefer_server_ciphers off;
            \(facts.has("pqc") ? "ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1:secp384r1;\n    " : "")ssl_session_timeout 1d;
            ssl_session_cache shared:\(session):10m;
            ssl_session_tickets off;

        \(headers(p).map { "    add_header \($0.0) \"\($0.1)\" always;" }.joined(separator: "\n"))
            # The same headers of the application, which would appear twice
        \(hidden)
            client_max_body_size \(p.maxUploadMB)m;

        \(limits)\(places)
        }

        """
    }

    public static func caddy(_ p: Profile) -> String {
        """
        \(marker)
        \(p.domain) {
        \(p.tls13Only ? "\ttls {\n\t\tprotocols tls1.3\n\t}\n" : "")\tencode gzip
        \trequest_body {
        \t\tmax_size \(p.maxUploadMB)MB
        \t}
        \theader {
        \(headers(p).map { "\t\t\($0.0) \"\($0.1)\"" }.joined(separator: "\n"))
        \t\t-X-Powered-By
        \t\t-Server
        \t\t# After the application has answered, so that its own headers are replaced
        \t\tdefer
        \t}
        \treverse_proxy 127.0.0.1:\(p.hostPort) {
        \t\theader_up X-Real-IP {remote_host}
        \t\theader_up -Forwarded
        \t\ttransport http {
        \t\t\tresponse_header_timeout \(p.readTimeout)s
        \t\t}
        \t}
        }

        """
    }

    static func environment(_ variables: [Variable]) -> String {
        variables.filter { !$0.secret }.map { "\($0.name)=\($0.value)\n" }.joined()
    }
}
