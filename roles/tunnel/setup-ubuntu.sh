#!/usr/bin/env bash
# Run a Cloudflare tunnel connector on this Ubuntu host (../../docs/fabric.md).
#   sudo ./setup-ubuntu.sh ssh-5
# Installs the pinned cloudflared release (amd64, checked against the checksum
# in its release notes) and a hardened service. Paste the token, or the
# dashboard's whole install command; nothing is shown. Safe to run again.
set -euo pipefail
name=${1:?tunnel name, e.g. ssh-5}
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
version=2026.11.0
sum=51f7c68b57ed7269164075d7e789efce5b59355982f06392deeb037d982a51fd
bin=/usr/local/bin/cloudflared

if ! echo "$sum  $bin" | sha256sum -c --status 2>/dev/null; then
  tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
  wget -q -O "$tmp" "https://github.com/cloudflare/cloudflared/releases/download/$version/cloudflared-linux-amd64"
  echo "$sum  $tmp" | sha256sum -c --quiet
  install -m 755 "$tmp" "$bin"
fi

read -rsp "$name token (hidden): " line; echo
token=${line##* }
[[ $token =~ ^eyJ[A-Za-z0-9+/=_-]{60,}$ ]] || { echo "that does not look like a tunnel token; nothing written" >&2; exit 1; }
install -d -m 700 /etc/cloudflared
(umask 077; printf %s "$token" > "/etc/cloudflared/$name.token")

# Keep the unit here so the installer can be copied to the host on its own.
cat > "/etc/systemd/system/cloudflared-$name.service" <<UNIT
[Unit]
Description=Cloudflare Tunnel connector ($name)
Wants=network-online.target
After=network-online.target

[Service]
DynamicUser=yes
LoadCredential=tunnel-token:/etc/cloudflared/$name.token
ExecStart=$bin --no-autoupdate --metrics 127.0.0.1:20241 tunnel run --token-file %d/tunnel-token
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable -q "cloudflared-$name"
systemctl restart "cloudflared-$name"
sleep 5
systemctl is-active "cloudflared-$name"
