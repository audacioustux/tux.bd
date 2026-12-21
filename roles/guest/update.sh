#!/bin/sh
# Swap in a new devbox without cutting a run off. Run in the node's folder, after
# a git pull:  ../../roles/guest/update.sh n4      (task n4:update does this)
#
# The new devbox builds while the old one serves. Then the old one is held
# (slots 0): nothing new starts, and what runs ends as it would. Once nothing
# runs, the new one takes its place, and gets the slots back if it passes the
# check. Runs still waiting then end 69, no verdict, and their callers send
# them again.
set -eu
node=$1
file=/home/vscode/.config/remote/slots
devbox() { docker compose exec -T devbox sh -c "$1"; }

slots=$(devbox "cat $file 2>/dev/null || echo 1") || {
  echo "$node is not running: task $node:up starts it"
  exit 1
}
if [ "$slots" = 0 ]; then
  echo "$node is held already (slots 0): task $node:slots -- N says what it should have, then update"
  exit 1
fi
docker compose build devbox proxy

devbox "mkdir -p ${file%/*} && echo 0 > $file"
trap 'devbox "echo $slots > $file" && echo "stopped before the swap: $node serves again, slots $slots"' EXIT
trap 'exit 130' INT TERM HUP
echo "$node held: nothing new starts. Waiting for what runs to end."
last=
while n=$(devbox 'HOME=/home/vscode SSH_ORIGINAL_COMMAND=room remote-serve | jq .running') && [ "$n" != 0 ]; do
  [ "$n" = "$last" ] || echo "$(date +%H:%M) $n running"
  last=$n
  sleep 15
done
trap - EXIT INT TERM HUP

docker compose up --detach devbox proxy
"$(dirname "$0")/check.sh" || { echo "$node stays held: once it is fixed, task $node:slots -- $slots"; exit 1; }
devbox "echo $slots > $file"
echo "$node updated, slots $slots"
