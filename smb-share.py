#!/usr/bin/python3
"""Connects an SMB share through gvfs, for the widget and download-job.sh.

Usage:
  smb-share.py connect <smb-uri>
  smb-share.py login <smb-uri> <user> [--remember]   (password on stdin)

`connect` only uses an existing mount or credentials saved in the keyring, it
never prompts. `login` takes the password from stdin so it never shows up in
the process list; with --remember gvfs stores it in the keyring.

Prints one tab separated line, "<state> <mounted share uri> <message>", and
exits with the code that belongs to the state.
"""

import os
import re
import socket
import sys
from urllib.parse import quote, unquote

EXIT = {"connected": 0, "error": 1, "unreachable": 69, "auth": 77}


def finish(state, uri="", message=""):
    print("\t".join((state, uri, " ".join(message.split()))), flush=True)
    sys.exit(EXIT[state])


try:
    import gi

    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib
except (ImportError, ValueError):
    finish("error", message="python-gobject ontbreekt (omarchy pkg add python-gobject)")


def parse(uri):
    """Splits a share uri into (user, host, port, share); user may be ""."""
    m = re.match(r"^smb://(?:([^@/]*)@)?(\[[^\]]+\]|[^/:]+)(?::(\d+))?/([^/]+)", uri, re.I)
    if not m:
        return None
    user, host, port, share = m.groups()
    return unquote(user or ""), host.lower(), int(port or 445), unquote(share)


def share_uri(user, host, port, share):
    # gvfs writes a domain login as smb://DOMAIN;user@host.
    login = quote(user, safe=";") + "@" if user else ""
    where = host if port == 445 else f"{host}:{port}"
    return f"smb://{login}{where}/{quote(share)}"


def find_mount(user, host, port, share):
    """The mounted uri of this share. gvfs treats smb://host/share and
    smb://user@host/share as different places, so without a user any existing
    mount of the share will do."""
    for mount in Gio.VolumeMonitor.get().get_mounts():
        uri = mount.get_root().get_uri()
        found = parse(uri)
        if not found:
            continue
        if found[1:3] == (host, port) and found[3].lower() == share.lower():
            if not user or found[0].lower() == user.lower():
                return uri.rstrip("/")
    return ""


def reachable(host, port):
    try:
        socket.create_connection((host.strip("[]"), port), timeout=3).close()
        return True
    except OSError:
        return False


def mount(uri, password=None, remember=False, timeout=20):
    """Mounts uri and returns (state, message)."""
    loop = GLib.MainLoop()
    cancel = Gio.Cancellable()
    operation = Gio.MountOperation()
    seen = {"asked": 0, "timeout": False}
    result = ["error", ""]

    def on_ask(op, _message, _user, domain, _flags):
        seen["asked"] += 1
        # Asked again means the first answer was wrong. Never repeat it: a NAS
        # may block the address after a few failed logins.
        if password is None or seen["asked"] > 1:
            op.reply(Gio.MountOperationResult.ABORTED)
            return
        op.set_anonymous(False)
        op.set_domain(domain or "")
        op.set_password(password)
        op.set_password_save(
            Gio.PasswordSave.PERMANENTLY if remember else Gio.PasswordSave.FOR_SESSION
        )
        op.reply(Gio.MountOperationResult.HANDLED)

    def on_done(source, res):
        try:
            source.mount_enclosing_volume_finish(res)
            result[:] = ["connected", ""]
        except GLib.Error as error:
            if error.matches(Gio.io_error_quark(), Gio.IOErrorEnum.ALREADY_MOUNTED):
                result[:] = ["connected", ""]
            elif seen["timeout"]:
                result[:] = ["unreachable", "Server antwoordt niet"]
            elif seen["asked"] or error.matches(
                Gio.io_error_quark(), Gio.IOErrorEnum.PERMISSION_DENIED
            ):
                result[:] = ["auth", ""]
            else:
                result[:] = ["error", error.message]
        loop.quit()

    def on_timeout():
        seen["timeout"] = True
        cancel.cancel()
        return False

    operation.connect("ask-password", on_ask)
    timer = GLib.timeout_add_seconds(timeout, on_timeout)
    Gio.File.new_for_uri(uri).mount_enclosing_volume(
        Gio.MountMountFlags.NONE, operation, cancel, on_done
    )
    loop.run()
    if not seen["timeout"]:
        GLib.source_remove(timer)
    return result


def main(argv):
    args = [a for a in argv if a != "--remember"]
    if len(args) < 2 or args[0] not in ("connect", "login"):
        finish("error", message="Ongeldige aanroep")
    target = parse(args[1])
    if not target:
        finish("error", message="Ongeldig serveradres, verwacht smb://server/share/map")
    user, host, port, share = target

    password = None
    if args[0] == "login":
        password = sys.stdin.readline().rstrip("\n")
        user = (args[2] if len(args) > 2 else "").strip().replace("\\", ";", 1)
        if not user:
            finish("auth", message="Vul een gebruikersnaam in")

    if not reachable(host, port):
        finish("unreachable", message=f"Server {host} is niet bereikbaar")

    found = find_mount(user, host, port, share)
    if found:
        finish("connected", found)

    if password is not None:
        uri = share_uri(user, host, port, share)
        # Long timeout: storing the password can make the keyring ask to unlock.
        state, message = mount(uri, password, "--remember" in argv, 60)
        if state == "auth":
            message = "Gebruikersnaam of wachtwoord klopt niet"
        finish(state, uri, message)

    # A saved password usually belongs to the login name, not to "no user".
    state, message = "auth", ""
    for name in [user] if user else ["", os.environ.get("USER", "")]:
        uri = share_uri(name, host, port, share)
        state, message = mount(uri)
        if state != "auth":
            break
    if state == "auth":
        message = f"Inloggen op {host} is nodig"
    finish(state, uri, message)


if __name__ == "__main__":
    main(sys.argv[1:])
