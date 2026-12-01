# remote: heavy commands on another machine

`remote COMMAND` runs a command on a worker (`../../nodes/n4`) in a copy of the
current repository: the files git tracks, and new ones it does not ignore, but
never `.env` files. Output and exit code come back; files it makes do not. The
worker runs one command at a time and has no account of its own: no Claude, no
GitHub, no secrets.

    remote -t 1800 bun test

| Part | Where | Job |
|---|---|---|
| `remote.sh` | the caller | sends a snapshot over git, then the command; only what changed is sent |
| `../../images/devbox/remote-serve.sh` | the worker | the key's forced command: checkout, run, clean up |
| `PROJECT.sh` | the caller, `~/.local/share/remote/` | how the project runs there: its tools, its databases |
| `key`, `known_hosts`, `address` | the same folder | a key that can do only this, and where to connect |

Exit codes: the command's own; 124 past `-t` (default an hour); 69 the worker
was not reached, so nothing ran, or was lost on the way; 75 it stayed busy for
two hours. It never falls back to running here.

## What it keeps apart

Each run starts from a clean checkout, and nothing it started outlives it.
Installed packages (`node_modules`) stay, for speed. All runs are the same user
on the worker, so a run could tamper with a later one's: use it for code that
is trusted the same. Do not use it for anything that needs a secret.
