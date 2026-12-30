# Container Deploy

A small Mac app that deploys and updates Podman containers on your servers, with DNS records at IONOS and HTTPS through nginx and certbot or Caddy.

## Requirements

- macOS 14 or later, with Apple's Command Line Tools (`xcode-select --install`)
- Servers with Linux and systemd that you reach with `ssh NAME` without a password. On Debian and Ubuntu, the app installs Podman, nginx, certbot or Caddy if they are missing
- For DNS records: an API key of IONOS. Enter it in the settings of the app (⌘,)

## Kinds of sites

| Kind | What the app does |
| --- | --- |
| Managed by this app | Sets up container, web server, certificate and DNS record, updates and removes them |
| Has its own update command | Runs the command and shows state and messages. For everything that is installed in another way, such as containers of root or services without a container |
| Only shown, updated by hand | Shows state and messages, and has no button for updates. For sites whose update needs several steps by hand. If a site has several containers, enter the name of the one to show |
| Only its health check | Asks one address from the server and shows whether it answers. For services without a domain, such as the database of another container |

- **Update commands that call sudo:** switch on "sudo asks for the password". The app asks for it before each update, unless it is in the keychain. On the server, sudo reads it from a file in memory (`$XDG_RUNTIME_DIR`), which only you can read and which is deleted when the command has ended.
- **Health checks of containers without a port on the server:** the host in the address can be the name of the container in its network, such as `http://qdrant:6333/healthz`. The server asks the DNS server of Podman for it, with `dig`. This works with networks of root. Networks of a normal user can't be reached from the server itself, so publish a port on 127.0.0.1 there.
- **Taking over a site:** if nginx has a site for the domain already, the profile must allow replacing it. The former file is kept in `/var/lib/container-deploy/nginx`, and is put back if the deployment fails. The app refuses this while something still listens on the former port, so that two programs never use the same data. Removing the site later does not bring the former file back.
- **Directories as volumes:** enter paths such as `/home/me/data/app.example.org/data`. The app creates them, and gives empty ones to the user of the container, as Podman does with new volumes. With Podman of a normal user, the files then belong to a number such as 100999 on the server. `podman unshare ls -l PATH` shows them as the container sees them.
- **Containers that hang:** "Restart it if it does not answer any more" adds a timer of systemd that asks the health check every minute, and restarts the container after three failures.

## Updates of images

A badge shows that the registry has another image for the tag of a site, such as `latest` or `edge`, than the one that runs. The app compares the digests when it checks the sites (⌘R), and asks the registries again every hour. It downloads no image for this and uses no account, so there is no badge for private images, nor for images that were built on the server or that the app can't see, such as containers of root.

## Stopping and starting

"Stop…", "Start" and "Restart" act on the container. After a start, the app waits until the site answers.

- **Managed by this app:** the service of the container is stopped, so it stays off until you start it, update the site or restart the server.
- **Other containers of the same user:** the app uses the service that runs the container, or Podman itself. Only the container that the app shows is stopped, not others of the same Compose file.
- **Containers of root and services without a container:** enter a command in the profile, such as `sudo systemctl ACTION zotero-rag`. The app replaces `ACTION` by `stop`, `start` or `restart`. Without this command there are no buttons.

## Removing a site

"Remove…" takes a site off the server: container, service, image, environment variables, secrets, the site of the web server, the certificate, and if you want the DNS record and the profile. **The data stay,** that is the volumes and the directories of the profile, and the backups. The window names them before you confirm. An image that another site uses stays too. If a step fails, you can start the removal again.

The trash button below the list deletes only the profile on your Mac.

## Passwords and keys

- **Password for sudo:** the app asks for it when it needs it, and forgets it afterwards. If you tick "Save in the keychain", it is kept in the login keychain of macOS, one for each server. Whoever can use this app on your unlocked Mac can then change the server. A saved password that sudo refuses is deleted.
- **API key of IONOS:** is in the login keychain too, in the entry `ionos-dns-api`, which `ionos-dns.py` uses in the Terminal as well. All programs that you run can therefore read it through `/usr/bin/security`.
- **After you build the app again,** macOS asks once for each saved password whether the app may read it, because the app is not signed with a certificate of Apple.
- The settings (⌘,) show what is saved, and remove it.

## Import and export

Select one or more profiles in the list and choose File → Export Profiles…. The file is JSON and has servers, paths and commands, but no values of secrets, which stay on the server. The import shows each profile of a file before it stores anything. If there is a profile for the same domain, it is replaced only if you select it.

## Build

```bash
./build.sh
```

This builds `Container Deploy.app` and puts it beside this directory, or into the directory that you give as argument, such as `./build.sh /Applications`. The app is signed for this Mac only. Intermediate files are in `~/Library/Caches/container-deploy-build`, which you can delete at any time.

The app contains `Resources/ionos-dns.py`, a script that shows and changes DNS records at IONOS and also works on its own.

## Where things are

| Place | Content |
| --- | --- |
| `~/Library/Application Support/Container Deploy/Profiles` | The profiles, without secrets |
| `~/Library/Logs/Container Deploy` | The output of each run |
| Server: `~/container-deploy/DOMAIN` | Environment variables, secrets, backups |
| Server: `~/.config/systemd/user/container-deploy-DOMAIN.service` | The service that runs the container |
| Server: `/etc/nginx/sites-available/zz-DOMAIN.conf` or `/etc/caddy/sites/DOMAIN.caddy` | The site |

Useful commands on the server: `systemctl --user status container-deploy-DOMAIN`, `podman logs container-deploy-DOMAIN`.

## Source

| Directory | Content |
| --- | --- |
| `Sources/DeployCore` | Everything except the window. Also compiles on Linux |
| `Sources/ContainerDeploy` | The window, in SwiftUI |
| `Sources/container-deploy-cli` | The same functions in the Terminal, for development |
| `Tests` | Unit tests, `swift test` (needs Xcode) |

## License

[MIT](LICENSE)
