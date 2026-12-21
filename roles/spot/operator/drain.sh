# shellcheck shell=bash
set -euo pipefail
systemctl stop idle.timer idle.service
jq() { nix shell nixpkgs#jq --command jq "$@"; } # not on the host's own path
node=$(cat /var/lib/spot/node)
home=/var/lib/docker/volumes/${node}_home/_data
slots=$home/.config/remote/slots
if [ -d "${slots%/*}" ] && [ ! -s /var/lib/spot/held ]; then
  was=$(cat "$slots" 2>/dev/null) || was=
  [ "${was:-0}" != 0 ] || was=8
  echo "$was" > /var/lib/spot/held
fi
[ ! -d "${slots%/*}" ] || echo 0 > "$slots"
# Until nothing runs or waits there; a devbox that cannot say for five minutes is
# taken as drained (what still runs ends with 69, for `remote --again`).
mute=0
while [ "$mute" -lt 10 ]; do
  devbox=$(docker ps --quiet --filter "label=com.docker.compose.project=$node" --filter label=com.docker.compose.service=devbox)
  [ -n "$devbox" ] || break
  n=$(docker exec --env HOME=/home/vscode --env SSH_ORIGINAL_COMMAND=room "${devbox%%$'\n'*}" remote-serve | jq -e '.running + .waiting') || n=
  case $n in
  0) break ;;
  '' | *[!0-9]*) mute=$((mute + 1)) ;;
  *) mute=0; echo "  $n running or waiting" ;;
  esac
  sleep 30
done
