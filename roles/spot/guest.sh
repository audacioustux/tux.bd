# shellcheck shell=bash
# Brings up this unit's devbox (../guest) at every start, with the name and
# identity user data left in /var/lib/spot; with "stop", at shutdown, takes its
# tunnel down first. guest.service runs it, with COMPOSE_FILE (./compose.yaml)
# and CHECK (../guest/check.sh).
node=$(cat /var/lib/spot/node)
export COMPOSE_PROJECT_NAME="$node" GUEST_NODE="$node"
# This unit's lanes (lanes.json): containers beside the devbox, each the compose
# profile and service of its name.
mapfile -t lanes < <(jq -r --arg n "$node" '.[$n] // {} | keys[]' "${COMPOSE_FILE%/*}/lanes.json")
COMPOSE_PROFILES=$(IFS=,; echo "${lanes[*]}")
export COMPOSE_PROFILES
volumes=/var/lib/docker/volumes
home=$volumes/${node}_home/_data

slots=$home/.config/remote/slots
held=/var/lib/spot/held
# idle.sh held it to stop: serve as before. First, so a start that fails below
# cannot leave it held.
unhold() {
  rm -f "$home/.local/state/remote/reclaim" # reclaim.sh's, from the stop before
  [ -s "$held" ] && [ -d "${slots%/*}" ] || return 0
  cp "$held" "$slots"
  chown 1000:1000 "$slots"
  rm -f "$held"
}

# Nothing reaches the devbox until it is the one this system builds and it is
# checked: a run that started on the old one would end when it is replaced.
# Stopped, the tunnel also stays down when Docker starts again with the machine.
docker compose stop cloudflared
[ "${1:-}" != stop ] || exit 0
unhold

docker compose build                 # the first start builds; later ones find it built
docker compose create --no-recreate  # the volumes, for what follows
# A lane no longer listed goes: Docker would start it again with the machine.
for lane in $(COMPOSE_PROFILES='*' docker compose config --profiles); do
  [[ " ${lanes[*]} " == *" $lane "* ]] || COMPOSE_PROFILES='*' docker compose rm --stop --force "$lane"
done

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
install -d -o 1000 -g 1000 "$home/.config" "${slots%/*}"
unhold
if [ ! -e "$slots" ]; then
  echo 8 > "$slots" # one a core
  chown 1000:1000 "$slots"
fi

docker compose up --detach devbox proxy "${lanes[@]}"
# The lanes' addresses, for the check: the isolated networks have no host gateway, so a
# subnet's first address goes to whichever container connects first, a lane's too when
# Docker starts them all again with the machine (n7, 2026-12-08 after a spot reclaim).
GUEST_TAKEN=$(for lane in "${lanes[@]}"; do
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$(docker compose ps -q "$lane")"
done)
export GUEST_TAKEN
"$CHECK" || { sleep 30 && "$CHECK"; } # once more, for a passing hiccup on the way out
docker compose up --detach cloudflared

# What this build replaced. The build cache stays, so the next build is quick,
# but only its newest 4 GB: a month of it filled n8's disk (11 GB, 2026-12-10).
docker image prune --force
docker builder prune --force --max-used-space 4GB
