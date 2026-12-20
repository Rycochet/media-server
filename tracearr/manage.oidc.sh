#!/bin/bash

# Log in to Tracearr through tinyauth (OpenID Connect)
#
# Run with: ./manage.sh run tracearr oidc
#
# Makes a client ID and secret for Tracearr in tinyauth (saved in .env as
# TINYAUTH_TRACEARR_CLIENT_ID and TINYAUTH_TRACEARR_CLIENT_SECRET), turns on
# tinyauth/compose.tracearr.yaml and restarts tinyauth and Tracearr so they
# pick them up. Running it again restarts them with the same settings.
#
# Tracearr can't limit logins to a group, so tinyauth only lets users in the
# TRACEARR_OIDC_GROUP group ("emby_user" if it isn't set) reach Tracearr at
# all. That needs a login that sends groups, like lldap users through
# pocket-id. Tracearr only signs in users it already knows, matched by email or
# username, and single sign-on has to be turned on in its settings.

# shellcheck source=/dev/null
source "$MANAGE_SH"
cd "$(dirname "$MANAGE_SH")" || die "Could not find the repository."

[ -f "$ENV_FILE" ] || die "There is no $ENV_FILE file, run \"./manage.sh install\" first."
check_docker

container_running() {
    [ -n "$(docker ps -q --filter "name=^$1\$" --filter status=running 2>/dev/null)" ]
}

# Empty, "-" and "<...>" don't count as values
env_value() {
    local value
    value=$(env_get "$1") || value=""
    case "$value" in
    - | "<"*">") value="" ;;
    esac
    echo "$value"
}

container_running tinyauth || die "tinyauth isn't running, start it first."

domain=$(env_value DOMAIN)
[ -n "$domain" ] || die "DOMAIN isn't set in $ENV_FILE."
tinyauth_url="https://$(env_value TINYAUTH_SUBDOMAIN | sed 's/^$/tinyauth/').$domain"
group=$(env_value TRACEARR_OIDC_GROUP)
group=${group:-emby_user}

# The client ID and secret, made the same way as "tinyauth oidc create" does
client_id=$(env_value TINYAUTH_TRACEARR_CLIENT_ID)
if [ -z "$client_id" ]; then
    client_id=$(cat /proc/sys/kernel/random/uuid) || die "Could not make a client ID."
    env_set TINYAUTH_TRACEARR_CLIENT_ID "$client_id"
    echo "Saved a new client ID as TINYAUTH_TRACEARR_CLIENT_ID in $ENV_FILE."
fi
client_secret=$(env_value TINYAUTH_TRACEARR_CLIENT_SECRET)
if [ -z "$client_secret" ]; then
    client_secret="ta-$(random_secret 64)"
    env_set TINYAUTH_TRACEARR_CLIENT_SECRET "$client_secret"
    echo "Saved a new client secret as TINYAUTH_TRACEARR_CLIENT_SECRET in $ENV_FILE."
fi

set_services on tinyauth+tracearr
# Again in case it was already on, as only a change writes them
write_secrets || die "Could not write the secret files."

# Recreated so they pick up the client and its secret
echo "Restarting tinyauth and Tracearr..."
docker compose up -d --no-deps --force-recreate tinyauth tracearr || die "Could not restart tinyauth and Tracearr."
reachable=no
for _ in $(seq 1 30); do
    if docker exec tracearr curl -fsS -o /dev/null "$tinyauth_url/.well-known/openid-configuration" 2>/dev/null; then
        reachable=yes
        break
    fi
    sleep 2
done
[ "$reachable" = yes ] || warn "Tracearr can't read $tinyauth_url/.well-known/openid-configuration yet, check tinyauth's logs."

echo "Done. Now turn on single sign-on in Tracearr (Settings -> Access -> Sign-in)."
echo "Only users in the \"$group\" group can reach Tracearr, and they have to"
echo "already be Tracearr users with the same email or username."
