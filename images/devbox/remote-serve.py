"""The forced command of the `remote` key (../../roles/remote/README.md).

Takes snapshots of a repository over git and runs scripts in clean checkouts of
them, as many at once as the slots file says. Whoever holds the key can run
anything here, as this user, and nothing else. There is no daemon: each run has
a supervisor of its own, and they agree through file locks, which the kernel
drops when one dies.

    git-receive-pack ...                       a snapshot
    bases [PROJECT]                            the starting points already here
    run ID PROJECT COMMIT BASE SECONDS MIB EXCLUSIVE WAIT BYTES LABEL
                                               queue a script (the first BYTES of
                                               the input), then attach
    attach ID OUT ERR                          its output from these offsets on
    cancel ID
    withdraw ID                                take back a run that has not started,
                                               to send it where there is room:
                                               prints withdrawn, started or unknown
    status
    room                                       how full it is, as JSON
"""

import contextlib
import ctypes
import fcntl
import json
import os
import re
import resource
import selectors
import shutil
import signal
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

HOME = Path(os.environ["HOME"])
STATE = HOME / ".local/state/remote"
REPO = STATE / "repo.git"
QUEUE = STATE / "queue"  # a locked file per waiting run, named by arrival
ACTIVE = STATE / "active"  # a locked file per busy slot
HISTORY = STATE / "history.jsonl"
SLOTS = HOME / ".config/remote/slots"
# A spot unit's host writes this on AWS's two-minute warning, and holds the unit
# (../../roles/spot/reclaim.sh); each run's caller is told, so a cut says why.
RECLAIM = STATE / "reclaim"
TAKEN_BACK = "remote: AWS is taking this machine back (a spot stop): it stops within two minutes"
TREES = HOME / "remote"
RUNS = STATE / "runs"  # what each run is, printed and returned: on disk, apart from
SCRATCH = Path(os.environ.get("REMOTE_SCRATCH", "/tmp/remote"))  # its own files, in RAM, which it may fill
CGROUP = Path(os.environ.get("REMOTE_CGROUP", "/sys/fs/cgroup"))
TEMPS = [Path(p) for p in os.environ.get("REMOTE_TEMPS", "/tmp:/dev/shm").split(":")]  # where runs may leave files of their own
HOOKS = os.environ.get("REMOTE_HOOKS", "@hooks@")

MAX_SLOTS = 16
PROMISE = 1.5  # what runs declare together, in times what there is to give out: most use far less
GRACE = float(os.environ.get("REMOTE_GRACE", 60))  # seconds without a caller
KEEP = float(os.environ.get("REMOTE_KEEP", 600))  # seconds a result waits to be fetched
OUTPUT_MAX = 32 << 20  # bytes kept of each stream
REPO_MAX_MIB = 1024
BASES_KEPT = 8  # starting points kept, of each project
SETTLE = 60  # seconds a file left in TEMPS stays untouched before it goes
# What an install follows. When one of them changed since a slot's last run, its
# node_modules go too: an install adds what a lockfile adds, but leaves what the
# lockfile dropped (bun's does), so a missing package would still be found.
INSTALLED_BY = [f":(glob)**/{name}" for name in (
    "bun.lock", "bun.lockb", "package-lock.json", "pnpm-lock.yaml", "yarn.lock",
    "bunfig.toml", ".npmrc", ".bun-version", ".node-version", ".nvmrc")]
TICK = 0.25

REFUSED, LOST, BUSY, SUSPECT, TIMEOUT, CANCELLED, KILLED = 2, 69, 75, 76, 124, 130, 137

ID = r"[0-9a-f]{16}"
RUN = re.compile(
    rf"run (?P<id>{ID}) (?P<project>[a-z0-9][a-z0-9_-]{{0,40}}) (?P<commit>[0-9a-f]{{40}})"
    r" (?P<base>[0-9a-f]{40}) (?P<seconds>[1-9][0-9]{0,4}) (?P<mib>[1-9][0-9]{0,5})"
    r" (?P<exclusive>[01]) (?P<wait>[0-9]{1,5}) (?P<bytes>[1-9][0-9]{0,6}) (?P<label>[\w.:+/-]{1,80})"
)
BASES = re.compile(r"bases(?: (?P<project>[a-z0-9][a-z0-9_-]{0,40}))?")  # alone: every project's, as older callers ask
ATTACH = re.compile(rf"attach (?P<id>{ID}) (?P<out>[0-9]{{1,12}}) (?P<err>[0-9]{{1,12}})")
CANCEL = re.compile(rf"cancel (?P<id>{ID})")
WITHDRAW = re.compile(rf"withdraw (?P<id>{ID})")


