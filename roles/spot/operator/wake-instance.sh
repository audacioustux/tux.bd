#!/bin/sh
# Starts @name@, a spot unit (tux.bd roles/spot), when runs wait and no worker
# has room: `remote` runs it. Written by spot.sh place. The key in wake.env
# may start the units and do nothing else. A unit still stopping (its own stop
# or AWS's) cannot start yet: asked again for up to three minutes. Any other
# refusal, such as no spot capacity in its zone, ends it, and `remote` stops
# waiting for the unit.
set -a
# shellcheck source=/dev/null
. "${0%/*}/../wake.env"
tries=0
until out=$(aws ec2 start-instances --region @region@ --instance-ids @target@ --output text 2>&1); do
  rc=$?
  tries=$((tries + 1))
  echo "$out" >&2
  case $out in
    *IncorrectSpotRequestState* | *IncorrectInstanceState*) [ "$tries" -lt 12 ] || exit "$rc"; sleep 15 ;;
    *) exit "$rc" ;;
  esac
done
echo "$out"
