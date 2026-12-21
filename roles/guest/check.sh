#!/bin/sh
# Prove the isolation from inside the devbox container. Run in the node's folder:
#   ../../roles/guest/check.sh      (task n4:check does this)
set -u
# Every probe below needs these inside the devbox. Without them a probe that
# cannot run would look like a connection that was blocked. The first start
# copies the system in, so they can take a moment to appear.
missing() {
  for t in sh bash timeout awk grep sort curl getent tr wc id touch; do
    docker compose exec -T devbox sh -c "command -v $t" >/dev/null 2>&1 || { echo "$t"; return; }
  done
}
tries=0
while t=$(missing) && [ -n "$t" ]; do
  tries=$((tries + 1))
  if [ "$tries" -ge 60 ]; then
    echo "FAIL  the devbox has no '$t' (or is not running): nothing below would mean anything"
    docker compose ps --all devbox
    docker compose logs --tail 20 devbox
    exit 2
  fi
  [ "$tries" = 1 ] && echo "waiting for the devbox to start (up to about two minutes)"
  sleep 2
done
run() { docker compose exec -T devbox sh -c "$1" 2>/dev/null; }
fail=0
ok() {
  if [ "$2" = "$3" ]; then
    echo "PASS  $1"
  else
    echo "FAIL  $1 (got: $2)"
    fail=1
  fi
}
ok "runs as the developer, not root" "$(run 'id -u')" 1000
ok "no capabilities, even if root were reached" "$(run "grep -c '^Cap.*0000000000000000$' /proc/self/status")" 5
ok "cannot gain privileges" "$(run "awk '/NoNewPrivs/{print \$2}' /proc/self/status")" 1
ok "system is read-only" "$(run 'touch /etc/x 2>/dev/null && echo writable || echo readonly')" readonly
ok "cannot make namespaces" "$(run 'unshare -U true 2>/dev/null && echo yes || echo no')" no
# shellcheck disable=SC2016 # $loader is the devbox's, not this shell's
ok "programs start with a clean environment" "$(run '
  for loader in /lib/ld-linux-aarch64.so.1 /lib64/ld-linux-x86-64.so.2; do
    [ -e "$loader" ] && env -i "$loader" --version >/dev/null 2>&1
  done
  test -e /run/current-system/sw/share/nix-ld/lib/ld.so && echo yes
')" yes
ok "no Docker socket" "$(run 'test -e /var/run/docker.sock && echo present || echo none')" none
ok "no Mac folders" "$(run "grep -c -E ' (virtiofs|9p|fuse[^ ]*) ' /proc/mounts")" 0
ok "no tunnel token" "$(run 'test -e /token && echo present || echo none')" none
ok "no route out of its own" "$(run "awk '\$2==\"00000000\"' /proc/net/route | wc -l | tr -d ' '")" 0
# Control: without a live network, "blocked" below would prove nothing.
tcp() { run "timeout 4 bash -c 'exec 3<>/dev/tcp/$1/$2' 2>/dev/null && echo open || echo blocked"; }
ok "control: the proxy is reachable" "$(tcp proxy 3128)" open
ok "no IPv6" "$(run "grep -vc ' lo$' /proc/net/if_inet6")" 0
# An isolated network gives the host no address. Where the first address of a
# subnet is neither ours nor another container's, nothing may answer ARP there:
# that sees the host even when none of its ports is open.
own=$(run "awk '/32 host/ {print f} {f = \$2}' /proc/net/fib_trie | sort -u | grep -v '^127'" | tr '\n' ' ')
ok "control: the devbox has two addresses" "$(echo "$own" | wc -w | tr -d ' ')" 2
# GUEST_TAKEN: other containers' addresses, from the host (a spot unit's lanes, guest.sh).
taken="$own ${GUEST_TAKEN:-} $(run 'getent hosts proxy cloudflared' | cut -d' ' -f1 | tr '\n' ' ')"
for a in $own; do
  gw=${a%.*}.1
  case " $taken " in *" $gw "*) echo "      ($gw is a container, so the host cannot have it)"; continue ;; esac
  for p in 22 53 80 443 2375 2376; do ok "host gateway $gw:$p" "$(tcp "$gw" $p)" blocked; done
  ok "the host has no address at $gw" "$(run "awk '\$1 == \"$gw\" && \$3 == \"0x2\"' /proc/net/arp | wc -l | tr -d ' '")" 0
done
for t in "host.docker.internal 22" "host.orb.internal 22" "192.168.31.1 80" "192.168.31.169 22" "1.1.1.1 443"; do
  ok "cannot connect directly to ${t% *}" "$(tcp "${t% *}" "${t#* }")" blocked
done
P="curl -s -o /dev/null --max-time 20 -x http://proxy:3128 -w %{http_code}:%{http_connect}"
ok "proxy reaches the public internet" "$(run "$P https://github.com")" 200:200
for u in https://192.168.31.1 https://192.168.31.169 https://10.0.0.1 \
         https://169.254.169.254 https://127.0.0.1 \
         https://host.docker.internal https://host.orb.internal https://proxy \
         'https://[::ffff:192.168.31.1]' 'https://[::1]'; do
  ok "proxy refuses $u" "$(run "$P $u")" 000:403
done
ok "proxy refuses other ports" "$(run "$P https://github.com:22")" 000:403
[ $fail = 0 ] && echo "== isolated" || echo "== NOT isolated: do not start relay or the tunnel"
exit $fail
