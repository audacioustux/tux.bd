# shellcheck shell=bash
# Process 2 of the sandbox. It proves that a job could run here, says so on
# descriptor 4, takes the registration from descriptor 3 and becomes the
# listener. Nothing it starts before that gets either descriptor.
set -euo pipefail
# Only loopback exists here. Nothing listens on the host network.
socat TCP4-LISTEN:3128,bind=127.0.0.1,reuseaddr,fork,max-children=32 \
  UNIX-CONNECT:/run/ci-proxy.sock </dev/null 2>/dev/null 3<&- 4>&- &

( # so that the listener does not inherit the trap
  trap '' PIPE
  give_up() { echo "$*" >&4; exit 1; }
  connect() { { exec 5<>/dev/tcp/127.0.0.1/3128; } 2>/dev/null; }
  ask() { # SECONDS LINE...: sets answer to the first line of the reply
    local seconds=$1
    shift
    printf '%s\r\n' "$@" '' 2>/dev/null >&5 || true
    IFS= read -r -t "$seconds" -u 5 answer 2>/dev/null || answer=
    exec 5>&-
  }
  for _ in {1..100}; do
    if connect; then break; fi
    sleep 0.05
  done
  # Accepting the connection proves only that socat started. A refusal is the
  # broker's own answer, without DNS or an upstream. This first request also
  # starts the broker, which takes seconds on a busy host.
  ask 10 'GET / HTTP/1.1' 'Host: readiness.invalid' || true
  [[ $answer == 'HTTP/1.1 403 '* ]] || give_up 'The broker does not answer.'
  for attempt in 1 2 3; do
    if connect; then ask 6 'CONNECT api.github.com:443 HTTP/1.1' 'Host: api.github.com:443'; fi
    [[ $answer != 'HTTP/1.1 200 '* ]] || break
    (( attempt < 3 )) || give_up 'GitHub cannot be reached through the broker.'
  done
  Runner.Listener --version </dev/null >/dev/null 2>&1 3<&- 4>&- ||
    give_up 'The listener does not run in this sandbox.'
  echo ready >&4
)
exec 4>&-

# runner-sandbox.sh closes this pipe when no whole line came in time.
IFS= read -r -u 3 ACTIONS_RUNNER_INPUT_JITCONFIG
exec 3<&-
# The listener takes this and removes it before it starts the worker. Its own
# /proc/2/environ keeps it all the same, as do the files it writes to
# RUNNER_ROOT: a job can read its runner's registration, on GitHub's runner
# anywhere. It is of no use once the job has ended.
export ACTIONS_RUNNER_INPUT_JITCONFIG
exec Runner.Listener run </dev/null 2>/dev/null
