# shellcheck shell=bash
# runner-memory: prints how many KiB of memory n9 has available beyond what it
# keeps for everyone else. runner-memory watch: ends once that is used up in
# three readings in a row, as a short dip is no reason to lose a job. The
# runner, whose unit is bound to this one, is then stopped.
#
# earlyoom acts later, but may choose someone's build: OMP marks its shell jobs
# as the first to go, just as GitHub's runner marks its steps. It goes by a
# share of the memory, so on a large host 12 GiB would come after it.
set -euo pipefail
percent=${percent:?}

spare() {
  local key value total=0 available='' reserve
  while read -r key value _; do
    case $key in
      MemTotal:) total=$value ;;
      MemAvailable:) available=$value ;;
    esac
  done < /proc/meminfo
  [[ -n $available ]] || { echo 'The available memory cannot be read.' >&2; return 1; }
  reserve=$((total * percent / 100))
  ((reserve > 12 << 20)) || reserve=$((12 << 20))
  left=$((available - reserve))
}

spare
[[ ${1:-} == watch ]] || { echo "$left"; exit; }
low=0
while ((low < 3)); do
  sleep 1
  spare
  if ((left < 0)); then low=$((low + 1)); else low=0; fi
done
echo "n9 is short of memory: $((-left >> 10)) MiB less than its reserve is available. Stopping the runner."
