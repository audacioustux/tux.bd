# n5

A guest devbox (`../../roles/guest`) on a second Mac, lent by someone who also
works on it: 24 GB, of which n5 takes about half. Nobody here sees its screen or
has its admin password, so its Docker is `../../roles/guest/engine.sh` (Colima,
in the login's home), sized in `guest.conf`. Tunnel `ssh-6`; the laptop reaches
it on 127.0.0.1:2205. A worker for `remote`, beside n4.

## Setting it up, on that Mac

    git clone https://github.com/audacioustux/tux.bd ~/tux.bd
    cd ~/tux.bd/nodes/n5 && sh ../../roles/guest/engine.sh
    . ~/.guest/env && cd ~/tux.bd
    task n5:up && task n5:check      # must end "== isolated"
    task n5:token                    # the ssh-6 token, pasted at that Mac
    task n5:slots -- 4

Updates: `git pull && task n5:update`, in a shell that has `. ~/.guest/env`.

While the engine runs, the Mac does not sleep when idle (it still sleeps with
its lid closed). A run there ends as lost when the Mac sleeps or goes offline;
`remote` sends new runs to n4 meanwhile. The engine starts when that login does.