def refuse(why):
    print(f"remote: {why}", file=sys.stderr)
    sys.exit(REFUSED)


# ---------------------------------------------------------------- locks


def lock(path, *, wait=False):
    """A locked open file, or None if somebody else holds it. Closing unlocks;
    children do not inherit it."""
    f = open(path, "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
    except BlockingIOError:
        f.close()
        return None
    # The file may have been removed between opening and locking it.
    if not path.exists() or os.fstat(f.fileno()).st_ino != path.stat().st_ino:
        f.close()
        return lock(path, wait=wait)
    return f


@contextlib.contextmanager
def admission():
    """Held while deciding who starts, so two never take one place."""
    f = lock(STATE / "admission.lock", wait=True)
    try:
        yield
    finally:
        f.close()


def held(path):
    """Whether a live process holds this file's lock. A dead one's is removed."""
    try:
        f = open(path, "r+")
    except FileNotFoundError:
        return False
    with f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        path.unlink(missing_ok=True)
        return False


def tickets():
    return [p for p in sorted(QUEUE.iterdir()) if held(p)]


def active():
    """What runs now: {slot: what its supervisor wrote}."""
    runs = {}
    for p in sorted(ACTIVE.iterdir()):
        if held(p):
            with contextlib.suppress(ValueError, OSError):
                runs[int(p.name)] = json.loads(p.read_text())
    return runs


# ---------------------------------------------------------------- the machine


def number(path, default=None):
    try:
        return int(Path(path).read_text().strip())
    except (OSError, ValueError):
        return default


def slots():
    """0 holds the machine: nothing new starts, what runs ends as it would."""
    n = number(SLOTS, 1)
    return min(n, MAX_SLOTS) if n >= 0 else 1


def fields(path):
    with contextlib.suppress(OSError):
        return {k: int(v) for k, v in (line.split() for line in Path(path).read_text().splitlines())}
    return {}


def memory_to_give():
    """MiB that runs may declare together; a fifth is kept back."""
    limit = number(CGROUP / "memory.max")
    if limit is None:  # no limit of our own: the whole machine
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemTotal:"):
                limit = int(line.split()[1]) << 10
    return (limit >> 20) * 4 // 5


def memory_used():
    """MiB that cannot be reclaimed: programs, and files in RAM. Not page cache."""
    stat = fields(CGROUP / "memory.stat")
    return (stat.get("anon", 0) + stat.get("shmem", 0)) >> 20


def oom_kills():
    return fields(CGROUP / "memory.events").get("oom_kill", 0)


def cores():
    """How many cores the runs may use together: the container's quota, else all."""
    with contextlib.suppress(OSError, ValueError):
        quota, period = (CGROUP / "cpu.max").read_text().split()
        if quota != "max":
            return int(quota) / int(period)
    return os.cpu_count()


def ticks(pids):
    """CPU used so far by each of these processes, in clock ticks."""
    found = {}
    for pid in pids:
        with contextlib.suppress(OSError, IndexError, ValueError):
            found[pid] = sum(map(int, Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()[11:13]))
    return found


def seconds_of_cpu(usage):
    return usage.ru_utime + usage.ru_stime


def free(now):
    """The most a new run may declare beside these: what is really used leaves
    room for all of it (page cache aside, what is used is not coming back by
    itself), and what all declare stays within PROMISE times what there is."""
    most = memory_to_give()
    if not now:
        return most
    return min(most - memory_used(), int(most * PROMISE) - sum(a["mib"] for a in now.values()))


def fits(request, now):
    """Whether there is room for it beside what runs now."""
    if not slots():
        return False
    if not now:
        return True
    if request["exclusive"] or any(a["exclusive"] for a in now.values()):
        return False
    return len(now) < slots() and request["mib"] <= free(now)


def may_start(request, ahead, now):
    """Whether it may start now, though those ahead of it in the queue wait. Each
    of them keeps a reserve, its memory and its slot, that the runs passing it
    stay within: so it starts at the latest when all that ran before it has
    ended, if runs keep to what they declared."""
    if not fits(request, now):
        return False
    for waiting in ahead:
        passing = [a for a in now.values() if waiting["id"] in a.get("passed", ())]
        room = memory_to_give() - waiting["mib"] - sum(a["mib"] for a in passing)
        places = slots() - (slots() if waiting["exclusive"] else 1) - len(passing)
        if request["exclusive"] or request["mib"] > room or places < 1:
            return False
    return True


def descendants(root):
    children = {}
    for entry in os.scandir("/proc"):
        if entry.name.isdigit():
            with contextlib.suppress(OSError, IndexError):
                stat = Path(entry.path, "stat").read_text()
                parent = int(stat.rpartition(")")[2].split()[1])
                children.setdefault(parent, []).append(int(entry.name))
    found, todo = [], [root]
    while todo:
        below = children.get(todo.pop(), [])
        found += below
        todo += below
    return found


def resident(pids):
    total = 0
    for pid in pids:
        with contextlib.suppress(OSError, IndexError, ValueError):
            total += int(Path(f"/proc/{pid}/statm").read_text().split()[1])
    return total * os.sysconf("SC_PAGESIZE") >> 20


def remove_orphaned_segments():
    """System V shared memory of this user that nothing is attached to and whose
    maker is gone, as PostgreSQL's after its run was killed. The kernel keeps it
    until it is removed, and has room for 4096."""
    with contextlib.suppress(OSError, ValueError, IndexError):
        for line in Path("/proc/sysvipc/shm").read_text().splitlines()[1:]:
            f = line.split()  # key shmid perms size cpid lpid nattch uid ...
            if int(f[7]) == os.getuid() and f[6] == "0" and not Path(f"/proc/{f[4]}").exists():
                ctypes.CDLL(None).shmctl(int(f[1]), 0, None)  # IPC_RMID


def in_use():
    """Paths that processes of this user have open, map or work in, and sockets
    that something listens on."""
    found = set()
    for entry in os.scandir("/proc"):
        if not entry.name.isdigit():
            continue
        with contextlib.suppress(OSError):
            found.add(os.readlink(f"{entry.path}/cwd"))
            for fd in os.scandir(f"{entry.path}/fd"):
                with contextlib.suppress(OSError):
                    found.add(os.readlink(fd.path))
            for line in Path(entry.path, "maps").read_text().splitlines():
                if len(parts := line.split(maxsplit=5)) == 6:
                    found.add(parts[5].removesuffix(" (deleted)"))
    with contextlib.suppress(OSError):
        for line in Path("/proc/net/unix").read_text().splitlines()[1:]:
            if len(parts := line.split(maxsplit=7)) == 8:
                found.add(parts[7])
    return found


def last_change(path):
    """When anything in it last changed."""
    stamp = path.lstat().st_mtime
    if path.is_dir() and not path.is_symlink():
        for base, dirs, names in os.walk(path):
            for name in dirs + names:
                with contextlib.suppress(OSError):
                    stamp = max(stamp, os.lstat(os.path.join(base, name)).st_mtime)
    return stamp


def clear_left_files():
    """Files that runs wrote outside their own folder, as to /tmp instead of
    $TMPDIR, once no run is left that could want them: this user's, untouched
    for a while, and in use by no process."""
    with admission():
        if active():
            return
        taken = in_use()
        for folder in TEMPS:
            with contextlib.suppress(OSError):
                for entry in os.scandir(folder):
                    path = Path(entry.path)
                    with contextlib.suppress(OSError):
                        if path == SCRATCH or entry.stat(follow_symlinks=False).st_uid != os.getuid():
                            continue
                        if time.time() - last_change(path) < SETTLE or any(t == entry.path or t.startswith(entry.path + "/") for t in taken):
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            shutil.rmtree(path, onexc=Supervisor.force)
                        else:
                            path.unlink()


def files_in(folder):
    total = 0
    for base, _, names in os.walk(folder):
        for name in names:
            with contextlib.suppress(OSError):
                total += os.lstat(os.path.join(base, name)).st_blocks * 512
    return total >> 20


# ---------------------------------------------------------------- a run


class Run:
    def __init__(self, id):
        self.id = id
        self.dir = RUNS / id
        self.tmp = SCRATCH / id

    def __getattr__(self, name):
        # out, err: what it printed; note: what we tell its caller; lease: touched
        # while a caller listens; cancel, acked, withdrawn: marks; result: how it ended.
        if name in ("out", "err", "note", "lease", "cancel", "acked", "withdrawn", "result", "script", "request", "alive"):
            return self.dir / name
        raise AttributeError(name)

    def write(self, path, data):
        new = path.with_suffix(".new")
        new.write_text(data)
        new.rename(path)

    def caller_gone(self):
        try:
            return time.time() - self.lease.stat().st_mtime > GRACE
        except OSError:
            return True


class Ended(Exception):
    def __init__(self, code, kind, message=""):
        self.code, self.kind, self.message = code, kind, message


def git(*args, **kw):
    return subprocess.run(["git", "-c", "gc.auto=0", *map(str, args)], check=True, capture_output=True, text=True, **kw).stdout


def checkout(tree, commit, base):
    """The snapshot in `tree`, with nothing of earlier runs but installed
    packages, and those only while what installed them is the same. Its own
    repository, so that each slot has an origin/main."""

    def same_installs():
        try:
            git("-C", tree, "diff", "--quiet", "HEAD", commit, "--", *INSTALLED_BY)
            return True
        except subprocess.CalledProcessError:
            return False  # changed, or no earlier run to compare with

    def attempt():
        if not (tree / ".git").is_dir():
            (tree / ".git").unlink(missing_ok=True)
            tree.mkdir(parents=True, exist_ok=True)
            git("init", "-q", tree)
            (tree / ".git/objects/info/alternates").write_text(f"{REPO}/objects\n")
        for stale in (tree / ".git").glob("*.lock"):
            stale.unlink()
        git("-C", tree, "update-ref", "refs/remotes/origin/main", base)
        keep = ["-e", "node_modules"] if same_installs() else []
        git("-C", tree, "checkout", "-q", "-f", "--detach", commit)
        git("-C", tree, "clean", "-qffdx", *keep)

    try:
        attempt()
    except subprocess.CalledProcessError:
        shutil.rmtree(tree / ".git", ignore_errors=True)
        attempt()
    return git("-C", tree, "rev-parse", "HEAD^{tree}").strip()


def expendable():
    """Out of memory, a run goes before its supervisor and sshd."""
    with contextlib.suppress(OSError):
        Path("/proc/self/oom_score_adj").write_text("800")


class Supervisor:
    """One run from its place in the queue to its result. Descendants that try to
    become daemons come back to it (a subreaper), so nothing outlives a run."""

    def __init__(self, run, request):
        self.run, self.request = run, request
        self.slot = self.slot_lock = self.ticket = None
        self.overlapped = set()
        self.slept = False
        self.warned = False
        self.peak = 0
        self.cpu = 0.0
        self.mono, self.wall = time.monotonic(), time.time()

    def note(self, text):
        with open(self.run.note, "a") as f:
            f.write(text + "\n")

    def tick(self):
        """Every quarter second: notice a machine that slept, a caller that left."""
        mono, wall = time.monotonic(), time.time()
        if wall - self.wall - (mono - self.mono) > 20 or mono - self.mono > 30:
            self.slept = True
            with contextlib.suppress(OSError):
                os.utime(self.run.lease)  # the caller could not have been heard
        self.mono, self.wall = mono, wall
        if not self.warned and RECLAIM.exists():
            self.warned = True
            self.note(TAKEN_BACK)
        if self.run.cancel.exists():
            raise Ended(CANCELLED, "cancelled")
        if self.run.caller_gone():
            raise Ended(LOST, "abandoned", "nobody was listening any more")

    # -- the queue: first in, first out among those that may start. A smaller one
    # may pass one that does not fit yet, within the reserve that one keeps.

    def admit(self):
        r = self.request
        limit = memory_to_give()
        if r["mib"] > limit:
            raise Ended(REFUSED, "refused", f"{r['mib']} MiB asked, {limit} MiB is the most one run may have")
        path = QUEUE / f"{time.time_ns():020d}-{self.run.id}"
        self.ticket = lock(path)
        deadline, told = time.monotonic() + r["wait"], False
        try:
            while not self.start():
                if time.monotonic() >= deadline:
                    raise Ended(BUSY, "busy", f"still busy after {r['wait']} seconds")
                if not told:
                    told = True
                    self.note("remote: other commands are running or waiting; this one is in the queue")
                self.tick()
                time.sleep(TICK)
        finally:
            path.unlink(missing_ok=True)
            self.ticket.close()

    def start(self):
        r = self.request
        with admission():
            if self.run.withdrawn.exists():  # under the same lock as `withdraw`: it never starts after
                raise Ended(BUSY, "withdrawn", "taken back before it started, to run where there is room")
            now, ahead = active(), []
            for ticket in tickets():  # those that came before
                id = ticket.name.partition("-")[2]
                if id == self.run.id:
                    break
                with contextlib.suppress(OSError, ValueError):
                    before = json.loads(Run(id).request.read_text()) | {"id": id}
                    if may_start(before, ahead, now):
                        return False  # it goes first
                    ahead.append(before)
            if not may_start(r, ahead, now):
                return False
            for slot in range(1 if r["exclusive"] else slots()):
                f = lock(ACTIVE / str(slot))
                if f is None:
                    continue
                f.seek(0)
                f.truncate()
                f.write(json.dumps({
                    "id": self.run.id, "mib": r["mib"], "exclusive": bool(r["exclusive"]),
                    "label": r["label"], "since": time.time(), "pid": os.getpid(),
                    "passed": [a["id"] for a in ahead],
                }))
                f.flush()
                self.slot, self.slot_lock = slot, f
                return True
            return False

    # -- the run

    def execute(self):
        r, run = self.request, self.run
        tmp = run.tmp
        tmp.mkdir(mode=0o700)
        name = r["project"] if self.slot == 0 else f"{r['project']}.{self.slot}"
        tree = TREES / name
        tree_id = checkout(tree, r["commit"], r["base"])
        kills = oom_kills()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("SSH_", "GIT_"))}
        env |= {
            "TMPDIR": str(tmp), "REMOTE_PROJECT": r["project"], "REMOTE_SLOT": str(self.slot),
            "REMOTE_RUN": run.id, "REMOTE_TREE": tree_id,
        }
        started, before = time.monotonic(), resource.getrusage(resource.RUSAGE_CHILDREN)
        p = subprocess.Popen(
            ["bash", str(run.script)], cwd=tree, env=env,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            start_new_session=True, preexec_fn=expendable,
        )
        try:
            status = self.follow(p, started + r["seconds"])
        finally:
            leftover = self.kill_all()
            # Everything below this supervisor has been reaped by now, so its children's
            # usage is the run's: the processes that ended along the way included.
            self.cpu = seconds_of_cpu(resource.getrusage(resource.RUSAGE_CHILDREN)) - seconds_of_cpu(before)
            remove_orphaned_segments()
        code = os.waitstatus_to_exitcode(status)
        code = 128 - code if code < 0 else code
        ran = time.monotonic() - started
        if code and self.slept:
            raise Ended(LOST, "slept", "the machine slept during the run, so its failure says nothing")
        if code and oom_kills() > kills:
            if self.overlapped:
                raise Ended(SUSPECT, "suspect", "something was killed for memory while this ran beside others: run it again, alone (-x) if it repeats")
            raise Ended(KILLED, "memory", "killed for memory")
        if leftover:
            self.note(f"remote: {len(leftover)} processes could not be stopped; their slot stays closed until they end")
        over = f", MORE than the {r['mib']} declared: say -m {-(-self.peak // 1024)}G" if self.peak > r["mib"] else ""
        raise Ended(code, "exit", f"tree {tree_id[:12]} ({r['label']}), {ran:.0f} s, {self.cpu:.0f} s of CPU, {self.peak} MiB at most{over}")

    def follow(self, p, deadline):
        selector = selectors.DefaultSelector()
        for stream, path in ((p.stdout, self.run.out), (p.stderr, self.run.err)):
            os.set_blocking(stream.fileno(), False)
            selector.register(stream, selectors.EVENT_READ, [open(path, "ab", buffering=0), 0])
        status, measured = None, 0.0
        while status is None:
            self.copy(selector, TICK)
            self.tick()
            now = time.monotonic()
            if now > deadline:
                raise Ended(TIMEOUT, "timeout", f"stopped after {self.request['seconds']} seconds")
            self.overlapped |= {a["id"] for a in active().values()} - {self.run.id}
            if now - measured > 2:
                measured = now
                self.peak = max(self.peak, resident(descendants(os.getpid())) + files_in(self.run.tmp))
            status = self.reap(p.pid)
        self.copy(selector, 0)  # what is still in the pipes; a daemon may hold them open
        return status

    @staticmethod
    def copy(selector, timeout):
        while events := selector.select(timeout):
            timeout = 0
            for key, _ in events:
                file, written = key.data
                try:
                    data = os.read(key.fileobj.fileno(), 1 << 16)
                except BlockingIOError:
                    continue
                if not data:
                    selector.unregister(key.fileobj)
                elif written < OUTPUT_MAX:
                    key.data[1] += file.write(data[: OUTPUT_MAX - written])
                    if key.data[1] >= OUTPUT_MAX:
                        file.write(b"\nremote: the rest of this output was dropped\n")
            if not selector.get_map():
                break
        if not selector.get_map():
            time.sleep(timeout)

    @staticmethod
    def reap(main=None):
        """Collects whatever ended; returns the main process's status if it did."""
        status = None
        with contextlib.suppress(ChildProcessError):
            while True:
                pid, s = os.waitpid(-1, os.WNOHANG)
                if pid == 0:
                    break
                if pid == main:
                    status = s
        return status

    def kill_all(self, patience=10):
        end = time.monotonic() + patience
        while True:
            left = descendants(os.getpid())
            if not left or time.monotonic() > end:
                return left
            for pid in left:
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
            self.reap()
            time.sleep(0.02)

    # -- all of it

    def main(self):
        began = time.time()
        queued = ended = None
        try:
            self.admit()
            queued = time.time() - began
            self.note(f"remote: started (slot {self.slot}, waited {queued:.0f} s)")
            self.execute()
        except Ended as e:
            ended = e
        except subprocess.CalledProcessError as e:
            ended = Ended(LOST, "broken", f"could not prepare the checkout: {(e.stderr or '').strip()[-300:]}")
        except Exception as e:  # never leave a caller waiting for a result
            ended = Ended(LOST, "broken", f"{type(e).__name__}: {e}")
        line = {
            "at": round(began), "id": self.run.id,
            **{k: self.request[k] for k in ("project", "label", "mib", "exclusive")},
            "slot": self.slot, "queued": queued and round(queued, 1), "total": round(time.time() - began, 1),
            "peak": self.peak, "cpu": round(self.cpu, 1), "beside": len(self.overlapped),
            "kind": ended.kind, "code": ended.code,
        }
        with open(HISTORY, "a") as f:
            f.write(json.dumps(line) + "\n")
        self.run.write(self.run.result, json.dumps({"code": ended.code, "kind": ended.kind, "message": ended.message}))
        shutil.rmtree(self.run.tmp, onexc=self.force)
        while self.kill_all(1):  # the slot stays ours while anything of ours lives
            pass
        if self.slot_lock:
            self.tidy()
            (ACTIVE / str(self.slot)).unlink(missing_ok=True)
            self.slot_lock.close()
            with contextlib.suppress(OSError):
                clear_left_files()
        end = time.monotonic() + KEEP
        while time.monotonic() < end and not self.run.acked.exists():
            time.sleep(TICK)
        shutil.rmtree(self.run.dir, ignore_errors=True)

    def tidy(self):
        """The snapshot's name goes; its files stay for a while, as what the next
        one is compared with, until there are too many of them."""
        with contextlib.suppress(subprocess.CalledProcessError), admission():
            git("-C", REPO, "update-ref", "-d", f"refs/runs/{self.run.id}")
            kept = {}
            for ref in git("-C", REPO, "for-each-ref", "--sort=-refname", "--format=%(refname)", "refs/bases").split():
                project = ref.rpartition("/")[0]  # newest first within each, by when its commit was made
                kept[project] = kept.get(project, 0) + 1
                if kept[project] > BASES_KEPT:
                    git("-C", REPO, "update-ref", "-d", ref)
            if files_in(REPO) > REPO_MAX_MIB and len(active()) == 1 and not tickets():
                git("-C", REPO, "gc", "-q", "--prune=now")

    @staticmethod
    def force(function, path, _):
        with contextlib.suppress(OSError):
            os.chmod(os.path.dirname(path), 0o700)
            os.chmod(path, 0o700)
            function(path)


