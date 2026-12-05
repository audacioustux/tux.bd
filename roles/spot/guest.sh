# Brings up this unit's devbox (../guest), at every start, with the name and
# identity user data left in /var/lib/spot. guest.service runs it, with
# COMPOSE_FILE (./compose.yaml) and CHECK (../guest/check.sh).
node=$(cat /var/lib/spot/node)
export COMPOSE_PROJECT_NAME="$node" GUEST_NODE="$node"
volumes=/var/lib/docker/volumes

docker compose build                 # the first start builds; later ones find it built
docker compose create --no-recreate  # the volumes, for what follows

# Placed once, as task NODE:token and task NODE:slots do on a guest.
token=$volumes/${node}_token/_data
if [ ! -s "$token/token" ]; then
  install -m 600 -o 65532 -g 65532 /var/lib/spot/tunnel-token "$token/token"
  chown 65532:65532 "$token"
fi
home=$volumes/${node}_home/_data
chown 1000:1000 "$home"
if [ ! -s "$home/.devbox/ssh_host_ed25519_key" ]; then
  install -d -m 700 -o 1000 -g 1000 "$home/.devbox"
  install -m 600 -o 1000 -g 1000 /var/lib/spot/devbox-host-key "$home/.devbox/ssh_host_ed25519_key"
fi
if [ ! -e "$home/.config/remote/slots" ]; then
  install -d -o 1000 -g 1000 "$home/.config" "$home/.config/remote"
  echo 8 > "$home/.config/remote/slots"  # one a core
  chown 1000:1000 "$home/.config/remote/slots"
fi

# The tunnel only once the devbox is proved isolated, as on every guest.
docker compose up --detach devbox proxy
"$CHECK"
docker compose up --detach cloudflared
