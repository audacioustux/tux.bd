# n6

A guest devbox (`../../roles/guest`) on the Mac mini: an M1 with 8 GB that
someone also uses at its keyboard. Nobody here sees its screen or has its admin
password, so its Docker is `../../roles/guest/engine.sh` (Colima, in the login's
home), sized in `guest.conf`. Tunnel `ssh-7`; administered through `ssh-2`.

## Setting it up, on that Mac

There is no git on it: the repository arrives as an archive of a checkout
(`git ls-files -co --exclude-standard | tar -czf - -T -`), unpacked into `~/tux.bd`.

    cd ~/tux.bd/nodes/n6 && sh ../../roles/guest/engine.sh
    . ~/.guest/env && cd ~/tux.bd
    task n6:up && task n6:check      # must end "== isolated"
    task n6:token                    # the ssh-7 token, pasted by the owner
    task n6:slots -- 1

The engine starts when that login does; after a power cut the Mac stays off
until someone switches it on and logs in.
