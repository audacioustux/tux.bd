# Mac devbox (`ssh-4`)

A work container on the Mac (OrbStack), reached by ssh through its own
Cloudflare tunnel behind Access (`../docs/fabric.md`). Three containers, all
with no capabilities, no privilege gain and a read-only system:

| Container | Networks | Job |
|---|---|---|
| `devbox` | `tunnel`, `inside` | sshd and work, as uid 1000; no sudo, no Docker socket, no Mac folders |
| `cloudflared` | `tunnel`, `outside` | the `ssh-4` connector; the only one with the tunnel token |
| `proxy` | `inside`, `outside` | the devbox's only way out: ports 80 and 443 on public addresses |

`tunnel` and `inside` have no route out, so isolation does not depend on
settings inside the devbox. `./check.sh` proves it.

## Start (on the Mac, from this folder)

    docker compose up -d --build devbox proxy
    ./check.sh            # must end "== isolated"; otherwise stop here
    ./put-token.sh        # paste the ssh-4 token (hidden); starts cloudflared

Needs Docker 28 or later (`docker version`) for the isolated networks. The
tunnel's route is `ssh://devbox:2222`. Log in with `ssh ssh-4` (`../jumpbox/`).

## What it does not do

- It reaches whatever public addresses the Mac can, through the Mac's own
  network and its filter. A company service on a public name that trusts the
  Mac's connection is therefore reachable; private addresses are not.
- git works over HTTPS (`gh auth setup-git`), not ssh: the proxy allows only
  web ports. Tools must honour `HTTPS_PROXY`, which every login has set.
- No sudo: install tools in the home (mise), or add them to `devbox/Dockerfile`.

## relay

relay's job sandbox (bubblewrap) needs namespaces and a fresh `/proc`, which
the default settings refuse. `compose.relay.yaml` allows them. It removes the
syscall filter, so a kernel bug is easier to reach; capabilities, root, the
token and the networks stay as they are. Use it only while relay runs here:

    docker compose -f compose.yaml -f compose.relay.yaml up -d
    ./check.sh

## Change and remove

Keys allowed in: `devbox/authorized_keys`, then `docker compose up -d --build`.
The host key, home and workspaces are volumes and survive rebuilds. Remove
everything, data and token included: `docker compose down -v`.
