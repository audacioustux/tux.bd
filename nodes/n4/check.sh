#!/bin/sh
# Prove the isolation from inside the devbox container. Run from this folder:
#   ./check.sh
set -u
run() { docker compose exec -T devbox sh -c "$1" 2>/dev/null; }
fail=0
ok() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got: $2)"; fail=1; fi; }
ok "runs as the developer, not root" "$(run 'id -u')" 1000
ok "no capabilities, even if root were reached" "$(run "grep -c '^Cap.*0000000000000000$' /proc/self/status")" 5
ok "cannot gain privileges" "$(run "awk '/NoNewPrivs/{print \$2}' /proc/self/status")" 1
ok "system is read-only" "$(run 'touch /etc/x 2>/dev/null && echo writable || echo readonly')" readonly
ok "no Docker socket" "$(run 'test -e /var/run/docker.sock && echo present || echo none')" none
ok "no Mac folders" "$(run "grep -c -E ' (virtiofs|9p|fuse[^ ]*) ' /proc/mounts")" 0
ok "no tunnel token" "$(run 'test -e /token && echo present || echo none')" none
ok "no route out of its own" "$(run "awk '\$2==\"00000000\"' /proc/net/route | wc -l | tr -d ' '")" 0
# Control: without a live network, "blocked" below would prove nothing.
tcp() { run "timeout 4 bash -c 'exec 3<>/dev/tcp/$1/$2' 2>/dev/null && echo open || echo blocked"; }
ok "control: the proxy is reachable" "$(tcp proxy 3128)" open
ok "no IPv6" "$(run "grep -vc ' lo$' /proc/net/if_inet6")" 0
# The host's address on each network, if it has one, is the first of the subnet.
mine=$(run 'hostname -I')
for a in $mine; do
  gw=${a%.*}.1
  case " $mine " in *" $gw "*) continue ;; esac
  for p in 22 53 80 443 2375 2376; do ok "host gateway $gw:$p" "$(tcp "$gw" $p)" blocked; done
done
for t in "host.docker.internal 22" "host.orb.internal 22" "192.168.31.1 80" "192.168.31.169 22" "1.1.1.1 443"; do
  set -- $t
  ok "cannot connect directly to $1" "$(tcp "$1" "$2")" blocked
done
P="curl -s -o /dev/null --max-time 20 -x http://proxy:3128 -w %{http_code}:%{http_connect}"
ok "proxy reaches the public internet" "$(run "$P https://github.com")" 200:200
for u in https://192.168.31.1 https://192.168.31.169 https://10.0.0.1 https://169.254.169.254 https://127.0.0.1 https://host.docker.internal https://host.orb.internal https://proxy; do
  ok "proxy refuses $u" "$(run "$P $u")" 000:403
done
ok "proxy refuses other ports" "$(run "$P https://github.com:22")" 000:403
[ $fail = 0 ] && echo "== isolated" || echo "== NOT isolated: do not start relay or the tunnel"
exit $fail
