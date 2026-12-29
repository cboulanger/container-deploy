#!/usr/bin/env python3
"""Show and change DNS records at IONOS through its DNS API.

  ionos-dns.py login                                    save the API key in the macOS keychain
  ionos-dns.py zones                                    list your domains
  ionos-dns.py list example.org                         list the records of a domain
  ionos-dns.py list app.example.org --type A            only this name and type
  ionos-dns.py add app.example.org A 203.0.113.10       add a record
  ionos-dns.py add example.org MX mx.example.net --prio 10
  ionos-dns.py set app.example.org A 203.0.113.20       change a record, or add it if it is missing
  ionos-dns.py delete app.example.org A                 delete a record
  ionos-dns.py backup example.org                       save all records in a file

"add", "set" and "delete" show the change and ask before they make it. With
--dry-run they only show it, with --yes they do not ask. Before each change they
save all records of the domain in the backup directory, and afterwards they show
what is different, because IONOS may switch off records of its own services that
conflict with a new record.

The key is read from the environment variable IONOS_API_KEY or, if that is not
set, from the macOS keychain. It has the form prefix.secret. Where to get one:
https://developer.hosting.ionos.de/keys

Needs Python 3.9 or later and no other packages.
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path

API = "https://api.hosting.ionos.com/dns/v1"
KEYCHAIN_SERVICE = "ionos-dns-api"
# Outside of iCloud, on purpose
BACKUPS = Path.home() / ".local" / "share" / "ionos-dns" / "backups"
TYPES = ["A", "AAAA", "CAA", "CNAME", "MX", "NS", "SRV", "TXT"]


class Failure(Exception):
    """An error that is shown to the user without a traceback."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Follows no redirects, so that the key is never sent to another server."""

    def redirect_request(self, *args: object) -> None:
        return None


# --- API key ---------------------------------------------------------------


def read_key() -> str:
    key = os.environ.get("IONOS_API_KEY", "").strip()
    if not key and sys.platform == "darwin":
        result = subprocess.run(
            ["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", getpass.getuser(), "-w"],
            capture_output=True, text=True)
        key = result.stdout.strip()
    if not key:
        raise Failure('No API key found. Run "login" on a Mac, or set IONOS_API_KEY.')
    if "." not in key or not key.isascii() or not key.isprintable() or " " in key:
        raise Failure("The API key must have the form prefix.secret, without spaces.")
    return key


def login() -> None:
    if sys.platform != "darwin":
        raise Failure("The keychain exists only on macOS. Set IONOS_API_KEY instead.")
    print("Enter the key as prefix.secret: paste the prefix, type a dot, paste the secret, press Enter.")
    print("Then do the same again to confirm. Nothing is shown while you type.")
    # "security" asks for the key itself, so that it never appears in a list of processes
    result = subprocess.run(
        ["/usr/bin/security", "add-generic-password", "-U", "-s", KEYCHAIN_SERVICE, "-a", getpass.getuser(), "-w"])
    if result.returncode:
        raise Failure("The key was not saved.")
    if os.environ.get("IONOS_API_KEY"):
        print("Note: IONOS_API_KEY is set and is used instead of the saved key.")
    print(f"Saved. The key works for {len(request('GET', '/zones'))} domains.")


def logout() -> None:
    if sys.platform != "darwin":
        raise Failure("The keychain exists only on macOS.")
    result = subprocess.run(
        ["/usr/bin/security", "delete-generic-password", "-s", KEYCHAIN_SERVICE, "-a", getpass.getuser()],
        capture_output=True)
    print("No key was saved." if result.returncode else "The key is removed from the keychain.")


# --- API -------------------------------------------------------------------


def request(method: str, path: str, body: object = None):
    req = urllib.request.Request(API + path, method=method, headers={"Accept": "application/json"})
    req.add_header("X-API-Key", read_key())
    if body is not None:
        req.data = json.dumps(body).encode()
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.build_opener(NoRedirect).open(req, timeout=30) as response:
            text = response.read().decode()
    except urllib.error.HTTPError as error:
        detail = error.read().decode(errors="replace").strip()
        hint = " Check the API key." if error.code == 401 else ""
        raise Failure(f"IONOS answered with error {error.code}.{hint} {detail}") from None
    except OSError as error:
        raise Failure(f"Can't reach IONOS: {getattr(error, 'reason', error)}") from None
    return json.loads(text) if text.strip() else None


