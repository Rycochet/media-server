#!/bin/sh

# Resolve the hostnames in an OpenVPN config file for gluetun, which only
# accepts IP addresses for "remote" with VPN_SERVICE_PROVIDER=custom.
#
# It runs as the container's entrypoint. It reads $RESOLVE_OVPN_SOURCE and
# writes a copy to $OPENVPN_CUSTOM_CONFIG, where each "remote <hostname> <port>"
# line becomes one "remote <ip> <port>" line for every IPv4 address of that
# hostname. Then it starts gluetun. The hostnames are looked up again every time
# the container starts, so a provider's own .ovpn files work without editing,
# and changing server is just changing RESOLVE_OVPN_SOURCE.
#
# Example, in compose.override.yaml:
#
#   services:
#     x-vpn-example:
#       extends:
#         file: ./vpn/compose.yaml
#         service: "vpn"
#       container_name: x-vpn-example
#       entrypoint: ["/bin/sh", "/resolve-ovpn.sh"]
#       environment: !override
#         VPN_SERVICE_PROVIDER: "custom"
#         VPN_TYPE: "openvpn"
#         RESOLVE_OVPN_SOURCE: "/gluetun/ovpn/norway.ovpn"
#         OPENVPN_CUSTOM_CONFIG: "/tmp/custom.ovpn"
#         OPENVPN_USER: "..."
#         OPENVPN_PASSWORD: "..."
#       volumes:
#         - "./vpn/resolve-ovpn.sh:/resolve-ovpn.sh:ro"
#         - "./x-vpn-example/ovpn:/gluetun/ovpn:ro" # The provider's .ovpn files
#
# Optional:
#
#   RESOLVE_OVPN_TUN_MTU: "1400"
#     Sets "tun-mtu" and ignores the one the server pushes. Use it when the
#     network can't carry 1500 byte packets to the VPN server: the logs show
#     "EMSGSIZE" and the healthcheck fails. Set OPENVPN_MSSFIX (like "1360") too.
#
# To see the config it would write, without starting gluetun:
#
#   docker exec <container> sh /resolve-ovpn.sh --print

set -eu
set -f # Don't expand "*" when splitting lines into words

source="${RESOLVE_OVPN_SOURCE:?Set RESOLVE_OVPN_SOURCE to the .ovpn file to resolve}"
target="${OPENVPN_CUSTOM_CONFIG:?Set OPENVPN_CUSTOM_CONFIG to where the resolved .ovpn file goes}"
tun_mtu="${RESOLVE_OVPN_TUN_MTU:-}"

log() {
    echo "[resolve-ovpn] $*" >&2
}

# IPv4 addresses, and anything with a ":" (an IPv6 address), are left alone
is_ip() {
    case "$1" in
        *:*) return 0 ;;
        *[!0-9.]* | "") return 1 ;;
        *) return 0 ;;
    esac
}

resolve() {
    tr -d '\r' <"$source" | while IFS= read -r line || [ -n "$line" ]; do
        # shellcheck disable=SC2086 # Split the line into words on purpose
        set -- $line
        if [ "${1:-}" = "remote" ] && [ -n "${2:-}" ] && ! is_ip "$2"; then
            host="$2"
            shift 2
            ips="$(getent ahostsv4 "$host" | awk '{ print $1 }' | sort -u)"
            if [ -z "$ips" ]; then
                log "could not resolve $host, skipping it"
                continue
            fi
            for ip in $ips; do
                echo "remote $ip${*:+ $*}"
            done
        elif [ -n "$tun_mtu" ] && { [ "${1:-}" = "tun-mtu" ] || [ "$line" = 'pull-filter ignore "tun-mtu"' ]; }; then
            continue # Replaced below
        else
            printf '%s\n' "$line"
        fi
    done
    if [ -n "$tun_mtu" ]; then
        echo "tun-mtu $tun_mtu"
        echo 'pull-filter ignore "tun-mtu"'
    fi
}

# Drop repeated "remote" lines, like a hostname that resolves to an IP already listed
config="$(resolve | awk '!/^remote[ \t]/ || !seen[$0]++')"

if ! printf '%s\n' "$config" | grep -q '^remote[[:space:]]'; then
    log "no remote servers left in $source"
    exit 1
fi

if [ "${1:-}" = "--print" ]; then
    printf '%s\n' "$config"
    exit 0
fi

printf '%s\n' "$config" | grep '^remote[[:space:]]' | while IFS= read -r line; do
    log "$line"
done
printf '%s\n' "$config" >"$target"

exec /gluetun-entrypoint "$@"
