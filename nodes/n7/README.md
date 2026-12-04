# n7

A guest devbox (`../../roles/guest`) on a rented Linux server (x86-64, 20
threads at 2.2 GHz, 251 GB) that also runs other services and CI: n7 takes a
fixed share of it (`guest.conf`). Tunnel `ssh-8`; the laptop reaches it on
127.0.0.1:2207. A worker for `remote`, beside n4: the most memory of any,
slower cores.

## Setting it up, on that server, as root

1. Docker 28 or later (it has it) and Task (`sh -c "$(curl -fsSL
   https://taskfile.dev/install.sh)" -- -d -b /usr/local/bin`), or the plain
   commands in `../../roles/guest/README.md`.
2. This repository in `/opt/tux.bd`, then `cd /opt/tux.bd`.
3. `task n7:up`, then `task n7:check`, which must end "== isolated".
4. `task n7:token`: the `ssh-8` token, pasted by the owner of this repository.
5. `task n7:slots -- 6`.

Its containers, networks and volumes are all named `n7-…`: whatever else runs
on the server is not touched, and `docker compose down` in this folder stops
only n7. Anything there that prunes unused images or volumes leaves n7's
alone while its containers exist.
