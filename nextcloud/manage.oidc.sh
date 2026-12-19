#!/bin/bash

# Log in to Nextcloud through tinyauth (OpenID Connect)
#
# Run with: ./manage.sh run nextcloud oidc
#
# Makes a client ID and secret for Nextcloud in tinyauth (saved in .env as
# TINYAUTH_NEXTCLOUD_CLIENT_ID and TINYAUTH_NEXTCLOUD_CLIENT_SECRET), turns on
# tinyauth/compose.nextcloud.yaml and restarts tinyauth so it knows the client,
# then installs Nextcloud's "OpenID Connect user backend" app (user_oidc) and
# points it at tinyauth. Running it again updates the settings in place.
#
# Users are named from tinyauth's preferred_username and created the first time
# they log in. Only users in the NEXTCLOUD_OIDC_GROUP group ("cloud" if it isn't
# set) can log in this way, so it needs a login that sends groups, like lldap
# users through pocket-id. The password login stays, so the local admin still
# works. Sync clients log in through the browser, WebDAV needs an app password.

# shellcheck source=/dev/null
source "$MANAGE_SH"
cd "$(dirname "$MANAGE_SH")" || die "Could not find the repository."

[ -f "$ENV_FILE" ] || die "There is no $ENV_FILE file, run \"./manage.sh install\" first."
check_docker

container_running() {
    [ -n "$(docker ps -q --filter "name=^$1\$" --filter status=running 2>/dev/null)" ]
}

occ() {
    docker exec -u www-data nextcloud php occ "$@"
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

container_running nextcloud || die "Nextcloud isn't running, start it first."
occ status 2>/dev/null | grep -q "installed: true" ||
    die "Nextcloud hasn't finished installing yet, run this again once it has."
container_running tinyauth || die "tinyauth isn't running, start it first."

domain=$(env_value DOMAIN)
[ -n "$domain" ] || die "DOMAIN isn't set in $ENV_FILE."
tinyauth_url="https://$(env_value TINYAUTH_SUBDOMAIN | sed 's/^$/tinyauth/').$domain"
group=$(env_value NEXTCLOUD_OIDC_GROUP)
group=${group:-cloud}
# Escaped for the regex, so the name has to match exactly
group_regex="/^$(printf '%s' "$group" | sed 's/[][\/.^$*+?(){}|-]/\\&/g')\$/"

# The client ID and secret, made the same way as "tinyauth oidc create" does
client_id=$(env_value TINYAUTH_NEXTCLOUD_CLIENT_ID)
if [ -z "$client_id" ]; then
    client_id=$(cat /proc/sys/kernel/random/uuid) || die "Could not make a client ID."
    env_set TINYAUTH_NEXTCLOUD_CLIENT_ID "$client_id"
    echo "Saved a new client ID as TINYAUTH_NEXTCLOUD_CLIENT_ID in $ENV_FILE."
fi
client_secret=$(env_value TINYAUTH_NEXTCLOUD_CLIENT_SECRET)
if [ -z "$client_secret" ]; then
    client_secret="ta-$(random_secret 64)"
    env_set TINYAUTH_NEXTCLOUD_CLIENT_SECRET "$client_secret"
    echo "Saved a new client secret as TINYAUTH_NEXTCLOUD_CLIENT_SECRET in $ENV_FILE."
fi

set_services on tinyauth+nextcloud
# Again in case it was already on, as only a change writes them
write_secrets || die "Could not write the secret files."

# Recreated so it picks up the client and its secret
echo "Restarting tinyauth..."
docker compose up -d --no-deps --force-recreate tinyauth || die "Could not restart tinyauth."
reachable=no
for _ in $(seq 1 30); do
    reachable=$(docker exec nextcloud php -r 'echo @file_get_contents($argv[1]) === false ? "no" : "yes";' "$tinyauth_url/.well-known/openid-configuration" 2>/dev/null)
    [ "$reachable" != yes ] || break
    sleep 2
done
[ "$reachable" = yes ] || die "Nextcloud can't read $tinyauth_url/.well-known/openid-configuration, check tinyauth's logs."

echo "Setting up Nextcloud..."
if ! occ app:list --output=json 2>/dev/null | grep -q '"user_oidc"'; then
    occ app:install user_oidc || die "Could not install the user_oidc app."
fi
occ app:enable user_oidc >/dev/null || die "Could not turn on the user_oidc app."

occ user_oidc:provider tinyauth \
    --clientid="$client_id" \
    --clientsecret="$client_secret" \
    --discoveryuri="$tinyauth_url/.well-known/openid-configuration" \
    --scope="openid email profile groups" \
    --unique-uid=0 \
    --mapping-uid=preferred_username \
    --mapping-display-name=name \
    --mapping-email=email \
    --group-provisioning=1 \
    --mapping-groups=groups \
    --group-whitelist-regex="$group_regex" \
    --group-restrict-login-to-whitelist=1 \
    >/dev/null || die "Could not set up the tinyauth provider in Nextcloud."

# Keep the password login next to the tinyauth button
occ config:app:set --type=string --value=1 user_oidc allow_multiple_user_backends >/dev/null ||
    warn "Could not keep the password login turned on."

echo "Done. The Nextcloud login page now has a button to log in with tinyauth,"
echo "for users in the \"$group\" group."
