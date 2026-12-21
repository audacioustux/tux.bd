# shellcheck shell=sh
# Sourced by spot.sh.

# Into the developer's home: stdin to FILE, with MODE, whole or not at all.
put() {
  sudo -u "$user" sh -c 'umask 077 && mkdir -p "${1%/*}" && cat > "$1.new" && chmod "$2" "$1.new" && mv "$1.new" "$1"' put "$1" "$2"
}

# The developer's service that keeps NAME's ssh on 127.0.0.1:PORT, through Cloudflare.
forward() {
  service=$(jq -Rrs --arg name "$1" --arg hostname "$2" --arg port "$3" '
    gsub("@name@"; $name) | gsub("@hostname@"; $hostname) | gsub("@port@"; $port)
  ' "${here:?}/operator/forward.service")
  printf '%s\n' "$service" | put "$home/.config/systemd/user/remote-$1.service" 644
}

unit() {
  echo "$out" | jq -r --arg n "$name" ".units.value[\$n].$1"
}

known() {
  {
    sudo -u "$user" grep -v "^$1 " "$remote/known_hosts" || true
    echo "$1 $host_key"
  } | put "$remote/known_hosts" 644
}

place() {
  user=dev # whose `remote` uses the units
  home=$(getent passwd "$user" | cut -d: -f6)
  remote=$home/.local/share/remote
  sudo -u "$user" test -s "$remote/address" || die "$user has no $remote/address: set up remote first (../remote)"
  out=$(tf output -json) # holds secrets: never shown
  region=$(echo "$out" | jq -r .region.value)
  echo "$out" | jq -r '.pool_access.value | "TUNNEL_SERVICE_TOKEN_ID=\(.id)\nTUNNEL_SERVICE_TOKEN_SECRET=\(.secret)"' | put "$home/.ssh/pool-access.env" 600
  echo "$out" | jq -r '.wake_key.value | "AWS_ACCESS_KEY_ID=\(.id)\nAWS_SECRET_ACCESS_KEY=\(.secret)"' | put "$remote/wake.env" 600
  names=$(echo "$out" | jq -er '.units.value | keys[]') || die "no units in the state: apply first"

  for name in $names; do
    host_key=$(unit host_key)
    port=$((2200 + ${name#n}))
    first=
    sudo -u "$user" test -e "$home/.config/systemd/user/remote-$name.service" || first=1
    forward "$name" "$(unit hostname)" "$port"

    target=$(unit group)
    if [ "$target" != null ]; then
      template="wake-group.sh"
    else
      template="wake-instance.sh"
      target=$(unit instance)
    fi
    wake=$(jq -Rrs --arg name "$name" --arg region "$region" --arg target "$target" '
      gsub("@name@"; $name) | gsub("@region@"; $region) | gsub("@target@"; $target)
    ' "$here/operator/$template")
    printf '%s\n' "$wake" | put "$remote/wake/$name" 755
    known "$name"

    # Into the workers every project uses, once: which serve them after that is
    # the developer's to change, and a placement again keeps it.
    if [ -n "$first" ] && ! sudo -u "$user" grep -q "^$name " "$remote/address"; then
      { sudo -u "$user" awk 1 "$remote/address"; echo "$name vscode@127.0.0.1 $port"; } | put "$remote/address" 644
    fi

    services=remote-$name.service
    # Its lanes (../lanes.json): each its own name and port, with the unit's host key
    # and wake. In no list of workers here: a project that uses one names it in a
    # folder of its own (../../remote, REMOTE_HOME).
    for lane in $(unit 'lanes // {} | keys[]'); do
      lane_port=$(echo "$out" | jq -r --arg n "$name" --arg l "$lane" '.units.value[$n].lanes[$l].port')
      hostname=$(echo "$out" | jq -r --arg n "$name" --arg l "$lane" '.units.value[$n].lanes[$l].hostname')
      forward "$name-$lane" "$hostname" "$lane_port"
      sudo -u "$user" ln -sfn "$name" "$remote/wake/$name-$lane"
      known "$name-$lane"
      services="$services remote-$name-$lane.service"
      echo "$name-$lane: on 127.0.0.1:$lane_port for $user, as: $name-$lane vscode@127.0.0.1 $lane_port"
    done
    sudo systemctl --user --machine "$user@" daemon-reload
    # shellcheck disable=SC2086 # one word a service
    sudo systemctl --user --machine "$user@" enable --now $services
    echo "$name: on 127.0.0.1:$port for $user, woken by $remote/wake/$name"
  done
  echo "remote --status (as $user) lists them: asleep until runs wait with no room elsewhere"
}
