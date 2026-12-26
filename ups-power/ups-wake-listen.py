#!/usr/bin/env python3
"""Remembers how to wake the servers that register themselves.

Runs on the machine the UPS is plugged into, next to ups-wake.sh - see
ups-wake-listen.service for how to install it. It listens for the packets
ups-wake-register.py broadcasts, and saves each server in
/var/lib/ups-wake/servers/<id>, where ups-wake.sh finds them.

A server that registers again replaces its own list of MAC addresses, and any
other server is added. To forget a server, delete its file.

Every registration is written to the audit log, even when nothing changed.
ups-wake.sh writes to it too.

Settings, in /etc/default/ups-wake or the environment:
  UPS_WAKE_KEY    Only accept packets signed with this, the same as
                  UPS_POWER_WAKE_KEY on the servers (default: accept any)
  UPS_WAKE_PORT   The UDP port (default 3494)
  UPS_WAKE_STATE  Where to save them (default /var/lib/ups-wake)
  UPS_WAKE_LOG    The audit log (default /var/log/ups-wake/audit.log)
  UPS_WAKE_LOG_SIZE  Bytes before it moves to audit.log.1, replacing the last
                  one (default 1048576)
"""

import fcntl
import hashlib
import hmac
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import time

KEY = (os.environ.get("UPS_WAKE_KEY") or "").encode()
PORT = int(os.environ.get("UPS_WAKE_PORT") or 3494)
SERVERS = os.path.join(os.environ.get("UPS_WAKE_STATE") or "/var/lib/ups-wake", "servers")
LOG = os.environ.get("UPS_WAKE_LOG") or "/var/log/ups-wake/audit.log"
LOG_SIZE = int(os.environ.get("UPS_WAKE_LOG_SIZE") or 1048576)
# Lines an hour for refused packets, so a flood can't push out everything else
MAX_REFUSED = 60
# How far apart the clocks can be, so an old signed packet can't be sent again
MAX_AGE = 600
MAX_MACS = 16
MAX_SERVERS = 32

MAC = re.compile(r"([0-9a-f]{2}:){5}[0-9a-f]{2}")
ID = re.compile(r"[0-9a-f]{16}")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,62}")


class Refused(Exception):
    pass


def log(message):
    print(message, flush=True)


audit_problem = ""


def audit(message):
    """Add a line to the audit log. ups-wake.sh does the same, so they share a
    lock. Never fails, as registering matters more."""
    global audit_problem
    line = f"{time.strftime('%F %T')} {message}\n"
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG + ".lock", "w") as lock:
            for tries in range(50):
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    time.sleep(0.1)
            else:
                raise OSError("it is locked")
            if os.path.exists(LOG) and os.path.getsize(LOG) + len(line) > LOG_SIZE:
                os.replace(LOG, LOG + ".1")
            with open(LOG, "a") as file:
                file.write(line)
        audit_problem = ""
    except OSError as error:
        if str(error) != audit_problem:
            audit_problem = str(error)
            log(f"ERROR: Can't write the audit log: {error}")


class RefusedLines:
    """Counts the refused packets in the audit log, by the hour."""

    def __init__(self):
        self.since = time.monotonic()
        self.lines = self.left_out = 0

    def next_hour(self):
        if time.monotonic() - self.since < 3600:
            return
        if self.left_out:
            audit(f"register refused {self.left_out} more left out")
        self.__init__()

    def add(self, sender, reason):
        self.next_hour()
        if self.lines < MAX_REFUSED:
            self.lines += 1
            audit(f"register refused {sender} {reason}")
            return
        if not self.left_out:
            audit("register refused too many, leaving out the rest for up to an hour")
        self.left_out += 1


def is_local(address):
    """Whether it comes from a network this machine is on itself."""
    out = subprocess.run(["ip", "-j", "-4", "addr"], capture_output=True, text=True, timeout=5, check=True)
    return any(
        ipaddress.ip_address(address) in ipaddress.ip_network(f"{info['local']}/{info['prefixlen']}", strict=False)
        for card in json.loads(out.stdout)
        for info in card.get("addr_info", [])
    )


def matches(pattern, value):
    return isinstance(value, str) and pattern.fullmatch(value) is not None