# ---------------------------------------------------------------- requests


def sweep():
    """What runs left whose supervisor died, as when the container stopped."""
    for folder in (RUNS, SCRATCH):
        for p in folder.iterdir():
            run = Run(p.name)
            with contextlib.suppress(OSError):
                if time.time() - p.stat().st_mtime > 60 and not held(run.alive):
                    if folder is SCRATCH or time.time() - p.stat().st_mtime > KEEP:
                        shutil.rmtree(p, onexc=Supervisor.force)


def submit(m, script):
    sweep()
    run = Run(m["id"])
    request = {k: int(m[k]) for k in ("seconds", "mib", "exclusive", "wait")} | {k: m[k] for k in ("project", "commit", "base", "label")}
    try:
        run.dir.mkdir(mode=0o700)
    except FileExistsError:
        return run  # the same request again, after a lost connection
    run.script.write_bytes(script)
    run.request.write_text(json.dumps(request))
    for p in (run.out, run.err, run.note, run.lease):
        p.touch()
    alive = lock(run.alive)  # before the split, so it never looks dead
    if os.fork():
        os.wait()
        alive.close()  # the supervisor's copy keeps it locked
        return run
    os.setsid()
    if os.fork():
        os._exit(0)
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(null, fd)
    os.closerange(3, alive.fileno())
    os.closerange(alive.fileno() + 1, 256)
    ctypes.CDLL(None).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER
    for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM, signal.SIGPIPE):
        signal.signal(s, signal.SIG_IGN if s != signal.SIGTERM else signal.SIG_DFL)
    try:
        Supervisor(run, request).main()
    finally:
        os._exit(0)  # unlocks


