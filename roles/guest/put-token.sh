#!/usr/bin/env bash
# Put a node's tunnel token in its `token` volume, which only cloudflared
# mounts. Nothing is shown and no file is left on the host. Paste the token, or
# the dashboard's whole install command. In the node's folder:
#   put-token.sh NODE TUNNEL        (task n4:token is put-token.sh n4 ssh-4)
set -euo pipefail
node=${1:?the node, such as n4} tunnel=${2:?its tunnel, such as ssh-4}
read -rsp "$tunnel token (hidden): " line; echo
token=${line##* }
[[ $token =~ ^eyJ[A-Za-z0-9+/=_-]{60,}$ ]] || { echo "that does not look like a tunnel token; nothing written" >&2; exit 1; }
printf %s "$token" | docker run --rm -i --network none -v "${node}_token:/token" alpine:3.21 \
  sh -c 'umask 077; cat > /token/token; chown 65532:65532 /token /token/token'
docker compose up -d cloudflared
