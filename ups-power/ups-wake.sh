#!/bin/bash

# Wakes the servers with Wake-on-LAN once the power is back after an outage.
# Runs on the machine the UPS is plugged into (like a Raspberry Pi running the
# NUT server), which has to stay up when the servers hibernate - see
# ups-wake.service for how to install it.
#
# Servers register themselves when ups-wake-listen.py is running too, which
# saves their MAC addresses for this. One server can also be set by hand, which
# is only used until it registers.
#
# Settings, in /etc/default/ups-wake or the environment:
#   UPS_WAKE_MAC       A server's network card, like 08:bf:b8:04:ff:b0
#   UPS_WAKE_HOST      That server's address, to see if it is awake
#   UPS_WAKE_UPS       The UPS to read (default ups@localhost)
#   UPS_WAKE_AFTER     Seconds of mains power before waking them (default 300)
#   UPS_WAKE_RETRY     Seconds between wakes while one doesn't answer (default 60)
#   UPS_WAKE_INTERVAL  Seconds between UPS readings (default 10)
#   UPS_WAKE_BROADCAST Where to send the packet (default 255.255.255.255)
#
# It only wakes a server after an outage (the UPS was on battery since the
# server was last seen), so a server shut down on purpose stays off. The
# network may take a while to come back too, so it keeps trying until the
# server answers ping.

set -uo pipefail

[ ! -f /etc/default/ups-wake ] || . /etc/default/ups-wake

MAC=${UPS_WAKE_MAC:-}
HOST=${UPS_WAKE_HOST:-}
UPS=${UPS_WAKE_UPS:-ups@localhost}
AFTER=${UPS_WAKE_AFTER:-300}
RETRY=${UPS_WAKE_RETRY:-60}
INTERVAL=${UPS_WAKE_INTERVAL:-10}
BROADCAST=${UPS_WAKE_BROADCAST:-255.255.255.255}
STATE=${UPS_WAKE_STATE:-/var/lib/ups-wake}

log() {
    echo "$(date '+%F %T') $*"
}

ONE_MAC='([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}'
IS_MAC="^$ONE_MAC\$"
IS_MACS="^$ONE_MAC( $ONE_MAC)*\$"
if [ -n "$MAC$HOST" ]; then
    [[ "$MAC" =~ $IS_MAC ]] || { log "ERROR: UPS_WAKE_MAC must be a MAC address like 08:bf:b8:04:ff:b0" && exit 1; }
    [ -n "$HOST" ] || { log "ERROR: UPS_WAKE_HOST must be the server's address" && exit 1; }
fi
for name in AFTER RETRY INTERVAL; do
    [[ "${!name}" =~ ^[1-9][0-9]*$ ]] || { log "ERROR: UPS_WAKE_$name must be a whole number of seconds" && exit 1; }
done

# Read the servers to wake, by their ID. The one set by hand is "manual", and
# left out once it has registered itself.
declare -A NAMES HOSTS MACS HOST_MACS
read_servers() {
    local file id key value name host macs host_mac registered=0
    NAMES=() HOSTS=() MACS=() HOST_MACS=()
    for file in "$STATE"/servers/*; do
        id=${file##*/}
        [[ "$id" =~ ^[0-9a-f]{16}$ ]] || continue
        name="" host="" macs="" host_mac=""
        while IFS='=' read -r key value; do
            case "$key" in
            name) name=$value ;;
            host) host=$value ;;
            macs) macs=$value ;;
            host_mac) host_mac=$value ;;
            esac
        done <"$file"
        [[ "$host" =~ ^[0-9.]+$ ]] && [[ "$macs" =~ $IS_MACS ]] || continue
        NAMES[$id]=${name:-$host}
        HOSTS[$id]=$host
        MACS[$id]=$macs
        HOST_MACS[$id]=$host_mac
        if [ "$host" = "$HOST" ] || [[ " $macs " == *" ${MAC,,} "* ]]; then
            registered=1
        fi
    done
    if [ -n "$MAC" ] && [ "$registered" -eq 0 ]; then
        NAMES[manual]=$HOST
        HOSTS[manual]=$HOST
        MACS[manual]=$MAC
        HOST_MACS[manual]=""
    fi
}

