# n4: a devbox in containers

A work machine on someone's Docker (OrbStack today), reached by ssh through its
own tunnel behind Access (`../../docs/fabric.md`). Four volumes hold its data;
the rest is rebuilt from `../../images`.

| Container | Networks | Job |
|---|---|---|
| `devbox` | `tunnel`, `inside` | sshd and work, as uid 1000 |
| `cloudflared` | `tunnel`, `outside` | the `ssh-4` connector; the only one with the token |
| `proxy` | `inside`, `outside` | the devbox's only way out: ports 80 and 443 on public addresses |

All three have no capabilities, no privilege gain and a read-only system; none
has a folder of the host. `tunnel` and `inside` have no route out, so isolation
does not depend on settings inside the devbox.

## Start

    task n4:up
    task n4:check       # must end "== isolated"
    task n4:token       # paste the ssh-4 token (hidden); runs the check first

Without Task: `docker compose up -d --build devbox proxy`, `./check.sh`,
`./put-token.sh`, in this folder. Needs Docker 28 or later. The first start
copies the system into the `nix` volume (about 15 seconds). The tunnel's route
is `ssh://devbox:2222`.

## Work in it

Projects bring their tools with a flake (`use flake`) or mise; both work without
root, through the proxy, which every login has in its environment. git works
over HTTPS (`gh auth setup-git`), not ssh: the proxy passes web ports only.
There is no sudo: a tool for every shell goes in `../../images/devbox`.

## As a worker

Jobs on the laptop's devbox send heavy commands here with `remote`
(`../../roles/remote`). They hold a key that can do only that; nothing here is
signed in to anything. How many run side by side: `task n4:slots -- 2`, or write
the number to `~/.config/remote/slots` in the devbox; no restart.

## What it does not stop

It reaches whatever public addresses its host can, through the host's network
and any filter there. A service on a public name that trusts the host's
connection is therefore reachable; private addresses are not.

## Change and remove

Who may log in: `../../images/devbox/authorized_keys`, then `task n4:up`. Remove
everything, data and token included: `docker compose down --volumes`.
