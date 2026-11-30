#!/usr/bin/env bash
# Put the ssh-4 tunnel token in the `token` volume, which only cloudflared
# mounts. Nothing is shown and no file is left on the Mac. Paste the token, or
# the dashboard's whole install command.
set -euo pipefail
cd "$(dirname "$0")"
read -rsp "ssh-4 token (hidden): " line; echo
token=${line##* }
[[ $token =~ ^eyJ[A-Za-z0-9+/=_-]{60,}$ ]] || { echo "that does not look like a tunnel token; nothing written" >&2; exit 1; }
printf %s "$token" | docker run --rm -i --network none -v macbox_token:/token alpine:3.21 \
  sh -c 'umask 077; cat > /token/token; chown 65532:65532 /token /token/token'
docker compose up -d cloudflared