def normalize(name: str) -> str:
    return name.strip().rstrip(".").lower()


def find_zone(name: str) -> dict:
    """Return the domain that a name belongs to."""
    zones = request("GET", "/zones")
    matches = [z for z in zones if name == z["name"] or name.endswith("." + z["name"])]
    if not matches:
        raise Failure(f"{name} belongs to none of your domains: {', '.join(z['name'] for z in zones)}")
    return max(matches, key=lambda z: len(z["name"]))


def get_records(zone: dict) -> list[dict]:
    return request("GET", "/zones/" + urllib.parse.quote(zone["id"], safe=""))["records"]


# --- Output ----------------------------------------------------------------


def describe(record: dict) -> str:
    prio = f"{record['prio']} " if record.get("prio") is not None else ""
    off = "  (switched off)" if record.get("disabled") else ""
    return f"{record['name']}  {record['type']}  {prio}{record['content']}  TTL {record.get('ttl', '-')}{off}"


def save_backup(zone: dict, records: list[dict], directory: Path = BACKUPS) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y-%m-%d-%H%M%S-%f")
    path = directory / f"{zone['name']}-{stamp}.json"
    with path.open("x", encoding="utf-8") as file:
        json.dump({**zone, "records": records}, file, indent=2, ensure_ascii=False)
    return path


def show_difference(before: list[dict], after: list[dict]) -> None:
    old = {r["id"]: describe(r) for r in before}
    new = {r["id"]: describe(r) for r in after}
    lines = [f"  - {text}" for key, text in old.items() if new.get(key) != text]
    lines += [f"  + {text}" for key, text in new.items() if old.get(key) != text]
    print("Difference between before and after:" if lines else "IONOS shows no difference yet. Check again with \"list\".")
    for line in lines:
        print(line)


# --- Changes ---------------------------------------------------------------


def same_content(a: str, b: str) -> bool:
    """Compare contents. IONOS returns TXT records in quotation marks."""
    return a.strip().strip('"') == b.strip().strip('"')


def pick(records: list[dict], name: str, kind: str, content: str | None, option: str) -> dict | None:
    """Return the one record that is meant, or None. Never guess between several."""
    found = [r for r in records if normalize(r["name"]) == name and r["type"] == kind]
    if content is not None:
        found = [r for r in found if same_content(r["content"], content)]
    if len(found) > 1:
        listing = "\n".join("  " + describe(r) for r in found)
        raise Failure(f"Several records match. Name the content of the one you mean {option}:\n{listing}")
    return found[0] if found else None


