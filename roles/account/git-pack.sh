# shellcheck shell=bash
for repo in "$@"; do
  if [ -d "$repo/.git" ]; then
    git -C "$repo" config gc.auto 0
    git -C "$repo" config maintenance.auto false
    git -C "$repo" maintenance run --quiet --task=loose-objects
    git -C "$repo" -c core.multiPackIndex=true maintenance run --quiet --task=incremental-repack
    git -C "$repo" count-objects -v 2>/dev/null | grep -E "^(count|packs)" || true
  fi
done
