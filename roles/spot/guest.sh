# shellcheck shell=bash
# Brings up this unit's devbox (../guest) at every start, with the name and
# identity user data left in /var/lib/spot; with "stop", at shutdown, takes its
# tunnel down first. guest.service runs it, with COMPOSE_FILE (./compose.yaml)
# and CHECK (../guest/check.sh).
node=$(cat /var/lib/spot/node)
export COMPOSE_PROJECT_NAME="$node" GUEST_NODE="$node"
volumes=/var/lib/docker/volumes
home=$volumes/${node}_home/_data

# Nothing reaches the devbox until it is the one this system builds and it is
# checked: a run that started on the old one would end when it is replaced.
# Stopped, the tunnel also stays down when Docker starts again with the machine.
docker compose stop cloudflared
[ "${1:-}" != stop ] || exit 0

docker compose build                 # the first start builds; later ones find it built
docker compose create --no-recreate  # the volumes, for what follows

# Placed once, as task NODE:token and task NODE:slots do on a guest.
token=$volumes/${node}_token/_data
if [ ! -s "$token/token" ]; then
  install -m 600 -o 65532 -g 65532 /var/lib/spot/tunnel-token "$token/token"
  chown 65532:65532 "$token"
fi
chown 1000:1000 "$home"
if [ ! -s "$home/.devbox/ssh_host_ed25519_key" ]; then
  install -d -m 700 -o 1000 -g 1000 "$home/.devbox"
  install -m 600 -o 1000 -g 1000 /var/lib/spot/devbox-host-key "$home/.devbox/ssh_host_ed25519_key"
fi
slots=$home/.config/remote/slots
install -d -o 1000 -g 1000 "$home/.config" "${slots%/*}"
if [ -s /var/lib/spot/held ]; then # idle.sh held it to stop: serve as before
  cp /var/lib/spot/held "$slots"
  rm -f /var/lib/spot/held
elif [ ! -e "$slots" ]; then
  echo 8 > "$slots" # one a core
fi
chown 1000:1000 "$slots"

docker compose up --detach devbox proxy
"$CHECK"
docker compose up --detach cloudflared

# What this build replaced; the build cache stays, so the next build is quick.
docker image prune --force
docker builder prune --force --filter until=720h