def change(args: argparse.Namespace) -> None:
    name = normalize(args.name)
    zone = find_zone(name)
    before = get_records(zone)
    path = f"/zones/{urllib.parse.quote(zone['id'], safe='')}/records"
    method, body, lines = "", None, []

    if args.command == "delete":
        record = pick(before, name, args.type, args.content, "after the type")
        if not record:
            raise Failure("There is no such record.")
        method, lines = "DELETE", [f"  - {describe(record)}"]
    else:
        record = None
        if args.command == "set":
            record = pick(before, name, args.type, args.old, "with --old")
            if args.old is not None and not record:
                raise Failure("There is no record with the content given with --old.")
        if record:
            body = {
                "content": args.content,
                "ttl": record["ttl"] if args.ttl is None else args.ttl,
                "disabled": record.get("disabled", False),
            }
            prio = record.get("prio") if args.prio is None else args.prio
            if prio is not None:
                body["prio"] = prio
            planned = {**record, **body}
            if same_content(record["content"], args.content) and describe({**planned, "content": record["content"]}) == describe(record):
                print(f"Nothing to do: {describe(record)}")
                return
            method, lines = "PUT", [f"  - {describe(record)}", f"  + {describe(planned)}"]
        else:
            if any(normalize(r["name"]) == name and r["type"] == args.type and same_content(r["content"], args.content) for r in before):
                raise Failure('This record exists already. Use "set" to change it.')
            if args.type in ("MX", "SRV") and args.prio is None:
                raise Failure(f"A record of type {args.type} needs a priority, for example --prio 10.")
            new = {"name": name, "type": args.type, "content": args.content, "ttl": 3600 if args.ttl is None else args.ttl}
            if args.prio is not None:
                new["prio"] = args.prio
            method, body, lines = "POST", [new], [f"  + {describe(new)}"]
    if record:
        path += "/" + urllib.parse.quote(record["id"], safe="")

    print(f"Change in {zone['name']}:")
    print("\n".join(lines))
    if args.dry_run:
        print("Nothing changed (--dry-run).")
        return
    if not args.yes:
        try:
            answer = input("Make this change? [y/N] ")
        except EOFError:
            answer = ""
        if answer.strip().lower() not in ("y", "yes", "j", "ja"):
            print("Nothing changed.")
            return
    print(f"Former records saved in {save_backup(zone, before)}")
    request(method, path, body)
    print("IONOS accepted the change.")
    show_difference(before, get_records(zone))


# --- Command line ----------------------------------------------------------


def parse_arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")
    commands.add_parser("login", help="save the API key in the macOS keychain")
    commands.add_parser("logout", help="remove the API key from the macOS keychain")
    commands.add_parser("zones", help="list your domains")

    sub = commands.add_parser("list", help="list records")
    sub.add_argument("name", help="a domain, or a name in it")
    sub.add_argument("--type", type=str.upper, help="only records of this type")
    sub.add_argument("--json", action="store_true", help="print JSON, with the ids")

    sub = commands.add_parser("backup", help="save all records of a domain in a file")
    sub.add_argument("name", help="a domain")
    sub.add_argument("--directory", type=Path, default=BACKUPS, help=f"default: {BACKUPS}")

    for command, text in [("add", "add a record"), ("set", "change a record, or add it"), ("delete", "delete a record")]:
        sub = commands.add_parser(command, help=text)
        sub.add_argument("name", help="the full name, such as app.example.org")
        sub.add_argument("type", type=str.upper, choices=TYPES)
        if command == "delete":
            sub.add_argument("content", nargs="?", help="needed if several records match")
        else:
            sub.add_argument("content", help="for example an IP address")
            sub.add_argument("--ttl", type=int, help="seconds, default for new records: 3600")
            sub.add_argument("--prio", type=int, help="priority, for MX and SRV")
        if command == "set":
            sub.add_argument("--old", help="present content, needed if several records match")
        sub.add_argument("--dry-run", action="store_true", help="only show the change")
        sub.add_argument("--yes", action="store_true", help="do not ask")
    return parser.parse_args()


def main() -> None:
    args = parse_arguments()
    if args.command == "login":
        login()
    elif args.command == "logout":
        logout()
    elif args.command == "zones":
        for zone in request("GET", "/zones"):
            print(zone["name"])
    elif args.command == "list":
        name = normalize(args.name)
        zone = find_zone(name)
        records = get_records(zone)
        if name != zone["name"]:
            records = [r for r in records if normalize(r["name"]) == name]
        if args.type:
            records = [r for r in records if r["type"] == args.type]
        if args.json:
            print(json.dumps(records, indent=2, ensure_ascii=False))
        else:
            for record in sorted(records, key=lambda r: (r["name"], r["type"], r["content"])):
                print(describe(record))
            if not records:
                print("No records.")
    elif args.command == "backup":
        zone = find_zone(normalize(args.name))
        print(save_backup(zone, get_records(zone), args.directory.expanduser()))
    else:
        change(args)


if __name__ == "__main__":
    try:
        main()
    except Failure as failure:
        sys.exit(f"Error: {failure}")
    except KeyboardInterrupt:
        sys.exit("\nCancelled. If a change was already sent, check it with \"list\".")
