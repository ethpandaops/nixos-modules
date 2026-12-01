# The host's end of a microVM's journal stream: listens where Firecracker
# delivers the guest's vsock connections (MICROVM_SOCKET), reads one JSON
# journal entry per line (`journalctl --output=json`), and writes each to
# this host's journal as identifier microvm-<name>. Everything the guest
# sends is untrusted data: it becomes the message and MICROVM_* fields,
# never a field the host's own entries use (no CONTAINER_ID, unit or
# identifier of the guest's choosing), and overlong lines are cut.
import json
import os
import socket

from systemd import journal

NAME = os.environ["MICROVM_NAME"]
PATH = os.environ["MICROVM_SOCKET"]
IDENT = "microvm-" + NAME
MAX_LINE = 64 * 1024
MAX_FIELD = 256


def text(value, limit):
    if isinstance(value, list):
        # Binary fields come as byte arrays.
        try:
            value = bytes(value).decode("utf-8", "replace")
        except (TypeError, ValueError):
            value = repr(value)
    return str(value)[:limit]


def relay(line):
    try:
        entry = json.loads(line)
    except ValueError:
        journal.send("unparsable line from the guest: " + text(line, 512), PRIORITY=4, SYSLOG_IDENTIFIER=IDENT)
        return
    if not isinstance(entry, dict):
        return
    try:
        priority = min(max(int(entry.get("PRIORITY", 6)), 0), 7)
    except (TypeError, ValueError):
        priority = 6
    container = text(entry.get("CONTAINER_NAME", ""), MAX_FIELD)
    source = container or text(entry.get("_SYSTEMD_UNIT") or entry.get("SYSLOG_IDENTIFIER") or "kernel", MAX_FIELD)
    journal.send(
        source + ": " + text(entry.get("MESSAGE", ""), MAX_LINE),
        PRIORITY=priority,
        SYSLOG_IDENTIFIER=IDENT,
        MICROVM_SOURCE=source,
        MICROVM_CONTAINER=container,
        MICROVM_BOOT_ID=text(entry.get("_BOOT_ID", ""), 64),
        MICROVM_REALTIME=text(entry.get("__REALTIME_TIMESTAMP", ""), 32),
    )


def main():
    try:
        os.unlink(PATH)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(PATH)
    os.chmod(PATH, 0o660)
    server.listen(1)
    journal.send("listening for the guest's journal on " + PATH, PRIORITY=6, SYSLOG_IDENTIFIER=IDENT)
    while True:
        conn, _ = server.accept()
        journal.send("the guest connected its journal stream", PRIORITY=6, SYSLOG_IDENTIFIER=IDENT)
        with conn, conn.makefile("rb") as stream:
            for raw in stream:
                relay(raw[:MAX_LINE].decode("utf-8", "replace"))
        journal.send("the guest's journal stream closed", PRIORITY=4, SYSLOG_IDENTIFIER=IDENT)


main()