# If a server answers ping. Something else may have taken its address while it
# is off, so for a registered one the answer has to come from its MAC address.
# Sets TAKEN_BY when it doesn't.
awake() {
    local id=$1 dev found
    TAKEN_BY=""
    ping -c 1 -W 2 "${HOSTS[$id]}" >/dev/null 2>&1 || return 1
    [ "$id" != manual ] || return 0
    dev=$(ip -4 route get "${HOSTS[$id]}" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ -n "$dev" ] || return 0
    found=$(ip -4 neigh show to "${HOSTS[$id]}" dev "$dev" 2>/dev/null | sed -n 's/.*lladdr \([^ ]*\).*/\1/p')
    # It isn't known when it is behind a router
    [ -n "$found" ] || return 0
    [[ " ${MACS[$id]} ${HOST_MACS[$id]} " != *" $found "* ]] || return 0
    TAKEN_BY=$found
    return 1
}

# The magic packet: 6 x FF then the MAC 16 times, by whatever tool there is
send_wake() {
    if command -v wakeonlan >/dev/null; then
        wakeonlan -i "$BROADCAST" "$1" >/dev/null
    elif command -v etherwake >/dev/null; then
        etherwake "$1"
    elif command -v python3 >/dev/null; then
        python3 - "$1" "$BROADCAST" <<'EOF'
import socket, sys
mac = bytes.fromhex(sys.argv[1].replace(':', ''))
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.sendto(b'\xff' * 6 + mac * 16, (sys.argv[2], 9))
EOF
    else
        log "ERROR: install wakeonlan, etherwake or python3 to send the wake packet"
        return 1
    fi
}

# Kept on disk, so it still knows about the outage if it restarts. Each server
# is done with once it has been seen, so shutting it down again while another
# is still being woken leaves it off.
mkdir -p "$STATE"
outage() { [ -f "$STATE/outage" ]; }
seen() { [ -f "$STATE/awake-$1" ]; }

declare -A LAST_WAKE
wake_servers() {
    local now=$1 since=$2 id mac waiting=0
    for id in "${!NAMES[@]}"; do
        ! seen "$id" || continue
        if awake "$id"; then
            log "${NAMES[$id]} is awake"
            touch "$STATE/awake-$id"
            continue
        fi
        waiting=1
        [ $((now - ${LAST_WAKE[$id]:-0})) -ge "$RETRY" ] || continue
        log "On mains for $((now - since))s, waking ${NAMES[$id]}${TAKEN_BY:+ (something else, $TAKEN_BY, is using ${HOSTS[$id]})}"
        for mac in ${MACS[$id]}; do
            send_wake "$mac"
        done
        LAST_WAKE[$id]=$now
    done
    [ "$waiting" -eq 1 ] || rm -f "$STATE/outage" "$STATE"/awake-*
}

# Log the servers, when they are different from last time
LISTED=none
log_servers() {
    local id list=""
    for id in "${!NAMES[@]}"; do
        list+=", ${NAMES[$id]} at ${HOSTS[$id]} (${MACS[$id]})"
    done
    [ "$list" != "$LISTED" ] || return 0
    LISTED=$list
    list=${list#, }
    log "Servers to wake: ${list:-none yet, waiting for one to register}"
}

trap 'log "Stopping"; exit 0' TERM INT
log "Watching $UPS, waking servers after ${AFTER}s of mains following an outage"
mains_since=0
while true; do
    now=$(date +%s)
    read_servers
    log_servers
    status=$(upsc "$UPS" ups.status 2>/dev/null)
    if [[ " $status " == *" OB "* ]]; then
        outage || log "On battery, the servers will be woken once the power is back"
        touch "$STATE/outage"
        rm -f "$STATE"/awake-*
        mains_since=0
    elif [[ " $status " == *" OL "* ]]; then
        [ "$mains_since" -gt 0 ] || mains_since=$now
        if outage && [ $((now - mains_since)) -ge "$AFTER" ]; then
            wake_servers "$now" "$mains_since"
        fi
    elif [ -z "$status" ]; then
        log "Can't read $UPS"
    fi
    sleep "$INTERVAL" &
    wait $!
done