def attach(run, out, err):
    """Frames on the output: a kind, a length, the bytes. Kinds: o and e are the
    run's output and errors, m is from us, h is a heartbeat, d is the result."""
    if not run.dir.is_dir():
        frame(b"d", json.dumps({"code": LOST, "kind": "lost", "message": "that run is not known here any more"}).encode())
        return
    offsets = {run.out: [b"o", out], run.err: [b"e", err], run.note: [b"m", 0]}
    beat = 0.0
    deaf = selectors.DefaultSelector()
    deaf.register(sys.stdin.buffer, selectors.EVENT_READ)
    threading.Thread(target=listening, args=(run,), daemon=True).start()
    while True:
        finished = run.result.exists()  # before reading, so nothing after it is missed
        for path, state in offsets.items():
            with contextlib.suppress(OSError), open(path, "rb") as f:
                f.seek(state[1])
                while data := f.read(1 << 16):
                    frame(state[0], data)
                    state[1] += len(data)
        if finished:
            frame(b"d", run.result.read_bytes())
            # The caller closes its end once it has the result.
            if deaf.select(10) and not sys.stdin.buffer.read1(1):
                run.acked.touch()
            return
        if not held_by_supervisor(run):
            frame(b"d", json.dumps({"code": LOST, "kind": "lost", "message": "its supervisor is gone"}).encode())
            return
        if time.monotonic() - beat > 5:
            beat = time.monotonic()
            frame(b"h", b"")
        if deaf.select(TICK) and not sys.stdin.buffer.read1(4096):
            return  # the caller is gone; it may come back within the grace


