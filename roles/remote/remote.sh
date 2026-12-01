#!/usr/bin/env bash
# remote [-t SECONDS] COMMAND [ARGUMENT...]
# Runs a command on another machine, in a copy of this repository's files:
# tracked ones, and new ones that are not ignored (never .env files). Output
# and exit code come back; files it makes do not. 69: cannot reach the machine.
set -euo pipefail
home=${REMOTE_HOME:-$HOME/.local/share/remote} # key, known_hosts, address, PROJECT.sh
seconds=3600
[ "${1:-}" = -t ] && { seconds=${2:?}; shift 2; }
case ${1:-} in -h | --help) sed -n "2,5s/^# //p" "$0"; exit 0 ;; "" | -*) sed -n "2,5s/^# //p" "$0" >&2; exit 64 ;; esac

top=$(git rev-parse --show-toplevel)
cd "$top"
project=$(basename "$(git config remote.origin.url || echo "$top")" .git | tr 'A-Z ' 'a-z-')
prologue=$home/$project.sh
[ -r "$prologue" ] || { echo "remote: $prologue is missing: it says how this project runs there" >&2; exit 64; }

work=$(mktemp -d)
ssh=(ssh -o BatchMode=yes -o IdentitiesOnly=yes -i "$home/key" -o UserKnownHostsFile="$home/known_hosts"
  -o HostKeyAlias=remote -o StrictHostKeyChecking=yes -o ConnectTimeout=30 -o ServerAliveInterval=20 -o ServerAliveCountMax=9
  -o ControlMaster=auto -o ControlPath="$work/ssh" -o ControlPersist=yes -F none)
read -r address port < "$home/address"
holder=
finish() {
  trap - EXIT
  [ -z "$holder" ] || kill "$holder" 2>/dev/null || true
  wait 2>/dev/null || true # the other side stops when its input ends
  "${ssh[@]}" -p "$port" -O exit "$address" 2>/dev/null || true
  rm -rf "$work"
}
trap finish EXIT
trap 'exit 130' HUP INT TERM

# New objects go to a scratch store, so a read-only clone works too.
git_=(env GIT_INDEX_FILE="$work/index" GIT_OBJECT_DIRECTORY="$work/objects"
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$(git rev-parse --path-format=absolute --git-path objects)"
  GIT_AUTHOR_NAME=remote GIT_AUTHOR_EMAIL=remote GIT_AUTHOR_DATE='@0 +0000'
  GIT_COMMITTER_NAME=remote GIT_COMMITTER_EMAIL=remote GIT_COMMITTER_DATE='@0 +0000' git -c gc.auto=0
  -c push.followTags=false -c push.recurseSubmodules=no -c advice.addEmbeddedRepo=false)
mkdir "$work/objects"
cp "$(git rev-parse --git-path index)" "$work/index"
"${git_[@]}" add --all -- . ':(exclude,glob)**/.env*' ':(exclude,glob)**/.env*/**'
# A starting point has no history and no dates, so every clone makes the same one.
base() { "${git_[@]}" commit-tree "$1^{tree}" -m base; }

if ! "${ssh[@]}" -p "$port" "$address" bases < /dev/null > "$work/bases" 2> "$work/err"; then
  echo "remote: cannot reach the machine, so nothing ran:" >&2
  tail -n 3 "$work/err" >&2
  exit 69
fi
# Starting points that are already there save sending their files again.
while read -r name; do
  c=${name##*/}; c=${c#*-}
  git cat-file -e "$c^{tree}" 2>/dev/null && base "$c" > /dev/null
done < "$work/bases"
from=$(git merge-base HEAD refs/remotes/origin/main 2>/dev/null || git rev-parse HEAD)
start=$(base "$from")
snapshot=$("${git_[@]}" commit-tree "$("${git_[@]}" write-tree)" -p "$start" -m snapshot)
label=$(git show -s --format=%ct "$from")-$from
GIT_SSH_COMMAND="${ssh[*]} -p $port" "${git_[@]}" push -q --no-verify "ssh://$address/repo" \
  "$start:refs/bases/$label" "$snapshot:refs/runs/$snapshot" 2> "$work/err" || {
  echo "remote: could not send the files, so nothing ran:" >&2; tail -n 5 "$work/err" >&2; exit 69; }

{ cat "$prologue"; printf '\n'; printf '%q ' "$@"; printf '\n'; } > "$work/script"
# The input stays open: its end tells the other side that we are gone.
mkfifo "$work/input"
{ cat "$work/script"; exec sleep infinity; } > "$work/input" &
holder=$!
code=0
"${ssh[@]}" -p "$port" "$address" "run $project $snapshot $seconds $(wc -c < "$work/script")" < "$work/input" &
wait $! || code=$? # in the background, so that a signal is handled at once
[ "$code" = 255 ] && { echo "remote: lost the machine; the command may not have finished" >&2; code=69; }
exit "$code"
