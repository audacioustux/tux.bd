#!/usr/bin/env bash
# Runs on n9 as dev, with the archive from pack.sh on stdin.
set -eu
umask 077
cd "$HOME"
test ! -e .omp/agent || { echo 'An OMP profile already exists.' >&2; exit 1; }
test ! -e .agents/skills || { echo 'A skills directory already exists.' >&2; exit 1; }
stage=$(mktemp -d "$HOME/.n9-profile.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
tar -C "$stage" -xf -
for file in config.yml models.yml WATCHDOG.yml omni.tux.bd.key; do
  test -s "$stage/agent/$file"
done
mkdir -p .omp .agents
mv -T "$stage/skills" .agents/skills
mv -T "$stage/agent" .omp/agent
