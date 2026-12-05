# guest: a devbox in containers on someone's Docker

A work machine on a computer that is not ours: three locked-down containers on
its Docker (OrbStack on a Mac), reached by ssh through their own tunnel behind
Access (`../../docs/fabric.md`). Four volumes hold its data; the rest is rebuilt
from `../../images`. The nodes: `../../nodes/n4`, `../../nodes/n5`,
`../../nodes/n6`.

| Container | Networks | Job |
|---|---|---|
| `devbox` | `tunnel`, `inside` | sshd and work, as uid 1000 |
| `cloudflared` | `tunnel`, `outside` | the node's tunnel connector; the only one with the token |
| `proxy` | `inside`, `outside` | the devbox's only way out: ports 80 and 443 on public addresses |

All three have no capabilities, no privilege gain and a read-only system; none
has a folder of the host. `tunnel` and `inside` have no route out, so isolation
does not depend on settings inside the devbox.

## A node

A folder in `../../nodes` with `compose.yaml` (its name, and this file
included) and `guest.conf` (its memory, cores and `/tmp`), and a line in the root
`Taskfile.yml` with its name and its tunnel's.

## Start

On the computer whose Docker holds it, in a clone of this repository, with
Docker 28 or later and Task:

    task n5:up
    task n5:check       # must end "== isolated"
    task n5:token       # paste the tunnel token (hidden); runs the check first

On a Mac without its admin password or screen, `engine.sh` gives the Docker
(Colima, pinned, in the login's home) and Task: `../../nodes/n6`.

Without Task, in the node's folder: `docker compose up -d --build devbox proxy`,
`../../roles/guest/check.sh`, `../../roles/guest/put-token.sh n5 ssh-6`. The
first start copies the system into the `nix` volume (about 15 seconds). The
tunnel's route is `ssh://devbox:2222`.

## Work in it

Projects bring their tools with a flake (`use flake`) or mise; both work without
root, through the proxy, which every login has in its environment. git works
over HTTPS (`gh auth setup-git`), not ssh: the proxy passes web ports only.
There is no sudo: a tool for every shell goes in `../../images/devbox`.

## As a worker

Jobs on the laptop's devbox send heavy commands to the nodes with `remote`
(`../../roles/remote`), each to one with room. They hold a key that can do only
that; nothing here is signed in to anything. How many run side by side:
`task n4:slots -- 2`, or write the number to `~/.config/remote/slots` in the
devbox; no restart.

## What it does not stop

It reaches whatever public addresses its host can, through the host's network
and any filter there. A service on a public name that trusts the host's
connection is therefore reachable; private addresses are not.

It keeps the devbox away from the host, not the host away from the devbox:
whoever administers the host can read and change everything in it, the code
that runs there and its results included.

## Change and remove

Who may log in: `../../images/devbox/authorized_keys`. Its limits: the node's
`guest.conf`. Either takes `git pull && task n4:update`: it builds the new
devbox while the old one serves, holds it (slots 0) until what runs has ended,
then swaps and checks. Runs still waiting end 69, no verdict, and their callers
send them again; a node that fails its check stays held. Remove everything,
data and token included:
`docker compose down --volumes` in the node's folder.