def listening(run):
    """Apart from the output, which may wait for a slow reader."""
    while True:
        with contextlib.suppress(OSError):
            os.utime(run.lease)
        time.sleep(1)


def held_by_supervisor(run):
    try:
        with open(run.alive, "r+") as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return run.result.exists()
    except BlockingIOError:
        return True
    except OSError:  # not there yet: it has a moment to appear
        return time.time() - run.request.stat().st_mtime < 5


def frame(kind, data):
    try:
        sys.stdout.buffer.write(kind + struct.pack(">I", len(data)) + data)
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        os._exit(0)


def room():
    """How full the machine is, for a caller choosing between machines: what runs,
    what waits, and the most a new run could declare now, as `fits` sees it."""
    runs = active()
    print(json.dumps({
        "slots": slots(), "running": len(runs), "alone": any(a["exclusive"] for a in runs.values()),
        "waiting": len(tickets()), "free": free(runs), "most": memory_to_give(),
    }))


def status():
    """What runs and waits, and how busy the machine is: CPU is measured over one second."""
    runs, line = active(), tickets()
    below = {slot: descendants(a["pid"]) for slot, a in runs.items() if a.get("pid")}
    first, used, at = {slot: ticks(pids) for slot, pids in below.items()}, fields(CGROUP / "cpu.stat").get("usage_usec"), time.monotonic()
    time.sleep(1)
    then, used2, span = {slot: ticks(below[slot]) for slot in below}, fields(CGROUP / "cpu.stat").get("usage_usec"), time.monotonic() - at
    busy = f"cpu {(used2 - used) / 1e6 / span:.1f} of {cores():g} cores" if used is not None and used2 is not None else f"{cores():g} cores"
    most = memory_to_give()
    print(
        f"slots {slots()} (file {SLOTS}), memory to give out {most} MiB, in use {memory_used()} MiB, "
        f"declared {sum(a['mib'] for a in runs.values())} of {int(most * PROMISE)} MiB"
    )
    print(f"{busy}, load {os.getloadavg()[0]:.1f} (the whole machine it runs on)")
    for slot, a in runs.items():
        now = ""
        if slot in then:  # processes that ended within the second are not counted here
            share = sum(t - first[slot].get(pid, 0) for pid, t in then[slot].items()) / os.sysconf("SC_CLK_TCK") / span
            now = f"; now {share:.1f} cores, {resident(then[slot])} MiB"
        print(f"  slot {slot}: {a['label']}, {a['mib']} MiB{', alone' if a['exclusive'] else ''}, {time.time() - a['since']:.0f} s{now}")
    print(f"waiting: {len(line)}")
    with contextlib.suppress(OSError):
        for text in HISTORY.read_text().splitlines()[-10:]:
            h = json.loads(text)
            ran = h["total"] - (h["queued"] or 0)
            cpu = f", cpu {h['cpu']} s ({h['cpu'] / ran:.1f} cores)" if h.get("cpu") and ran > 0 else ""
            print(
                f"  {time.strftime('%d %b %H:%M', time.localtime(h['at']))} {h['kind']} {h['code']} {h['label']}: "
                f"waited {h['queued']} s, {h['total']} s in all, {h['peak']} of {h['mib']} MiB{cpu}, beside {h['beside']}"
            )


