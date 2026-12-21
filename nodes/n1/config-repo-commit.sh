# shellcheck shell=bash
git add -A
# Unsigned: the signing key for this repo lives on another machine
# and is not available here, so a signed auto-commit always failed.
git diff --cached --quiet || git -c commit.gpgsign=false commit -m "auto: sync $(date -u +%Y-%m-%dT%H:%M:%SZ)"
