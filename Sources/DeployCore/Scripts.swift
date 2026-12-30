import Foundation

/// Scripts for the server, for any POSIX shell. Values come only through Shell.assignments
enum Scripts {
    static let preamble = """
    set -eu
    umask 077
    export LC_ALL=C PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin:/snap/bin"
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    fail() { printf '%s\\n' "$1" >&2; exit 1; }

    """

    /// Looks at the server and changes nothing
    static func facts(domain: String) -> String {
        Shell.assignments([("domain", domain), ("marker", Files.marker)]) + #"""
        fact() { printf 'fact %s=%s\n' "$1" "$2"; }
        have() { command -v "$1" >/dev/null 2>&1; }
        flag() { name=$1; shift; if "$@" >/dev/null 2>&1; then fact "$name" 1; else fact "$name" 0; fi; }
        fact uid "$(id -u)"
        fact user "$(id -un)"
        fact home "$HOME"
        have podman && { fact podman "$(podman --version | sed 's/[^0-9]*//')"; fact podman_path "$(command -v podman)"; }
        have nginx && fact nginx "$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')"
        # Post-quantum key exchange needs OpenSSL 3.5
        have nginx && nginx -V 2>&1 | grep -Eq 'OpenSSL (3\.([5-9]|[1-9][0-9])|[4-9])' && fact pqc 1
        flag certbot have certbot
        flag curl have curl
        flag caddy have caddy
        flag apt have apt-get
        flag systemd have systemctl
        flag nginx_active systemctl is-active nginx
        flag caddy_active systemctl is-active caddy
        flag linger test -e "/var/lib/systemd/linger/$(id -un)"
        flag sudo_free sudo -n true
        flag ipv6 test -s /proc/net/if_inet6
        flag selinux selinuxenabled
        # Ports that are in use, and those of sites that are only stopped
        fact ports "$( { ss -ltnH 2>/dev/null | awk '{ n = split($4, a, ":"); print a[n] }'
            cat "$HOME"/.config/systemd/user/container-deploy-*.service 2>/dev/null | sed -n 's/.*"127\.0\.0\.1:\([0-9]*\):.*/\1/p'
            cat /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf 2>/dev/null | sed -n 's/.*proxy_pass *http:..[a-z0-9.]*:\([0-9]*\).*/\1/p'; } | sort -nu | tr '\n' ' ')"
        unit="$HOME/.config/systemd/user/container-deploy-$domain.service"
        if [ -e "$unit" ]; then
            fact installed 1
            fact port "$(sed -n 's/.*"127\.0\.0\.1:\([0-9]*\):.*/\1/p' "$unit" | head -n 1)"
        fi
        # Only the names, never the values
        fact secrets "$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$HOME/container-deploy/$domain/secrets.env" 2>/dev/null | tr '\n' ' ')"
        fact listening "$(ss -ltnH 2>/dev/null | awk '{ n = split($4, a, ":"); print a[n] }' | sort -nu | tr '\n' ' ')"
        conflicts=0
        for file in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
            [ -r "$file" ] && [ -f "$file" ] || continue
            # One directive in each line, without comments
            text=$(sed 's/#.*//' "$file" | tr ';{}' '\n\n\n')
            if printf '%s\n' "$text" | awk -v d="$domain" '$1 == "server_name" { for (i = 2; i <= NF; i++) if ($i == d) f = 1 } END { exit !f }'; then
                if ! head -n 1 "$file" | grep -qF "$marker"; then
                    conflicts=$((conflicts + 1))
                    fact conflict "$file"
                    fact conflict_port "$(printf '%s\n' "$text" | sed -n 's/^ *proxy_pass  *http:..[a-z0-9.]*:\([0-9]*\).*/\1/p' | sort -u | head -n 1)"
                    # It can be replaced if it is about this domain alone
                    if printf '%s\n' "$text" | awk -v d="$domain" '$1 == "server_name" { for (i = 2; i <= NF; i++) if ($i != d) f = 1 } $1 == "listen" && /default_server/ { f = 1 } END { exit f }'; then fact conflict_alone 1; else fact conflict_alone 0; fi
                fi
                continue
            fi
            listens=$(printf '%s\n' "$text" | awk '$1 == "listen" && $2 ~ /(^|:)443$/')
            [ -z "$listens" ] || fact nginx_tls 1
            case "$listens" in *http2*) fact nginx_http2 1 ;; esac
        done
        fact conflicts "$conflicts"
        exit 0
        """#
    }

    /// Administrator: installs missing packages and lets services of the user start without a login
    static func prepare(packages: [String], user: String) -> String {
        Shell.assignments([("packages", packages.joined(separator: " ")), ("user", user)]) + #"""
        if [ -n "$packages" ]; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -q
            apt-get install -y -q $packages
        fi
        [ -e "/var/lib/systemd/linger/$user" ] || loginctl enable-linger "$user"
        """#
    }

    static let waitForUserServices = #"""
    tries=30
    until systemctl --user show-environment >/dev/null 2>&1; do
        tries=$((tries - 1))
        [ $tries -gt 0 ] || fail "The services of the user do not run on this server (systemctl --user)."
        sleep 1
    done
    """#

    static func pull(image: String, current: String, unit: String) -> String {
        Shell.assignments([("image", image), ("current", current), ("unit", unit)]) + #"""
        podman pull -q "$image" >/dev/null || fail "The image $image could not be downloaded. If it is private, run \"podman login\" on the server once."
        new=$(podman image inspect -f '{{.Id}}' "$image")
        old=$(podman image inspect -f '{{.Id}}' "$current" 2>/dev/null || true)
        if [ "$new" = "$old" ]; then echo "fact same=1"; else echo "fact same=0"; fi
        if systemctl --user is-active -q "$unit"; then echo "fact active=1"; else echo "fact active=0"; fi
        """#
    }

    /// Writes the files of a site into the home directory. Keeps secrets that are not given again
    static func files(domain: String, unitName: String, unit: String, variables: String, secretNames: [String], secrets: String, image: String, volumes: [Volume], watch: (service: String, timer: String)? = nil) -> String {
        Shell.assignments([
            ("domain", domain), ("unit_name", unitName), ("unit", Shell.base64(unit)), ("variables", Shell.base64(variables)),
            ("names", secretNames.joined(separator: " ")), ("secrets", Shell.base64(secrets)),
            ("watch", Shell.base64(watch?.service ?? "")), ("timer", Shell.base64(watch?.timer ?? "")),
        ]) + #"""
        dir="$HOME/container-deploy/$domain"
        units="$HOME/.config/systemd/user"
        mkdir -p "$dir/backups" "$units"
        : >"$dir/secrets.env.new"
        missing=
        for name in $names; do
            line=$(printf %s "$secrets" | base64 -d | grep "^$name=" || grep "^$name=" "$dir/secrets.env" 2>/dev/null || true)
            if [ -n "$line" ]; then printf '%s\n' "$line" >>"$dir/secrets.env.new"; else missing="$missing $name"; fi
        done
        [ -z "$missing" ] || fail "These secrets are not on the server yet. Enter them in the profile:$missing"
        printf %s "$variables" | base64 -d >"$dir/variables.env.new"
        printf %s "$unit" | base64 -d >"$dir/unit.new"
        changed=0
        replace() { if cmp -s "$1" "$2"; then unlink "$1"; else mv -f "$1" "$2"; changed=1; fi; }
        replace "$dir/variables.env.new" "$dir/variables.env"
        replace "$dir/secrets.env.new" "$dir/secrets.env"
        replace "$dir/unit.new" "$units/$unit_name.service"
        systemctl --user daemon-reload
        systemctl --user enable -q "$unit_name.service"
        echo "fact changed=$changed"
        if [ -n "$watch" ]; then
            printf %s "$watch" | base64 -d >"$units/$unit_name-watch.service"
            printf %s "$timer" | base64 -d >"$units/$unit_name-watch.timer"
            systemctl --user daemon-reload
            systemctl --user enable -q --now "$unit_name-watch.timer"
        elif [ -e "$units/$unit_name-watch.timer" ]; then
            systemctl --user disable -q --now "$unit_name-watch.timer"
            unlink "$units/$unit_name-watch.timer"
            unlink "$units/$unit_name-watch.service"
            systemctl --user daemon-reload
        fi

        # $1: directory on the server, $2: path in the container. An empty directory gets the owner that a new volume
        # would have. Otherwise only root in the container could write there. Directories with content stay as they are
        prepare() {
            [ -e "$1" ] || mkdir -p "$1" || fail "The directory $1 does not exist, and can't be created without administrator rights. Create it on the server."
            if [ ! -d "$1" ] || [ ! -r "$1" ] || [ -n "$(ls -A "$1")" ]; then return 0; fi
            owner=$(podman run --rm --network none --entrypoint stat "$image" -c %u:%g "$2" 2>/dev/null || podman run --rm --network none --entrypoint sh "$image" -c 'echo "$(id -u):$(id -g)"' 2>/dev/null || true)
            case "$owner" in ""|0:0|*[!0-9:]*) return 0 ;; esac
            if [ "$(id -u)" = 0 ]; then chown "$owner" "$1"; else podman unshare chown "$owner" "$1"; fi || fail "The directory $1 could not be given to the user $owner of the container."
            echo "$1 belongs to the user $owner of the container"
        }

        """# + "image=\(Shell.quote(image))\n" + volumes.filter { $0.source.hasPrefix("/") }.map { "prepare \(Shell.quote($0.source)) \(Shell.quote($0.target))\n" }.joined()
    }

    /// Own programs of the user, such as podman-compose. A login adds these directories, a command through SSH doesn't
    static let ownPrograms = #"for own in "$HOME/bin" "$HOME/.local/bin"; do [ ! -d "$own" ] || PATH="$own:$PATH"; done"# + "\n"

    /// Runs a command of the profile as the user would after a login, without the settings of the preamble
    static func ownCommand(_ command: String) -> String { ownPrograms + "umask 022\nset +eu\n(\n\(command)\n) </dev/null 2>&1\n" }

    /// Runs the own update command of a site. If it calls sudo, sudo gets the password from a file in memory,
    /// which only this user can read and which is gone when the command has ended
    static func updateCommand(_ command: String, password: String?) -> String {
        guard let password else { return ownCommand(command) }
        return ownPrograms + Shell.assignments([("password", password)]) + #"""
        [ -d "$XDG_RUNTIME_DIR" ] || fail "The server has no directory in memory for the user ($XDG_RUNTIME_DIR)."
        real=$(command -v sudo) || fail "There is no sudo on the server."
        dir=$(mktemp -d "$XDG_RUNTIME_DIR/container-deploy.XXXXXX")
        clean() { for name in password ask sudo; do [ ! -e "$dir/$name" ] || unlink "$dir/$name"; done; rmdir "$dir"; }
        trap clean EXIT
        trap 'exit 1' HUP INT TERM
        printf '%s\n' "$password" >"$dir/password"
        password=
        printf '#!/bin/sh\nexec cat "%s"\n' "$dir/password" >"$dir/ask"
        printf '#!/bin/sh\nSUDO_ASKPASS="%s" exec "%s" -A "$@"\n' "$dir/ask" "$real" >"$dir/sudo"
        chmod 700 "$dir/ask" "$dir/sudo"
        "$dir/sudo" -k true 2>/dev/null || fail "sudo does not accept this password."
        umask 022
        set +eu
        (
        PATH="$dir:$PATH"

        """# + command + "\n) </dev/null\n"
    }

    static func backup(domain: String, container: String, command: String) -> String {
        Shell.assignments([("domain", domain), ("container", container), ("command", command)]) + #"""
        dir="$HOME/container-deploy/$domain/backups"
        mkdir -p "$dir"
        cd "$dir"
        file="update-$(date +%Y-%m-%d-%H%M%S)"
        if ! podman exec "$container" sh -c "$command" >unfinished; then fail "The backup command failed. Nothing was updated."; fi
        [ -s unfinished ] || fail "The backup command wrote nothing. Nothing was updated."
        mv unfinished "$file"
        echo "Saved in $dir/$file ($(wc -c <"$file" | tr -d ' ') bytes)"
        # Keep the last seven of them
        ls -1 | grep '^update-[0-9-]*$' | sort -r | tail -n +8 | while read -r old; do unlink "./$old"; done
        """#
    }

    /// Makes another image the present one, and starts the container again
    static func start(image: String, current: String, previous: String, unit: String) -> String {
        Shell.assignments([("image", image), ("current", current), ("previous", previous), ("unit", unit)]) + #"""
        id() { podman image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }
        new=$(id "$image"); old=$(id "$current"); oldest=$(id "$previous")
        [ -n "$new" ] || fail "The image $image is not on the server."
        if [ "$new" != "$old" ]; then
            [ -z "$old" ] || podman tag "$old" "$previous"
            podman tag "$new" "$current"
        fi
        systemctl --user reset-failed "$unit" 2>/dev/null || true
        systemctl --user restart "$unit" || { journalctl --user -u "$unit" -n 30 --no-pager -o cat >&2 || true; fail "The container could not be started."; }
        # Podman refuses this if another site uses the same image, and that is right
        if [ -n "$oldest" ] && [ "$oldest" != "$new" ] && [ "$oldest" != "$(id "$previous")" ]; then podman rmi "$oldest" >/dev/null 2>&1 || true; fi
        """#
    }

    /// A container that the app has deployed
    static func control(unit: String, _ action: ControlAction) -> String {
        Shell.assignments([("unit", unit), ("action", action.rawValue)]) + #"""
        [ -e "$HOME/.config/systemd/user/$unit.service" ] || fail "This app has not deployed the site on this server."
        [ "$action" = stop ] || systemctl --user reset-failed "$unit" 2>/dev/null || true
        systemctl --user "$action" "$unit" || { journalctl --user -u "$unit" -n 30 --no-pager -o cat >&2 || true; fail "systemctl reports an error."; }
        # An application that ends with an error code when it is stopped has not failed
        [ "$action" != stop ] || systemctl --user reset-failed "$unit" 2>/dev/null || true
        """#
    }

    /// Any other container of this user. If a service runs it, the service has to do it, otherwise it would start the container again
    static func control(container: String, port: Int, _ action: ControlAction) -> String {
        Shell.assignments([("container", container), ("port", String(port)), ("action", action.rawValue)]) + findByPort + #"""
        if [ -z "$container" ] || ! podman container exists "$container"; then fail "The container was not found on the server."; fi
        unit=$(podman container inspect -f '{{index .Config.Labels "PODMAN_SYSTEMD_UNIT"}}' "$container" 2>/dev/null || true)
        # podman-compose names a service for all containers together, which need not exist
        case "$unit" in ''|'<no value>'|podman-compose@*) unit= ;; esac
        if [ -n "$unit" ] && systemctl --user cat "$unit" >/dev/null 2>&1; then systemctl --user "$action" "$unit"
        else podman "$action" "$container" >/dev/null; fi
        """#
    }

    static func health(domain: String, port: Int, path: String, timeout: Int, container: String) -> String {
        Shell.assignments([("domain", domain), ("url", "http://127.0.0.1:\(port)\(path)"), ("timeout", String(timeout)), ("container", container)]) + #"""
        end=$(($(date +%s) + timeout))
        while :; do
            code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Host: $domain" -H 'X-Forwarded-Proto: https' "$url" || true)
            case "$code" in 2??|3??) echo "The application answers ($code)"; exit 0 ;; esac
            [ "$(date +%s)" -lt "$end" ] || break
            sleep 1
        done
        # The journal also has the messages of a container that has ended already
        [ -z "$container" ] || journalctl --user "CONTAINER_NAME=$container" -n 30 --no-pager -o cat 2>/dev/null || podman logs --tail 30 "$container" 2>&1 || true
        fail "The application does not answer at $url (last answer: $code)."
        """#
    }

    static func logs(container: String, port: Int, lines: Int) -> String {
        Shell.assignments([("container", container), ("port", String(port)), ("lines", String(lines))]) + findByPort + #"""
        if [ -n "$container" ] && podman container exists "$container"; then podman logs --tail "$lines" "$container" 2>&1
        else journalctl --user "CONTAINER_NAME=$container" -n "$lines" --no-pager 2>&1 || true
        fi
        """#
    }

    /// Sites with their own commands are found through their port
    static let findByPort = #"""
    if [ -z "$container" ]; then
        container=$(podman ps -a --format '{{.Names}}|{{.Ports}}' | awk -F'|' -v p=":$port->" 'index($2, p) { print $1; exit }')
    fi

    """#

    /// Asks the addresses of services, whose hosts can be names of containers. The server itself doesn't know these names,
    /// but the DNS server of Podman, which listens on the address of each network, also of networks of root
    static func addresses(_ services: [(name: String, url: String)]) -> String {
        guard !services.isEmpty else { return "" }
        return #"""
        address() {
            name=$1 url=$2 host=$3 port=$4 found=
            for gateway in $(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^(podman|cni-podman)/ { split($4, a, "/"); print a[1] }'); do
                found=$(dig +short +time=1 +tries=1 "@$gateway" "$host" A 2>/dev/null | awk '/^[0-9.]+$/ { print; exit }' || true)
                [ -z "$found" ] || break
            done
            if [ -n "$found" ]; then set -- --resolve "$host:$port:$found"; else set --; fi
            code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' "$@" "$url" 2>/dev/null || true)
            printf 'fact %s=%s\n' "$name" "|$code|0"
        }

        """# + services.compactMap { service in
            Check.healthAddress(service.url).map { "address \(Shell.quote(service.name)) \(Shell.quote(service.url)) \(Shell.quote($0.host)) \($0.port)\n" }
        }.joined()
    }

    static func status(_ sites: [(domain: String, container: String, port: Int, path: String)]) -> String {
        #"""
        site() {
            domain=$1 container=$2 port=$3 path=$4

        """# + findByPort + #"""
            state=; image=; digests=
            if [ -n "$container" ] && podman container exists "$container"; then
                state=$(podman container inspect -f '{{.State.Status}}' "$container")
                image=$(podman container inspect -f '{{.ImageName}}|{{.State.StartedAt}}' "$container")
                # Of the image that runs, which can be older than the one that has the tag now
                digests=$(podman image inspect -f '{{range .RepoDigests}}{{.}} {{end}}' "$(podman container inspect -f '{{.Image}}' "$container")" 2>/dev/null || true)
            fi
            code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' -H "Host: $domain" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:$port$path" 2>/dev/null || true)
            if podman image exists "localhost/container-deploy/$domain:previous"; then previous=1; else previous=0; fi
            service=
            if [ -e "$HOME/.config/systemd/user/container-deploy-$domain.service" ]; then service=$(systemctl --user show -p ActiveState --value "container-deploy-$domain.service" 2>/dev/null || true); fi
            printf 'fact %s=%s\n' "$domain" "$state|$code|$previous|${image:-|}|$digests|$service"
        }

        """# + sites.map { "site \(Shell.quote($0.domain)) \(Shell.quote($0.container)) \($0.port) \(Shell.quote($0.path))\n" }.joined()
    }

    // MARK: Proxy, with administrator rights

    /// Writes a site, tests the whole configuration, and puts the former file back if the test fails
    static let siteFunctions = #"""
    own() { [ ! -e "$1" ] || head -n 1 "$1" | grep -qF "$marker" || fail "$1 was not written by this app, so it is left alone."; }
    take_away() { [ -z "$link" ] || [ ! -L "$link" ] || unlink "$link"; [ ! -e "$file" ] || unlink "$file"; }
    put() {
        own "$file"
        work=$(mktemp -d)
        had=0; [ ! -e "$file" ] || { cp -p "$file" "$work/before"; had=1; }
        printf %s "$1" | base64 -d >"$file"
        chmod 644 "$file"
        [ -z "$link" ] || ln -sfn "$file" "$link"
        good=1; check >"$work/log" 2>&1 || good=0
        if [ $good = 0 ]; then
            cat "$work/log" >&2
            if [ $had = 1 ]; then cp -p "$work/before" "$file"; else take_away; fi
        fi
        for name in before log; do [ ! -e "$work/$name" ] || unlink "$work/$name"; done
        rmdir "$work"
        if [ $good = 0 ]; then
            fail "The configuration for the web server is not valid. The former one is back, and nothing was reloaded."
        fi
        apply
    }

    """#

    static func nginxPlace(_ domain: String) -> String {
        Shell.assignments([("domain", domain), ("marker", Files.marker)]) + #"""
        # The name comes last in the alphabet, so that the site never becomes the one for unknown names
        if [ -d /etc/nginx/sites-available ] && [ -d /etc/nginx/sites-enabled ]; then
            file="/etc/nginx/sites-available/zz-$domain.conf"; link="/etc/nginx/sites-enabled/zz-$domain.conf"
        else
            file="/etc/nginx/conf.d/zz-$domain.conf"; link=
        fi
        check() { nginx -t; }
        apply() { if systemctl is-active -q nginx; then systemctl reload nginx; else systemctl enable --now nginx; fi; sleep 1; }
        check >/dev/null 2>&1 || { check || true; fail "The configuration of nginx has an error already. Correct it first. Nothing was changed."; }

        """# + siteFunctions
    }

    static func nginx(domain: String, first: String, ecdsa: String, rsa: String, email: String, certbotOptions: [String], replaced: String = "") -> String {
        let account = email.isEmpty ? ["--register-unsafely-without-email"] : ["-m", email]
        let arguments = (["certonly", "--non-interactive", "--agree-tos", "--webroot", "-w", "/var/www/container-deploy", "-d", domain, "--cert-name", domain,
                          "--key-type", "ecdsa", "--deploy-hook", "systemctl reload nginx"] + account + certbotOptions).map(Shell.quote).joined(separator: " ")
        return nginxPlace(domain)
            + Shell.assignments([("first", Shell.base64(first)), ("ecdsa", Shell.base64(ecdsa)), ("rsa", Shell.base64(rsa)), ("replaced", replaced)]) + #"""
        # The former site is put aside, and comes back if anything fails
        if [ -n "$replaced" ] && { [ -e "$replaced" ] || [ -L "$replaced" ]; }; then
            aside=/var/lib/container-deploy/nginx
            mkdir -p "$aside"
            aside="$aside/$(basename "$replaced")-$(date +%Y-%m-%d-%H%M%S)"
            # The content too, because the original is often only a link
            cp -L "$replaced" "$aside.conf"
            mv "$replaced" "$aside.original"
            back() {
                status=$?
                if [ $status != 0 ]; then
                    take_away
                    mv "$aside.original" "$replaced"
                    if check >/dev/null 2>&1; then systemctl reload nginx || true; fi
                    echo "The former site $replaced is back" >&2
                fi
                exit $status
            }
            trap back EXIT
            echo "The former site $replaced is kept in $aside.conf"
        fi
        cert="/etc/letsencrypt/live/$domain/fullchain.pem"
        mkdir -p /var/www/container-deploy
        chmod 755 /var/www /var/www/container-deploy
        if [ ! -e "$cert" ]; then
            put "$first"
            # certbot creates directories for its answers, which nginx has to read
            umask 022
            # certbot writes the reason of a failure to the standard output, among much else
            ask() {
                if answer=$(certbot \#(arguments) "$@" 2>&1); then result=0; else result=1; fi
                printf '%s\n' "$answer"
                [ $result = 0 ] && return 0
                reason=$(printf '%s\n' "$answer" | sed -n 's/^ *Detail: *//p' | head -n 1)
                case "$reason" in *imeout*|*refused*) reason="$reason
        Let's Encrypt can't reach port 80. A firewall of the server or its network may block it, or a program such as CrowdSec or fail2ban." ;; esac
                [ -z "$reason" ] || reason="
        $reason"
                return 1
            }
            echo "Trying to get a certificate"
            ask --dry-run || fail "Let's Encrypt could not check the domain. The site has no HTTPS yet.$reason"
            echo "Getting the certificate"
            ask || fail "Let's Encrypt gave no certificate. The site has no HTTPS yet.$reason"
            umask 077
        fi
        if openssl x509 -in "$cert" -noout -text | grep -q rsaEncryption; then put "$rsa"; else put "$ecdsa"; fi
        renews=
        for timer in certbot.timer snap.certbot.renew.timer; do
            if systemctl cat "$timer" >/dev/null 2>&1; then systemctl enable -q --now "$timer"; renews=1; fi
        done
        [ -n "$renews" ] || echo "Warning: no timer renews the certificates on this server" >&2
        """#
    }

    static func removeNginx(domain: String) -> String {
        nginxPlace(domain) + #"""
        own "$file"
        take_away
        check >/dev/null 2>&1 || { check || true; fail "nginx reports an error after the site was taken away. Nothing was reloaded."; }
        apply
        if [ -e "/etc/letsencrypt/renewal/$domain.conf" ]; then
            if grep -RqF "/etc/letsencrypt/live/$domain/" /etc/nginx 2>/dev/null; then echo "The certificate stays, because another site of nginx uses it"
            else certbot delete --non-interactive --cert-name "$domain"; fi
        fi
        """#
    }

    static func caddyPlace(_ domain: String) -> String {
        Shell.assignments([("domain", domain), ("marker", Files.marker)]) + #"""
        main=/etc/caddy/Caddyfile
        file="/etc/caddy/sites/$domain.caddy"; link=
        check() { caddy validate --adapter caddyfile --config "$main"; }
        apply() { if systemctl is-active -q caddy; then systemctl reload caddy; else systemctl enable --now caddy; fi; sleep 1; }
        [ -e "$main" ] || fail "There is no $main."
        check >/dev/null 2>&1 || { check || true; fail "The configuration of Caddy has an error already. Correct it first. Nothing was changed."; }

        """# + siteFunctions
    }

    static func caddy(domain: String, site: String) -> String {
        caddyPlace(domain) + Shell.assignments([("site", Shell.base64(site))]) + #"""
        mkdir -p /etc/caddy/sites
        chmod 755 /etc/caddy/sites
        if ! grep -Eq '^import (/etc/caddy/)?sites/\*\.caddy' "$main"; then printf '\nimport sites/*.caddy\n' >>"$main"; fi
        put "$site"
        """#
    }

    static func removeCaddy(domain: String) -> String {
        caddyPlace(domain) + #"""
        own "$file"
        take_away
        apply
        for place in /var/lib/caddy/.local/share/caddy/certificates/*/"$domain"; do [ ! -d "$place" ] || rm -r "$place"; done
        """#
    }

    /// Keeps the backups, and says so
    static func removeContainer(domain: String, unit: String, image: String) -> String {
        Shell.assignments([("domain", domain), ("unit", unit), ("image", image)]) + #"""
        systemctl --user disable --now "$unit-watch.timer" 2>/dev/null || true
        systemctl --user disable --now "$unit.service" 2>/dev/null || true
        podman rm -f --ignore "$unit" >/dev/null 2>&1 || true
        if podman container exists "$unit"; then fail "The container $unit could not be removed."; fi
        for file in "$HOME/.config/systemd/user/$unit.service" "$HOME/.config/systemd/user/$unit-watch.service" "$HOME/.config/systemd/user/$unit-watch.timer" "$HOME/container-deploy/$domain/variables.env" "$HOME/container-deploy/$domain/secrets.env"; do
            [ ! -e "$file" ] || unlink "$file"
        done
        systemctl --user daemon-reload
        systemctl --user reset-failed "$unit.service" 2>/dev/null || true
        for name in current previous; do podman rmi "localhost/container-deploy/$domain:$name" >/dev/null 2>&1 || true; done
        # The downloaded image, if nothing else on the server has or uses it
        id=$(podman image inspect -f '{{.Id}}' "$image" 2>/dev/null || true)
        if [ -n "$id" ]; then
            if [ "$(podman image inspect -f '{{len .RepoTags}}' "$id")" = 1 ] && [ -z "$(podman ps -aq --filter "ancestor=$id")" ] && podman rmi "$image" >/dev/null 2>&1; then echo "The image $image is removed"
            else echo "The image $image stays, because something else uses it"; fi
        fi
        dir="$HOME/container-deploy/$domain"
        if [ -d "$dir" ]; then
            for file in "$dir"/*.new; do [ ! -e "$file" ] || unlink "$file"; done
            rmdir "$dir/backups" "$dir" 2>/dev/null || true
            [ ! -d "$dir/backups" ] || echo "fact backups=1"
        fi
        """#
    }
}
