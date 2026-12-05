# n4

A guest devbox (`../../roles/guest`) on the MacBook's Docker: OrbStack, which
gives its Linux machine 24 GB and 8 cores. Its limits are in `guest.conf`. Tunnel `ssh-4`;
the laptop reaches it on 127.0.0.1:2204. A worker for `remote`, beside n5.

    task n4:up      task n4:check      task n4:status
    git pull && task n4:update    # a new devbox, once what runs has ended
