# shellcheck shell=bash
# Stops this machine once nothing has run or waited in it for IDLE minutes (15):
# a stopped unit costs its disk only. idle.timer runs it each minute; `remote`
# wakes the unit again when runs wait and no worker has room (../remote).
idle=$((${IDLE:-15} * 60))
busy=/run/spot/busy # in /run, so a start counts as busy
mkdir -p /run/spot
# AWS takes it back (reclaim.sh) and stops it itself: holding it is reclaim.sh's,
# and a run that came would have it served again.
[ ! -e /run/spot/reclaim ] || exit 0
[ -e "$busy" ] || touch "$busy"
node=$(cat /var/lib/spot/node)
slots=/var/lib/docker/volumes/${node}_home/_data/.config/remote/slots
held=/var/lib/spot/held # what slots said before a hold; guest.sh puts it back

answered=/run/spot/answered # when the devbox last answered
# Runs running or waiting. A devbox that does not answer runs nothing, so a
# broken unit stops too. One that answers late is busy, not broken: a machine
# its builds saturate can take longer than the timeout, and n7 was stopped
# under them (2026-12-08). Late counts as busy while it answered within the hour.
# The devbox is found as compose finds it, by its labels: a recreate cut short
# leaves it running under another name (<id>_n7-devbox-1), and n7 was held to
# stop with three runs going when this looked it up by name (2026-12-09).
runs() {
  local out rc=0 devbox
  devbox=$(docker ps --quiet --filter "label=com.docker.compose.project=$node" --filter label=com.docker.compose.service=devbox | head -n 1)
  out=$(timeout 30 docker exec --env HOME=/home/vscode --env SSH_ORIGINAL_COMMAND=room "${devbox:-$node-devbox-1}" remote-serve) || rc=$?
  if [ "$rc" = 0 ]; then
    touch "$answered"
    jq --exit-status '.running + .waiting' <<<"$out" 2>/dev/null || echo 0
  elif [ "$rc" = 124 ] && [ -e "$answered" ] && [ $(($(date +%s) - $(stat --format %Y "$answered"))) -lt 3600 ]; then
    echo late
  else
    echo 0
  fi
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
  [ ! -e /run/spot/reclaim ] || exit 0 # taken back meanwhile: it stays held
  if [ "$(runs)" != 0 ]; then
    cat "$held" > "$slots"
    rm -f "$held"
    touch "$busy"
    echo "a run came while stopping: serving again"
    exit 0
  fi
fi
echo "nothing has run or waited for $((idle / 60)) minutes: stopping"
# A group's machine ends instead, lowering the group's size (group.nix): one that
# powered off would be replaced.
[ -z "${SPOT_GROUP:-}" ] || exec spot-end
systemctl poweroff
