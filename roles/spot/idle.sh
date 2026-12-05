# shellcheck shell=bash
# Stops this machine once nothing has run or waited in it for IDLE minutes (15):
# a stopped unit costs its disk only. idle.timer runs it each minute; `remote`
# wakes the unit again when runs wait and no worker has room (../remote).
idle=$((${IDLE:-15} * 60))
busy=/run/spot/busy # in /run, so a start counts as busy
mkdir -p /run/spot
[ -e "$busy" ] || touch "$busy"
node=$(cat /var/lib/spot/node)
slots=/var/lib/docker/volumes/${node}_home/_data/.config/remote/slots
held=/var/lib/spot/held # what slots said before a hold; guest.sh puts it back

# Runs running or waiting. A devbox that does not answer runs nothing, so a
# broken unit stops too.
runs() {
  timeout 30 docker exec --env HOME=/home/vscode --env SSH_ORIGINAL_COMMAND=room "$node-devbox-1" remote-serve |
    jq --exit-status '.running + .waiting' 2>/dev/null || echo 0
}

# Still building its devbox (the first start): busy.
if [ "$(systemctl show --property ActiveState --value guest.service)" = activating ] || [ "$(runs)" != 0 ]; then
  touch "$busy"
  exit 0
fi
[ $(($(date +%s) - $(stat --format %Y "$busy"))) -ge "$idle" ] || exit 0

# Idle long enough. Hold it (slots 0: what arrives now waits, and is seen),
# give a run that was being sent the time to arrive, then look again. A unit
# whose devbox was never made has nothing to hold, and stops all the same.
if [ -d "${slots%/*}" ]; then
  if [ ! -s "$held" ]; then # a hold not yet undone keeps what was before it
    was=$(cat "$slots" 2>/dev/null) || was=
    [ "${was:-0}" != 0 ] || was=8
    echo "$was" > "$held"
  fi
  echo 0 > "$slots" || true
  sleep 120
  if [ "$(runs)" != 0 ]; then
    cat "$held" > "$slots"
    rm -f "$held"
    touch "$busy"
    echo "a run came while stopping: serving again"
    exit 0
  fi
fi
echo "nothing has run or waited for $((idle / 60)) minutes: stopping"
systemctl poweroff
