# remote: heavy commands on another machine

`remote COMMAND` runs a command on a worker (`../guest`: n4, n5) in a copy of
the current repository. Output and exit code come back; files it makes do not. The
worker has no account of its own: no Claude, no GitHub, no secrets. It never
falls back to running here. `remote --help` has the options and exit codes.

    remote --commit -t 1800 -m 6G bun test

| Part | Where | Job |
|---|---|---|
| `remote.py` | the caller | sends a snapshot over git (only what changed), then the command; comes back when the connection drops |
| `../../images/devbox/remote-serve.py` | the worker, in its image | the key's forced command: queue, checkout, run, clean up |
| `PROJECT.sh` | the caller, `~/.local/share/remote/` | how the project runs there: its tools, its databases |
| `key`, `known_hosts`, `address` | the same folder | a key that can do only this, and the workers, one a line: `NAME USER@HOST PORT` |
| `test_remote.py`, `fixtures/` | here | both halves against a stand-in for ssh |

## How runs share the workers

- **Which worker:** one the run fits on now, the one with the most memory free,
  those that are always there before those that can be woken; if none, the one
  with the fewest waiting. One that does not answer is left out. Each worker
  has its own queue, below; a run that waits in one moves when another worker
  of the pool has room for it now (it looks about once a minute). The worker
  takes it back first, under the lock that starts runs (`withdraw ID`), so a
  run that has started never moves. A worker too old to take runs back keeps
  them, as before.
- **Sleeping workers:** a worker with a script in `wake/NAME` (beside
  `address`) may be asleep, such as a spot machine (`../spot`). When a run finds
  no room anywhere and at least two are waiting, or no other worker answers, a
  sleeping one is woken: one at a time, five minutes apart at most, the one
  woken longest ago first, and one that did not come up after three wakes in a
  row not again for an hour. This run still queues where it can (with nothing else, on
  the one waking), and moves to the woken machine once it answers. A caller
  waits for a machine it is waking as long as a start takes (`REMOTE_BOOT`, 15
  minutes, within `--wait`), and not at all once the wake has failed: the wake
  script ends non-zero when AWS refuses the start (no capacity), and asks again
  while the machine is still stopping. One that did not answer is not asked
  again for a minute.
- **Slots:** `~/.config/remote/slots` on the worker, a number from 1 (the default)
  to 16, read whenever a run could start. More than the cores is fine: runs
  wait on disks and databases too. Fewer slots drain; nothing is stopped. 0
  holds the worker: nothing new starts (`task n4:update` waits so).
- **The queue** is first in, first out. A run starts when a slot is free and what
  it declares (`-m`) fits beside what the others really use, in four fifths of
  the memory limit. What all declare together may be half as much again: most
  use far less than they ask for. When they do not, something is killed for
  memory, and a run that fails beside it ends 76, to be run again.
- **Passing:** a smaller run may pass one that does not fit yet, but only within
  that one's reserve: what the runs passing it declare stays within the memory
  limit's four fifths less its own, and they leave it a slot. So a big run
  starts at the latest when all that ran before it has ended. Nobody passes
  `-x`, which waits for, and gets, the whole machine.
- **A worker that restarts** (`task n4:update`) or stops loses what waits
  there, and one may go between its answer and the files: the caller sends the
  run again, to whichever worker is best then, with what is left of its
  `--wait`. A run that had started ends 69: what it did is not known.
- **Starting points:** a send carries only what changed since a starting point
  the worker has: its merge base with `origin/main`. The worker keeps the
  newest 8 of each project, named after its `origin`.
- **Sends take turns:** at most 3 at once from one machine (`REMOTE_SENDS`), as
  each packs what changed since its starting point, often a hundred MB. The
  others wait. A sandboxed caller takes part too: a turn is no file.
- **Each slot** has its own checkout with its own `node_modules`, kept while the
  lockfile and the tools' versions are the same: an install adds what a
  lockfile adds, but leaves what it dropped. `REMOTE_SLOT` tells `PROJECT.sh`
  which ports to use.
- **A caller that goes away** loses its run after a minute; one that comes back
  by then carries on where it was. A cancelled one ends at once.
- **Nothing outlives a run:** its daemons stay its descendants (a subreaper), and
  all are killed at its end, so they cannot clean up after themselves. The
  System V shared memory they leave (PostgreSQL's) is removed at once. Files
  left outside `$TMPDIR`, in `/tmp` or `/dev/shm`, go when no run is going, if no
  process has them open and nothing in them has changed for a minute. Only
  installed packages stay.
- **Seeing it:** `remote --status` shows how many cores the worker uses (over one
  second), each running run with the cores and memory it uses now, the queue,
  and the last ten runs with their CPU seconds. Each run's last line says its
  CPU seconds too.

## PROJECT.sh

It runs first, in the same shell as the command, in the checkout.

- Keep files under `$TMPDIR`. It goes with the run, and it is counted as the run's
  memory.
- A PostgreSQL cluster there takes `-c dynamic_shared_memory_type=mmap`, which
  keeps its shared memory in its data folder rather than in `/dev/shm`.
- When something the project needs cannot be set up, such as a database that
  does not start, exit 75. That means the machine gave no verdict, the same as
  when it is busy.

## What it does not keep apart

All runs are the same user. One can read or change another's files while both
run, and what it leaves in the home. Memory is by declaration: if it runs out,
the kernel may kill somebody else's process, so runs that failed while something
was killed end as 76, "suspect", not as failed. Use it for code that is trusted
the same, and for nothing that needs a secret.
