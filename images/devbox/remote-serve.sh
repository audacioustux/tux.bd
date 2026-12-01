#!/usr/bin/env bash
# The forced command of the `remote` key (see README.md): it takes snapshots of
# a repository and runs one script at a time in a checkout of one of them.
# Whoever holds the key can run anything here, as this user, and nothing else.
set -euo pipefail
request=${SSH_ORIGINAL_COMMAND:-}
state=$HOME/.local/state/remote
repo=$state/repo.git
mkdir -p "$state" "$HOME/remote"
[ -d "$repo" ] || { git init -q --bare "$repo.new" && mv "$repo.new" "$repo"; }
refuse() { echo "remote: $*" >&2; exit 2; }

case $request in
"git-receive-pack "*) # whatever path was asked for
  exec git-receive-pack "$repo" ;;
bases) # the snapshots' starting points, newest first
  exec git -C "$repo" for-each-ref --sort=-refname --format='%(refname:lstrip=2)' refs/bases ;;
"run "*) ;;
*) refuse "unknown request" ;;
esac

# run PROJECT COMMIT SECONDS BYTES: the script is the first BYTES of the input;
# the end of the input is the caller going away.
read -r _ project commit seconds bytes rest <<<"$request"
[[ $project =~ ^[a-z0-9][a-z0-9._-]{0,40}$ && $commit =~ ^[0-9a-f]{40}$ &&
  $seconds =~ ^[1-9][0-9]{0,4}$ && $bytes =~ ^[1-9][0-9]{0,6}$ && -z $rest ]] || refuse "bad request"

export REMOTE_RUN=$commit.$$
tmp=$(mktemp -d "/tmp/remote.XXXXXXXX") # RAM
script=$tmp/script
head -c "$bytes" > "$script"
tree=$HOME/remote/$project

# Everything the run left behind, daemons included: by its mark in their
# environment, or by the folder they work in.
sweep() {
  local p pid
  for p in /proc/[0-9]*; do
    pid=${p#/proc/}
    [ "$pid" = $$ ] && continue
    if grep -qzxF "REMOTE_RUN=$REMOTE_RUN" "$p/environ" 2>/dev/null; then :
    else case "$(readlink "$p/cwd" 2>/dev/null)" in "$tmp" | "$tmp"/* | "$tree" | "$tree"/*) ;; *) continue ;; esac; fi
    kill -KILL "$pid" 2>/dev/null || true
  done
}
finish() {
  trap - EXIT
  sweep 2>/dev/null
  rm -rf "$tmp" 2>/dev/null || { chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"; }
  git -C "$repo" update-ref -d "refs/runs/$commit" 2>/dev/null || true
}
trap finish EXIT
trap 'exit 130' HUP INT TERM

exec 9> "$state/lock"
if ! flock -n 9; then
  echo "remote: another command is running here; waiting for it" >&2
  flock -w 7200 9 || { echo "remote: still busy after two hours" >&2; exit 75; }
fi

git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null || refuse "no such snapshot"
git -C "$repo" worktree prune
[ -e "$tree/.git" ] || { rm -rf "$tree"; git -C "$repo" worktree add -q --detach --no-checkout "$tree" "$commit"; }
# Nothing survives from earlier runs but installed packages.
git -C "$tree" reset -q --hard "$commit"
git -C "$tree" clean -qffdx -e node_modules
# keep the newest starting points only
git -C "$repo" for-each-ref --sort=-refname --format='%(refname)' refs/bases | tail -n +9 |
  while read -r ref; do git -C "$repo" update-ref -d "$ref"; done

mkdir "$tmp/tmp"
cd "$tree"
set +e
main=$$
exec 8<&0 < /dev/null # bash gives a background command no input of its own
TMPDIR=$tmp/tmp REMOTE_PROJECT=$project setsid \
  timeout --kill-after=20 "$seconds" bash "$script" 8<&- 9>&- &
run=$!
{ cat <&8 > /dev/null; kill -TERM "$main"; } 9>&- & # the caller went away
watch=$!
exec 8<&-
wait "$run"
code=$?
kill "$watch" 2>/dev/null
[ "$code" = 124 ] && echo "remote: stopped after $seconds seconds" >&2
exit "$code"
