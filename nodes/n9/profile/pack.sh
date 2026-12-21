#!/usr/bin/env bash
# Send only the operator's OMP preferences, managed skills and a dedicated gateway key.
set -euo pipefail
umask 077
[[ ! -t 1 ]] || { echo 'Run task n9:profile, not this script directly.' >&2; exit 2; }
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/agent"

here=$(dirname "$0")
bun "$here/settings.js" "$HOME/.omp/agent" "$stage/agent"
install -m0600 "$here/WATCHDOG.yml" "$stage/agent/"
cp -R "$HOME/.agents/skills" "$stage/skills"
if [[ -d $HOME/.omp/agent/skills/orchestrating-parallel-delivery ]]; then
  cp -RL "$HOME/.omp/agent/skills/orchestrating-parallel-delivery" "$stage/skills/"
fi

[[ -s $1/omni.tux.bd.key ]] || { echo "Missing $1/omni.tux.bd.key" >&2; exit 1; }
install -m0600 "$1/omni.tux.bd.key" "$stage/agent/"
tar -C "$stage" -cf - skills agent
