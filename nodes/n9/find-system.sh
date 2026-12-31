#!/usr/bin/env bash
# find-system.sh REVISION: prints the SHA-256 GitHub recorded for the finished
# system of that commit of main (.github/workflows/n9-system.yml), and an
# address to fetch it from within a minute.
set -euo pipefail
rev=$1
repo=audacioustux/tux.bd
die() { echo "No finished system of $rev: $*" >&2; exit 1; }

run=$(gh api "repos/$repo/actions/workflows/n9-system.yml/runs?head_sha=$rev&per_page=100" |
  jq -er --arg rev "$rev" '[.workflow_runs[] | select(
    .path == ".github/workflows/n9-system.yml" and .event == "push" and .head_branch == "main" and
    .head_sha == $rev and .conclusion == "success" and .repository.id == .head_repository.id)][0].id // empty') ||
  die 'its build on main has not succeeded. Look at the n9-system workflow in GitHub.'
artifact=$(gh api "repos/$repo/actions/runs/$run/artifacts?per_page=100" |
  jq -er '[.artifacts[] | select(.name == "n9-system" and .expired == false and
    (.digest // "" | test("^sha256:[0-9a-f]{64}$")))] | select(length == 1)[0] | "\(.id) \(.digest[7:])"') ||
  die "run $run has no single usable artifact. If it expired, run it again."
# The token goes in through a pipe, never on a command line.
url=$(printf 'header = "Authorization: Bearer %s"\n' "$(gh auth token)" |
  curl --fail --silent --show-error --config - --output /dev/null --write-out '%{redirect_url}' \
    "https://api.github.com/repos/$repo/actions/artifacts/${artifact% *}/zip") || die 'GitHub gave no address.'
[[ $url == https://* ]] || die 'GitHub gave no address.'
echo "${artifact#* } $url"
