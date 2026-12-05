# Stops this machine once nothing has run or waited in it for IDLE minutes (15):
# a stopped unit costs its disk only. idle.timer runs it each minute; `remote`
# wakes the unit again when runs wait and no worker has room (../remote).
idle=$((${IDLE:-15} * 60))
busy=/run/spot/busy # in /run, so a start counts as busy
mkdir -p /run/spot
[ -e $busy ] || touch $busy

# Still building its devbox (the first start): busy.
if [ "$(systemctl show --property ActiveState --value guest.service)" = activating ]; then
  touch $busy
  exit 0
fi
# A devbox that does not answer runs nothing: a broken unit stops too.
node=$(cat /var/lib/spot/node)
room=$(timeout 30 docker exec --env HOME=/home/vscode --env SSH_ORIGINAL_COMMAND=room "$node-devbox-1" remote-serve) || room='{}'
if [ "$(echo "$room" | jq '(.running // 0) + (.waiting // 0)')" != 0 ]; then
  touch $busy
  exit 0
fi
if [ $(($(date +%s) - $(stat --format %Y $busy))) -ge $idle ]; then
  echo "nothing has run or waited for $((idle / 60)) minutes: stopping"
  systemctl poweroff
fi
