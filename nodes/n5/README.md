# n5

A guest devbox (`../../roles/guest`) on a second Mac, lent by someone who also
works on it: 24 GB, of which n5 takes about half (`guest.conf`). Tunnel `ssh-6`;
the laptop reaches it on 127.0.0.1:2205. A worker for `remote`, beside n4.

## Setting it up, on that Mac

1. OrbStack (or Docker Desktop, 28 or later). In its settings, a memory limit
   of about 14 GB: n5's 12 and room for Docker itself.
2. `brew install go-task`, then `git clone https://github.com/audacioustux/tux.bd`
   and `cd tux.bd`.
3. `task n5:up`, then `task n5:check`, which must end "== isolated".
4. `task n5:token`: the `ssh-6` token, pasted by the owner of this repository.

A run there ends as lost when the Mac sleeps or goes offline; `remote` sends new
runs to n4 meanwhile.
