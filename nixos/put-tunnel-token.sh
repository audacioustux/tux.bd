#!/usr/bin/env bash
# Place a Cloudflare tunnel's token on this host and start its connector.
#   sudo ./put-tunnel-token.sh ssh-3
# Paste the token, or the dashboard's whole install command; nothing is shown.
set -euo pipefail
name=${1:?tunnel name, as in tux.cloudflared.extraTunnels}
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
read -rsp "$name token (hidden): " line; echo
token=${line##* }
[[ $token =~ ^eyJ[A-Za-z0-9+/=_-]{60,}$ ]] || { echo "that does not look like a tunnel token; nothing written" >&2; exit 1; }
umask 077
printf %s "$token" > "/persist/cloudflared/$name.token"
systemctl restart "cloudflared-$name"
sleep 5
systemctl is-active "cloudflared-$name"
