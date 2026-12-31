# shellcheck shell=bash
set -euo pipefail
# Only loopback exists here. Nothing listens on the host network.
socat TCP4-LISTEN:3128,bind=127.0.0.1,reuseaddr,fork,max-children=32 UNIX-CONNECT:/run/ci-proxy.sock </dev/null &
# Accepting TCP proves only that socat started. A denied request exercises the
# Unix socket and activated broker without DNS, upstream traffic or JIT input.
(
  for attempt in {1..25}; do
    if { exec 3<>/dev/tcp/127.0.0.1/3128; } 2>/dev/null; then break; fi
    (( attempt < 25 )) || exit 1
    sleep 0.04
  done
  printf 'GET / HTTP/1.1\r\nHost: readiness.invalid\r\n\r\n' >&3
  IFS= read -r -t 5 -u 3 status
  [[ $status == 'HTTP/1.1 403 '* ]]
)
# The listener consumes and removes this input before launching the worker.
# Never put the JIT configuration on the process command line.
IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG
export ACTIONS_RUNNER_INPUT_JITCONFIG
exec Runner.Listener run </dev/null