def parse(packet, sender):
    """The server in a packet, or raises Refused."""
    parts = packet.split(b" ", 2)
    if len(parts) != 3 or parts[0] != b"ups-wake1":
        raise Refused("not a registration")
    signature, body = parts[1], parts[2]
    if KEY:
        wanted = hmac.new(KEY, body, hashlib.sha256).hexdigest().encode()
        if not hmac.compare_digest(signature, wanted):
            raise Refused("not signed" if signature == b"-" else "signed with a different key")
    try:
        server = json.loads(body)
    except (ValueError, RecursionError):
        raise Refused("damaged") from None
    if not isinstance(server, dict):
        raise Refused("damaged")

    macs = server.get("macs")
    if not matches(ID, server.get("id")) or not matches(NAME, server.get("name")):
        raise Refused("bad id or name")
    if not isinstance(macs, list) or not 1 <= len(macs) <= MAX_MACS or not all(matches(MAC, mac) for mac in macs):
        raise Refused("bad MAC addresses")
    if server.get("host_mac") != "" and not matches(MAC, server.get("host_mac")):
        raise Refused("bad MAC addresses")
    # The address is signed too, so a copied packet can't change it
    if server.get("host") != sender:
        raise Refused("it was sent for another address")
    if KEY:
        sent = server.get("time")
        if not isinstance(sent, int) or abs(time.time() - sent) > MAX_AGE:
            raise Refused("the clocks are too far apart, or it's an old packet")
    if not is_local(sender):
        raise Refused("not from this network")
    return server


def load(server_id):
    """A saved server as a dictionary, empty if there is none."""
    try:
        with open(os.path.join(SERVERS, server_id)) as file:
            return dict(line.rstrip("\n").split("=", 1) for line in file if "=" in line)
    except FileNotFoundError:
        return {}


def save(server):
    new = {
        "name": server["name"],
        "host": server["host"],
        "host_mac": server["host_mac"],
        "macs": " ".join(sorted(set(server["macs"]))),
    }
    old = load(server["id"])
    summary = f"{new['name']} {new['host']} {new['macs']}"
    if new == old:
        audit(f"register no-change {summary}")
        return
    others = [name for name in os.listdir(SERVERS) if ID.fullmatch(name) and name != server["id"]]
    if not old and len(others) >= MAX_SERVERS:
        raise Refused(f"there are {MAX_SERVERS} servers already")

    # Never leave half a file, as the power may go at any time
    path = os.path.join(SERVERS, server["id"])
    with open(path + ".new", "w") as file:
        file.writelines(f"{key}={value}\n" for key, value in new.items())
        file.flush()
        os.fsync(file.fileno())
    os.replace(path + ".new", path)
    if old:
        changes = ", ".join(f"{key} from {old.get(key)} to {value}" for key, value in new.items() if old.get(key) != value)
        log(f"{new['name']} changed: {changes}")
        audit(f"register changed {summary} ({changes})")
    else:
        log(f"New server {new['name']} at {new['host']}, with {new['macs']}")
        audit(f"register new {summary}")

    # The same cards with a new ID are the same server, reinstalled
    for name in others:
        other = load(name)
        if set(other.get("macs", "").split()) <= set(server["macs"]):
            os.remove(os.path.join(SERVERS, name))
            log(f"Forgot {other.get('name')} ({name}), as {new['name']} has its network cards now")
            audit(f"register forgot {other.get('name')} {name}, {new['name']} has its network cards now")


def main():
    os.makedirs(SERVERS, exist_ok=True)
    refused = {}
    recent = {}
    refused_lines = RefusedLines()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("0.0.0.0", PORT))
        log(f"Listening on port {PORT}, " + ("only for signed packets" if KEY else "for any packet, as there is no UPS_WAKE_KEY"))
        audit("start ups-wake-listen")
        while True:
            packet, (sender, _) = sock.recvfrom(4096)
            refused_lines.next_hour()
            # A machine that is on the network twice, like with a cable and Wi-Fi,
            # gets every broadcast twice
            before, at = recent.get(sender, (b"", 0))
            if packet == before and time.monotonic() - at < 5:
                continue
            if len(recent) > 100:
                recent.clear()
            recent[sender] = (packet, time.monotonic())
            try:
                save(parse(packet, sender))
            except Refused as error:
                # Once an hour each, so it can't fill the log
                if len(refused) > 100:
                    refused.clear()
                if time.monotonic() - refused.get((sender, str(error)), -3600) >= 3600:
                    refused[(sender, str(error))] = time.monotonic()
                    log(f"Ignored a packet from {sender}: {error}")
                    refused_lines.add(sender, error)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                log(f"ERROR: {error}")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