def withdraw(run):
    """A run that waits is taken back, so that its caller sends it to a machine with
    room; one that has started is not. Decided under the lock that starts runs."""
    with admission():
        if not run.request.exists():
            return "unknown"
        if run.result.exists() or any(a.get("id") == run.id for a in active().values()):
            return "started"
        run.withdrawn.touch()
        return "withdrawn"


def main():
    request = os.environ.get("SSH_ORIGINAL_COMMAND", "")
    for p in (QUEUE, ACTIVE, TREES, RUNS, SCRATCH):
        p.mkdir(parents=True, exist_ok=True)
    # Runs' TMPDIRs are in it: no one else may do anything there, whatever made it
    # in a new /tmp (one was found open to all, which a project's checks refuse).
    SCRATCH.chmod(SCRATCH.stat().st_mode & 0o700)
    if not REPO.is_dir():
        with admission():
            if not REPO.is_dir():
                git("init", "-q", "--bare", f"{REPO}.new")
                os.rename(f"{REPO}.new", REPO)
    if request.startswith("git-receive-pack "):  # whatever path was asked for
        os.environ |= {
            "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": HOOKS,
            "GIT_CONFIG_KEY_1": "receive.autogc", "GIT_CONFIG_VALUE_1": "false",
        }
        os.execvp("git", ["git", "receive-pack", str(REPO)])
    elif m := BASES.fullmatch(request):
        print(git(
            "-C", REPO, "for-each-ref", "--sort=-refname", f"--count={BASES_KEPT}",
            "--format=%(refname:lstrip=2)", f"refs/bases/{m['project'] or ''}".rstrip("/"),
        ), end="")
    elif request == "status":
        status()
    elif request == "room":
        room()
    elif m := RUN.fullmatch(request):
        script = sys.stdin.buffer.read(int(m["bytes"]))
        if len(script) != int(m["bytes"]):
            refuse("the script did not arrive whole")
        if subprocess.run(["git", "-C", str(REPO), "cat-file", "-e", m["commit"] + "^{commit}"], stderr=subprocess.DEVNULL).returncode:
            refuse("no such snapshot")
        attach(submit(m, script), 0, 0)
    elif m := ATTACH.fullmatch(request):
        attach(Run(m["id"]), int(m["out"]), int(m["err"]))
    elif m := CANCEL.fullmatch(request):
        with contextlib.suppress(OSError):
            Run(m["id"]).cancel.touch()
    elif m := WITHDRAW.fullmatch(request):
        print(withdraw(Run(m["id"])))
    else:
        refuse("unknown request")


main()
