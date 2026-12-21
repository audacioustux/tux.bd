# LAN proxy for OrbStack (laptop -> Mac)

The laptop runs `sing-box` (`nodes/n1/configuration.nix`) with a `mixed` inbound on
`0.0.0.0:1080`: it accepts both HTTP CONNECT and SOCKS5 and sends traffic out
directly through `wlo1`. The NixOS firewall already limits port 1080 to the
`192.168.31.0/24` LAN subnet.

This is for ordinary dev traffic on the home LAN (package installs, builds in
OrbStack VMs). It is not a way around the MacBook's employer Gateway; see
`fabric.md`.

## Laptop address

    192.168.31.169:1080

Confirm from the Mac:

    nc -vz 192.168.31.169 1080

## Mac / OrbStack usage

For a shell inside an OrbStack Linux machine:

    export http_proxy=http://192.168.31.169:1080
    export https_proxy=http://192.168.31.169:1080
    export ALL_PROXY=socks5h://192.168.31.169:1080
    export NO_PROXY=localhost,127.0.0.1,::1

(`socks5h` resolves DNS through the proxy; `socks5://` would resolve on the Mac.)

For a single Docker container:

    docker run --rm \
      -e http_proxy=http://192.168.31.169:1080 \
      -e https_proxy=http://192.168.31.169:1080 \
      -e ALL_PROXY=socks5h://192.168.31.169:1080 \
      -e NO_PROXY=localhost,127.0.0.1,::1 \
      alpine sh -c 'apk add --no-cache curl && curl -sS -o /dev/null -w "%{http_code}\n" https://example.com'

For a build needing proxy access at build time, pass the same variables with
`docker build --build-arg http_proxy=... --build-arg https_proxy=...` (and
declare them with `ARG` in the Dockerfile).

To make it permanent inside an OrbStack machine, put the exports in
`/etc/environment.d/50-lan-proxy.conf` (or `~/.config/environment.d/` for one
user) and restart the machine. Leave it unset on the macOS host unless you
actually want all Mac traffic going through the laptop.

## Notes

- The proxy has no authentication; any device on the LAN can use it. Add
  `users = [ { username = "..."; password = "..."; } ]` to the inbound in
  `configuration.nix` if that matters on this network.
- If the Mac's VPN client blocks the LAN while connected, exempt
  `192.168.31.0/24` in that client rather than adding a route around its policy.
