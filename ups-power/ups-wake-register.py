#!/usr/bin/env python3
"""Tells the machine with the UPS how to wake this server.

Broadcasts one packet with this server's name, address and the MAC addresses of
its wired network cards, which ups-wake-listen.py on the machine with the UPS
saves for ups-wake.sh. Run by ups-power.sh, or by hand to try it:

  ups-wake-register.py [show]

"show" prints what it would send, without sending it.

Settings, from the environment (ups-power.sh takes them from .env):
  UPS_POWER_WAKE_TO    Where to send it (default 255.255.255.255)
  UPS_POWER_WAKE_KEY   Signs the packet, the same as UPS_WAKE_KEY over there
  UPS_POWER_WAKE_PORT  The UDP port (default 3494)

The packet is "ups-wake1 <signature> <json>". The signature is the HMAC-SHA256
of the json, or "-" without a key.
"""

import hashlib
import hmac
import json
import os
import re
import socket
import subprocess
import sys
import time

NET = "/sys/class/net"


def read(path):
    try:
        with open(path) as file:
            return file.read().strip()
    except OSError:
        return ""


def server_id():
    """Stays the same when the hardware changes. The machine ID itself is meant
    to be kept private, so it's only used to make this one."""
    machine = read("/etc/machine-id")
    if not machine:
        sys.exit("There is no /etc/machine-id")
    return hmac.new(machine.encode(), b"ups-wake", hashlib.sha256).hexdigest()[:16]


def wired_macs():
    """The physical wired cards, so not Docker's, bridges or Wi-Fi."""
    macs = set()
    for name in os.listdir(NET):
        card = f"{NET}/{name}"
        if not os.path.exists(f"{card}/device") or read(f"{card}/type") != "1":
            continue
        if os.path.exists(f"{card}/wireless") or os.path.exists(f"{card}/phy80211"):
            continue
        mac = read(f"{card}/address").lower()
        if re.fullmatch(r"([0-9a-f]{2}:){5}[0-9a-f]{2}", mac) and mac != "00:00:00:00:00:00":
            macs.add(mac)
    return sorted(macs)


def mac_of(address):
    """The MAC address that answers for our address, as a bridge has its own."""
    # Not "ip -4", as that leaves out the MAC addresses
    out = subprocess.run(["ip", "-j", "addr"], capture_output=True, text=True, timeout=5, check=True)
    for card in json.loads(out.stdout):
        if any(info.get("local") == address for info in card.get("addr_info", [])):
            return card.get("address", "").lower()
    return ""


def main():
    to = os.environ.get("UPS_POWER_WAKE_TO") or "255.255.255.255"
    port = int(os.environ.get("UPS_POWER_WAKE_PORT") or 3494)
    key = os.environ.get("UPS_POWER_WAKE_KEY") or ""

    macs = wired_macs()
    if not macs:
        sys.exit("No wired network cards found")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.connect((to, port))
        host = sock.getsockname()[0]
        body = json.dumps({
            "id": server_id(),
            "name": socket.gethostname().split(".")[0],
            "host": host,
            "host_mac": mac_of(host),
            "macs": macs,
            "time": int(time.time()),
        }).encode()
        if sys.argv[1:] == ["show"]:
            print(f"{body.decode()} to {to}, {'signed' if key else 'not signed'}")
            return
        signature = hmac.new(key.encode(), body, hashlib.sha256).hexdigest() if key else "-"
        sock.send(b"ups-wake1 " + signature.encode() + b" " + body)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
