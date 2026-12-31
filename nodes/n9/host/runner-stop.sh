# shellcheck shell=bash
# runner-stop.sh PID: asks the listener to end and waits until PID, the unit's
# main process, has. Interrupted, the listener cancels its job, reports it and
# closes its session with GitHub, for which it needs the relay and the broker.
# How long that may take is for the caller to say.
set -uo pipefail
[[ $# == 1 ]] || exit 0 # it has ended already
IFS=: read -r _ _ cgroup < /proc/self/cgroup
# The listener is process 2 of the sandbox. A job can take its name, not that.
for pid in $(< "/sys/fs/cgroup$cgroup/cgroup.procs"); do
  while read -r key outside inside deeper; do
    [[ $key != NSpid: || $inside != 2 || -n $deeper ]] || kill -INT "$outside"
  done < "/proc/$pid/status"
done 2>/dev/null
while kill -0 "$1" 2>/dev/null; do sleep 0.1; done
