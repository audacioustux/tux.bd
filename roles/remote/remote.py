#!/usr/bin/env python3
"""remote [OPTIONS] COMMAND [ARGUMENT...]

Runs a command on another machine, in a copy of this repository's files. Output
and exit code come back; files it makes do not.

  -t SECONDS      stop it after this long (default 3600)
  -m SIZE         memory it needs, such as 6G or 800M (default 4G)
  -x              alone on the machine
  --wait SECONDS  give up after waiting this long for a place (default 600)
  --again         if the machine is lost while it runs, run it once more on
                  another: only for a command that is safe to run twice
  --commit        exactly HEAD: refuse if a tracked file is changed
  --untracked     send new files too, those git does not ignore
  --tracked-only  leave new files out
  --status        what runs and waits on each machine
  -h, --help

Inside a relay job (RELAY_JOB), its calls run one at a time: the next waits for
the one before it to end.

New files that are not ignored need one of the last two choices: a forgotten test
must not pass by being left out, nor a draft travel by accident. Tracked .env
files, keys and dumps are never sent.

Exit codes: the command's own, and 2 refused, 69 the machine was not reached or
was lost, 75 still busy after --wait or the project could not be set up there,
76 something was killed for memory while commands ran side by side, 124 past -t,
130 cancelled, 137 killed for memory. On 2, 69, 75 and 76 the command gave no
verdict. It never runs here instead. One that waits in a queue goes to another
machine of the pool as soon as that has room for it, and one that waited on a
spot unit AWS takes back goes to another by itself: neither had started. A
machine woken for a run is given the time it takes to start, within --wait.
"""

import contextlib
import errno
import fcntl
import json
import os
import random
import re
import secrets
import shlex
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HOME = Path(os.environ.get("REMOTE_HOME", Path.home() / ".local/share/remote"))  # key, known_hosts, address, PROJECT.sh
RETRY = float(os.environ.get("REMOTE_RETRY", 50))  # seconds to come back in; the machine waits 60
STATE = Path(os.environ.get("REMOTE_STATE", Path.home() / ".local/state/remote"))  # which machines slept, and when they were woken
WAKE_WAITING = int(os.environ.get("REMOTE_WAKE_WAITING", 2))  # runs waiting, with no room anywhere, before a sleeping machine is woken
WAKE_PAUSE = 300  # seconds a woken machine has to answer before another is woken
WAKE_AGAIN = 3600  # seconds before one that did not answer after three wakes in a row is woken again
BOOT = float(os.environ.get("REMOTE_BOOT", 900))  # seconds a woken machine may take to answer: a unit's first start after an update builds its devbox
MOVE_EVERY = float(os.environ.get("REMOTE_MOVE_EVERY", 60))  # seconds between looks for room elsewhere while a run waits
MOVES = 10  # times one run may move before it stays where it waits
SENDS = int(os.environ.get("REMOTE_SENDS", 3))  # sends at once from this machine: each packs what changed, often a hundred MB
REFUSED, LOST, CANCELLED = 2, 69, 130

EXAMPLES = r"\.env\.(example|sample|template|dist)$"
PRIVATE = re.compile(r"(^|/)\.env($|\.)|\.(pem|key|p12|pfx|kdbx|dump)$|(^|/)id_(rsa|dsa|ecdsa|ed25519)$")


class Stop(Exception):
    def __init__(self, code, message=""):
        self.code, self.message = code, message


def say(text):
    print(f"remote: {text}", file=sys.stderr, flush=True)


def options(argv):
    o = {"seconds": 3600, "mib": 4096, "exclusive": 0, "wait": 600, "new": None, "commit": False, "status": False, "again": False}
    args = list(argv)

    def value(name):
        if not args:
            raise Stop(REFUSED, f"{name} needs a value")
        return args.pop(0)

    while args and args[0].startswith("-"):
        a = args.pop(0)
        if a == "--":
            break
        if a in ("-h", "--help"):
            print(__doc__.strip())
            raise Stop(0)
        elif a in ("-t", "--wait"):
            v = value(a)
            if not re.fullmatch(r"[0-9]{1,5}", v) or (a == "-t" and int(v) == 0):
                raise Stop(REFUSED, f"{a} {v}: seconds, please")
            o["seconds" if a == "-t" else "wait"] = int(v)
        elif a == "-m":
            v = value(a)
            m = re.fullmatch(r"([1-9][0-9]{0,5})([GM])", v)
            if not m:
                raise Stop(REFUSED, f"-m {v}: such as 6G or 800M, please")
            o["mib"] = int(m[1]) << (10 if m[2] == "G" else 0)
        elif a == "-x":
            o["exclusive"] = 1
        elif a == "--commit":
            o["commit"] = True
        elif a == "--again":
            o["again"] = True
        elif a in ("--untracked", "--tracked-only"):
            o["new"] = a
        elif a == "--status":
            o["status"] = True
        else:
            raise Stop(REFUSED, f"unknown option {a} (remote --help)")
    if not args and not o["status"]:
        print(__doc__.strip(), file=sys.stderr)
        raise Stop(REFUSED)
    return o, args


def out(*args, **kw):
    return subprocess.run(list(map(str, args)), check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL, **kw).stdout.strip()


def few(names):
    return ", ".join(names[:5]) + (f" and {len(names) - 5} more" if len(names) > 5 else "")


class Machine:
    """ssh to one machine, over one connection as long as that lives."""

    def __init__(self, work, line):
        *name, address, port = line.split()
        self.name = name[0] if name else "remote"
        self.address, self.control = address, work / f"ssh-{self.name}"
        wake = HOME / "wake" / self.name  # a machine that can be woken may be asleep
        self.wake = wake if os.access(wake, os.X_OK) else None
        self.options = [
            "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-i", str(HOME / "key"),
            "-o", f"UserKnownHostsFile={HOME / 'known_hosts'}", "-o", f"HostKeyAlias={self.name}",
            "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=20",
            "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
            "-o", "LogLevel=ERROR", "-F", "none", "-p", port,
            "-o", f"ControlPath={self.control}",
        ]
        self.master = None
        self.patience = RETRY  # seconds to come back in; more for one being woken
        self.waker = None  # its wake, when this client woke it

    def ssh(self, *more):
        return ["ssh", *self.options, "-o", "ControlMaster=no", *more]

    def connect(self):
        """One connection for all that follows; without it each makes its own."""
        self.close()
        self.master = subprocess.Popen(
            ["ssh", *self.options, "-M", "-N", self.address],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        end = time.monotonic() + 25
        while time.monotonic() < end and self.master.poll() is None and not self.control.exists():
            time.sleep(0.05)

    def close(self):
        if self.master:
            self.master.terminate()
            self.master.wait()
        with contextlib.suppress(FileNotFoundError):
            self.control.unlink()

    def again(self, what, attempt):
        """`attempt` until it works, for a while: Wi-Fi drops, and a woken machine
        takes minutes to start. A wake that AWS refused ends the wait at once."""
        end, pause = time.monotonic() + self.patience, 1
        while True:
            r = attempt()
            if r.returncode == 0:
                return r.stdout
            text = r.stderr or ""
            # git and ssh print the cause above their last line ("the remote end hung up")
            error = " | ".join(text.strip().splitlines()[-4:]) or f"ssh ended with {r.returncode}"
            if "Permission denied" in text or "Host key verification failed" in text:
                raise Stop(LOST, f"the machine does not let this key in, or is another one ({error}); nothing ran")
            raced = any(t in text for t in ("cannot lock ref", "already exists", "failed to update ref"))
            dropped = any(t in text for t in (
                "Could not read from remote repository", "the remote end hung up",
                "unexpected disconnect while reading sideband packet",
            ))
            if r.returncode != 255 and not raced and not dropped:
                raise Stop(REFUSED, f"{what}: {error}")
            if self.waker and self.waker.poll():
                raise Stop(LOST, f"{self.name} did not start: its wake ended {self.waker.returncode} (the reason is in {STATE / 'wake.log'}); nothing ran")
            if time.monotonic() > end:
                raise Stop(LOST, f"cannot reach the machine ({error}); nothing ran")
            time.sleep(pause)
            if not raced:
                pause = min(pause * 2, 10)
                self.connect()

    def request(self, command, timeout=None):
        return subprocess.run(
            self.ssh(self.address, command), stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=timeout,
        )

    def ask(self, request):
        return self.again(request.split()[0], lambda: self.request(request))

    def once(self, request):
        """One try, for looking around: the result, or None."""
        with contextlib.suppress(subprocess.TimeoutExpired):
            r = self.request(request, timeout=30)
            return r.stdout if r.returncode == 0 else None


def machines(work):
    """The machines, one a line in `address`: NAME USER@HOST PORT."""
    lines = [x for x in (HOME / "address").read_text().splitlines() if x.strip() and not x.startswith("#")]
    return [Machine(work, x) for x in lines]


def each(workers, function, connect=True):
    """`function` on every machine at once; their results in the same order. With
    connect, each keeps a connection for what follows."""
    results = [None] * len(workers)

    def one(i):
        with contextlib.suppress(Exception):  # an answer it could not give is None
            if connect:
                workers[i].connect()
            results[i] = function(workers[i])

    threads = [threading.Thread(target=one, args=(i,), daemon=True) for i in range(len(workers))]
    end = time.monotonic() + 60
    for t in threads:
        t.start()
    for t in threads:
        t.join(max(0, end - time.monotonic()))
    return list(results)


def choose(workers, o):
    """Where a run goes: of the machines it fits on now, the one with the most
    memory free, those that are always there before those that can be woken; if
    none, the one with the fewest waiting. One that does not answer is left out,
    unless none does: then the first, which is tried for a while as when there is
    only one. When runs queue with no room anywhere, or nothing answers, a sleeping
    one is woken; with nothing else, the run goes to it. So is one alone that can
    be woken (a pool of one spot unit): it is asked first, as it may be asleep."""
    if len(workers) == 1 and not workers[0].wake:
        workers[0].connect()
        return workers[0]

    awake = [m for m in workers if not (m.wake and asleep(m))]
    rooms = dict.fromkeys(workers) | dict(zip(awake, each(awake, room)))
    for m in workers:
        if m.wake:
            slept(m, rooms[m] is None)
    answered = [m for m in workers if rooms[m] and o["mib"] <= rooms[m]["most"]] or [m for m in workers if rooms[m]]

    def now(m):
        return fits(rooms[m], o)

    def rank(m):
        ready = now(m)
        return (not ready, ready and m.wake is not None, rooms[m]["waiting"], -rooms[m]["free"])

    waking = None
    if not any(now(m) for m in answered) and (not answered or sum(rooms[m]["waiting"] for m in answered) >= WAKE_WAITING):
        sleeping = [m for m in workers if m.wake and rooms[m] is None]
        waking = wake(sleeping, "runs are waiting and there is no room" if answered else "nothing else answers")
    best = min(answered, key=rank) if answered else waking or workers[0]
    if best is waking:  # it starts: as long as that takes, within the wait
        best.patience = max(RETRY, min(BOOT, o["wait"]))
    elif best.wake and rooms[best] is None and failed(best) >= 3:
        # Not woken: its last wakes did not bring it up, so it waits out WAKE_AGAIN. What answers
        # at its address meanwhile (a tunnel with nothing behind it) is not the machine refusing.
        again = time.strftime("%H:%M", time.localtime(mark(best, "woken") + WAKE_AGAIN))
        say(f"{best.name} is asleep and its last {failed(best)} wakes did not bring it up (why: {STATE / 'wake.log'}); it is woken again after {again}")
    for m in workers:
        if m is not best:
            m.close()
    if not best.control.exists():
        best.connect()
    say(f"on {best.name}")
    return best


def room(m):
    """How full it is, as it says; None if it did not answer."""
    with contextlib.suppress(subprocess.TimeoutExpired, ValueError):
        r = m.request("room", timeout=30)
        if r.returncode == REFUSED:  # older: it runs, but cannot say how full it is
            return {"slots": 0, "running": 0, "alone": False, "waiting": 0, "free": 0, "most": 1 << 30}
        if r.returncode == 0:
            return json.loads(r.stdout)
    return None


def fits(a, o):
    """Whether a run starts there now: a place, its memory, and no queue before it."""
    return a["running"] < a["slots"] and not a["alone"] and not (o["exclusive"] and a["running"]) and o["mib"] <= a["free"] and not a["waiting"]


def mark(m, what):
    """When it last was `what` (asleep, woken, answered); 0 for never."""
    try:
        return (STATE / f"{what}-{m.name}").stat().st_mtime
    except OSError:
        return 0


def touch(m, what):
    """Marks it; where the state cannot be written (a sandbox's read-only home),
    the run goes on without the mark, deciding from what the others left."""
    with contextlib.suppress(OSError):
        STATE.mkdir(parents=True, exist_ok=True)
        (STATE / f"{what}-{m.name}").touch()


def asleep(m):
    """Whether it did not answer lately, and has not been woken since: then it is
    not asked again for a minute, so that a sleeping machine costs runs nothing."""
    since = mark(m, "asleep")
    return mark(m, "woken") < since and time.time() - since < 60


def slept(m, yes):
    if not yes:
        touch(m, "answered")
        with contextlib.suppress(OSError):
            (STATE / f"asleep-{m.name}").unlink(missing_ok=True)
    elif not asleep(m):
        touch(m, "asleep")


def failed(m):
    """Wakes in a row that it did not answer after."""
    if mark(m, "answered") >= mark(m, "woken"):
        return 0
    with contextlib.suppress(OSError, ValueError):
        return int((STATE / f"woken-{m.name}").read_text())
    return 1


def wake(sleeping, why):
    """Wakes one of them, and returns the one coming up, if any. One at a time:
    none while one woken lately has yet to answer; else the one woken longest
    ago, so that one that cannot start (no spot capacity in its zone) does not
    keep the others asleep. One that did not answer after three wakes in a row
    waits an hour: a machine that cannot come up is not paid for again and again."""
    if not sleeping:
        return None
    with contextlib.ExitStack() as held:
        # Clients at once wake one machine, not one each. Where the state cannot
        # be written (a sandbox's read-only home), this client decides alone.
        with contextlib.suppress(OSError):
            STATE.mkdir(parents=True, exist_ok=True)
            fcntl.flock(held.enter_context(open(STATE / "wake.lock", "a")), fcntl.LOCK_EX)
        t = time.time()
        coming = [m for m in sleeping if t - mark(m, "woken") < WAKE_PAUSE]
        if coming:
            return coming[0]
        ready = [m for m in sleeping if t - mark(m, "woken") >= (WAKE_AGAIN if failed(m) >= 3 else WAKE_PAUSE)]
        if not ready:
            return None
        m = min(ready, key=lambda m: mark(m, "woken"))
        with contextlib.suppress(OSError):
            (STATE / f"woken-{m.name}").write_text(str(failed(m) + 1))
    try:
        log = open(STATE / "wake.log", "a")
    except OSError:  # unrecorded where the state cannot be written
        log = open(os.devnull, "a")
    try:
        with log:
            m.waker = subprocess.Popen([str(m.wake)], stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    except OSError as e:
        say(f"cannot wake {m.name}: {e}")
        return None
    say(f"waking {m.name}: {why}")
    return m


def snapshot(o, work):
    """The files to send, as a commit on a starting point, in a store of their own:
    nothing in this repository changes, and a read-only one works."""
    if o["commit"] and out("git", "status", "--porcelain", "--untracked-files=no"):
        raise Stop(REFUSED, "--commit, but tracked files are changed")
    new = [n for n in out("git", "ls-files", "--others", "--exclude-standard", "-z").split("\0") if n]
    if new and not o["new"]:
        raise Stop(REFUSED, f"{len(new)} new files are neither committed nor ignored ({few(new)}): commit them, or say --untracked or --tracked-only")
    env = os.environ | {
        "GIT_INDEX_FILE": str(work / "index"),
        "GIT_OBJECT_DIRECTORY": str(work / "objects"),
        "GIT_ALTERNATE_OBJECT_DIRECTORIES": out("git", "rev-parse", "--path-format=absolute", "--git-path", "objects"),
    }
    for who in ("AUTHOR", "COMMITTER"):  # the same commit in every clone
        env |= {f"GIT_{who}_NAME": "remote", f"GIT_{who}_EMAIL": "remote", f"GIT_{who}_DATE": "@0 +0000"}
    (work / "objects").mkdir()
    git = [
        "git", "-c", "gc.auto=0", "-c", "pack.windowMemory=64m", "-c", "core.hooksPath=/dev/null",
        "-c", "push.followTags=false", "-c", "push.recurseSubmodules=no", "-c", "advice.addEmbeddedRepo=false",
    ]
    index = Path(out("git", "rev-parse", "--path-format=absolute", "--git-path", "index"))
    if o["commit"] or not index.exists():
        out(*git, "read-tree", "HEAD", env=env)
    else:
        (work / "index").write_bytes(index.read_bytes())
        out(*git, "add", "--update" if o["new"] == "--tracked-only" else "--all", "--", ".", env=env)
    private = [n for n in out(*git, "ls-files", "-z", env=env).split("\0") if PRIVATE.search(n) and not re.search(EXAMPLES, n)]
    if private:
        raise Stop(REFUSED, f"not sending what looks private: {few(private)}")
    tree = out(*git, "write-tree", env=env)
    try:
        start = out("git", "merge-base", "HEAD", "refs/remotes/origin/main")
    except subprocess.CalledProcessError:
        start = out("git", "rev-parse", "HEAD")

    def base(commit):  # no history and no dates, so every clone makes the same one
        return out(*git, "commit-tree", f"{commit}^{{tree}}", "-m", "base", env=env)

    commit = out(*git, "commit-tree", tree, "-p", base(start), "-m", "snapshot", env=env)
    head = out("git", "rev-parse", "--short=12", "HEAD")
    label = head + ("" if tree == out("git", "rev-parse", "HEAD^{tree}") else "+changes")
    return {"git": git, "env": env, "base": base, "start": start, "commit": commit, "tree": tree, "label": label}


@contextlib.contextmanager
def turn():
    """One of SENDS turns among this user's clients on this machine, waited for.
    A turn is a name in Linux's abstract socket space: it needs no file, so a
    client in a sandbox with a read-only home takes part, and the kernel frees it
    when its holder ends, however it ends. Where there is no such space, no limit."""
    def take(held):
        for i in range(max(1, SENDS)):
            try:
                held.bind(f"\0remote-send-{os.getuid()}-{i}")
                return True
            except OSError as e:
                if e.errno != errno.EADDRINUSE:
                    return True
        return False

    with socket.socket(socket.AF_UNIX) as held:
        while not take(held):
            time.sleep(0.5)
        yield


def send(machine, s, id, project):
    # A starting point that is there already saves sending its files again: this
    # one's own, else the newest few of the project's that can be made here. The
    # push walks every one made, so not all of them.
    there = [name.rpartition("/")[2].partition("-")[2] for name in machine.ask(f"bases {project}").split()]
    if s["start"] not in there:
        made = 0
        for start in there:
            with contextlib.suppress(subprocess.CalledProcessError):
                s["base"](start)
                made += 1
            if made == 3:
                break
    when = out("git", "show", "-s", "--format=%ct", s["start"])
    base = s["base"](s["start"])
    env = s["env"] | {"GIT_SSH_COMMAND": shlex.join(machine.ssh()), "GIT_SSH_VARIANT": "ssh"}
    refs = [f"{base}:refs/bases/{project}/{when}-{s['start']}", f"{s['commit']}:refs/runs/{id}"]
    push = [*s["git"], "push", "-q", "--no-verify", f"ssh://{machine.address}/repo", *refs]

    def attempt():
        with turn():
            return subprocess.run(push, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    machine.again("sending the files", attempt)
    return base


class Caller:
    """Listens to one run, and comes back to it when the connection drops."""

    def __init__(self, machine, id, request, script):
        self.machine, self.id, self.request, self.script = machine, id, request, script
        self.seen = {b"o": 0, b"e": 0, b"m": 0}
        self.p = None
        self.stopping = False
        self.began = False  # its command started: it is not to be sent again
        self.reclaimed = False  # its spot unit is being taken back (remote-serve's TAKEN_BACK)
        self.queued = False  # it waits there for a place
        self.moved = False  # taken back before it started, to go where there is room
        self.ended = threading.Event()

    def listen(self):
        heard = time.monotonic()
        started = False
        while not self.stopping:
            if started:
                request, first = f"attach {self.id} {self.seen[b'o']} {self.seen[b'e']}", b""
            else:
                request, first = self.request, self.script
            self.p = p = subprocess.Popen(
                self.machine.ssh(self.machine.address, request),
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            errors = []
            threading.Thread(target=lambda f=p.stderr, e=errors: e.extend(f.read().decode(errors="replace").strip().splitlines()[-1:]), daemon=True).start()
            notes = 0
            try:
                p.stdin.write(first)
                p.stdin.flush()
                while head := self.read(5):
                    kind, size = head[:1], struct.unpack(">I", head[1:])[0]
                    data = self.read(size) if size else b""
                    if data is None:
                        break
                    heard, started = time.monotonic(), True
                    if kind == b"d":
                        p.stdin.close()  # tells the machine that the result arrived
                        with contextlib.suppress(subprocess.TimeoutExpired):
                            p.wait(10)
                        return json.loads(data)
                    if kind in (b"o", b"e"):
                        self.seen[kind] += len(data)
                        f = sys.stdout.buffer if kind == b"o" else sys.stderr.buffer
                        f.write(data)
                        f.flush()
                    elif kind == b"m":  # sent from its start again after a reconnection
                        self.began = self.began or b"remote: started" in data
                        self.queued = self.queued or b"this one is in the queue" in data
                        self.reclaimed = self.reclaimed or b"AWS is taking this machine back" in data
                        fresh = data[max(0, self.seen[b"m"] - notes) :]
                        notes += len(data)
                        self.seen[b"m"] = max(self.seen[b"m"], notes)
                        sys.stderr.buffer.write(fresh)
                        sys.stderr.buffer.flush()
            except BrokenPipeError:
                pass
            p.kill()
            code = p.wait()
            if self.stopping:
                break
            if code == REFUSED and not started:
                time.sleep(0.2)
                raise Stop(REFUSED, (errors or ["refused"])[0].removeprefix("remote: "))
            if time.monotonic() - heard > RETRY:
                break
            time.sleep(1)
            self.machine.connect()
        if self.reclaimed:
            raise Stop(LOST, "AWS took the machine back (a spot stop); the command did not finish" if self.began else "AWS took the machine back (a spot stop) before the command started")
        raise Stop(LOST, "lost the machine; the command may not have finished")

    def move(self, others, o):
        """While it waits in the queue, now and then: if another machine has room for
        it now, it is taken back here (it had not started) and the caller sends it
        there. A burst of calls then does not wait on one machine while another of
        the pool sits idle (2026-12-10, 9 runs waiting on n4 and none on n8). With
        no room on any that answers, one that sleeps is woken, as when a run is
        sent: the queue would otherwise wait for the next call to wake it (2026-12-11,
        6 waiting on n4 while n8 slept). A machine too old to take a run back keeps it."""
        looks, woke = 0, -WAKE_PAUSE
        while not self.ended.wait(MOVE_EVERY * random.uniform(0.75, 1.25)):
            if self.began or self.stopping:
                return
            if not self.queued:
                continue
            looks += 1
            looked = [m for m in others if not (m.wake and asleep(m))]
            rooms = dict(zip(looked, each(looked, room, connect=False)))
            free = [m for m in looked if rooms[m] and fits(rooms[m], o)]
            if self.began or self.stopping or self.ended.is_set():
                return
            if not free:
                sleeping = [m for m in others if m.wake and rooms.get(m) is None]
                # Not on the first look, and once in a while: clients in a sandbox
                # cannot leave the marks by which wakes are counted.
                if sleeping and looks > 1 and time.monotonic() - woke >= WAKE_PAUSE:
                    woke = time.monotonic()
                    wake(sleeping, "runs are waiting and there is no room")
                continue
            answer = self.machine.once(f"withdraw {self.id}")
            if answer is None or answer.strip() != "withdrawn":
                if answer is None or answer.strip() == "started":
                    return
                continue
            self.moved = True
            say(f"{free[0].name} has room now; moving this there, as it had not started")
            return

    def read(self, size):
        data = self.p.stdout.read(size)
        return data if data and len(data) == size else None

    def cancel(self):
        self.stopping = True
        with contextlib.suppress(Exception):
            subprocess.run(self.machine.ssh(self.machine.address, f"cancel {self.id}"),
                           timeout=15, capture_output=True, stdin=subprocess.DEVNULL)
        if self.p:
            self.p.kill()


def job_turn():
    """A relay job's calls, one at a time: relay puts RELAY_JOB in every process of a
    job, and one that sent three 8 GiB calls at once held a whole machine for two
    hours (2026-12-09). Like turn(), an abstract socket name, held until this client
    ends however it ends. Outside relay, no limit. Returns what must stay open."""
    job = os.environ.get("RELAY_JOB")
    if not job:
        return None
    name = f"\0remote-job-{os.getuid()}-{os.environ.get('RELAY_PROJECT', '')}-{job}".encode()[:107]
    held, said = socket.socket(socket.AF_UNIX), False
    while True:
        try:
            held.bind(name)
            return held
        except OSError as e:
            if e.errno != errno.EADDRINUSE:
                return held
        if not said:
            say(f"another call of relay job {job} is running; this one waits for it")
            said = True
        time.sleep(1)


def show_status(workers):
    if len(workers) == 1:
        workers[0].connect()
        print(workers[0].ask("status"), end="")
        return
    for machine, text in zip(workers, each(workers, lambda m: m.once("status"))):
        print(f"== {machine.name}")
        print(text or ("asleep" if machine.wake else "not reached"), end="" if text else "\n")


def enter_project():
    """Enter the checkout root and locate the matching worker setup script."""
    try:
        os.chdir(out("git", "rev-parse", "--show-toplevel"))
    except subprocess.CalledProcessError:
        raise Stop(REFUSED, "not in a git repository") from None
    try:
        origin = out("git", "config", "remote.origin.url")
    except subprocess.CalledProcessError:
        origin = os.getcwd()
    project = re.sub(r"[^a-z0-9_-]", "-", Path(origin).name.removesuffix(".git").lower())
    prologue = HOME / f"{project}.sh"
    if not prologue.is_file():
        raise Stop(REFUSED, f"{prologue} is missing: it says how this project runs there")
    return project, prologue


def main(argv):
    o, command = options(argv)
    with tempfile.TemporaryDirectory(prefix="remote.") as folder:
        work = Path(folder)
        workers = machines(work)
        caller = None

        def stop(*_):
            for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                signal.signal(s, signal.SIG_IGN)
            if caller:
                caller.cancel()
            raise Stop(CANCELLED)

        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(s, stop)
        try:
            if o["status"]:
                show_status(workers)
                return 0
            project, prologue = enter_project()
            s = snapshot(o, work)
            script = prologue.read_bytes() + b"\n" + shlex.join(command).encode() + b"\n"
            held = job_turn()  # noqa: F841 (kept until this client ends)
            asked, sent, again, gone, moves = time.monotonic(), 0, False, [], 0
            while True:
                unseen = False
                machine = choose([m for m in workers if m not in gone] or workers, o)
                id = secrets.token_hex(8)
                wait = o["wait"] - int(time.monotonic() - asked)
                caller = None
                try:
                    base = send(machine, s, id, project)
                except Stop as e:
                    # Gone between its answer and the files, such as a machine that
                    # stopped itself as this was sent: nothing was asked of it yet.
                    # (Once asked, a machine lost from sight may still run it: 69.)
                    if e.code != LOST or len(workers) == 1:
                        raise
                    result = {"code": LOST, "kind": "lost", "message": e.message}
                else:
                    request = (
                        f"run {id} {project} {s['commit']} {base} {o['seconds']} {o['mib']} "
                        f"{o['exclusive']} {max(wait, 1)} {len(script)} {s['label']}"
                    )
                    caller = Caller(machine, id, request, script)
                    others = [m for m in workers if m is not machine and m not in gone]
                    mover = threading.Thread(target=caller.move, args=(others, o), daemon=True)
                    if others and moves < MOVES:
                        mover.start()
                    try:
                        result = caller.listen()
                    except Stop as e:
                        # Out of sight for good. On a spot unit taken back, what had not
                        # started never would (it was held), nor one taken back to move.
                        # Otherwise it may have started unseen: only --again sends it, as
                        # one that ran.
                        if e.code != LOST or not (caller.reclaimed or caller.moved or o["again"]):
                            raise
                        result = {"code": LOST, "kind": "lost", "message": e.message}
                        unseen = not (caller.reclaimed or caller.moved)
                    finally:
                        caller.ended.set()
                        if mover.is_alive():
                            mover.join(40)  # it may hold connections the next choice makes
                    if caller.moved or result["kind"] == "withdrawn":
                        moves += 1
                        machine.close()
                        continue
                # A machine that restarts (an update) loses what waits there. None of it
                # ran, so it goes again, with what is left of its wait. One that ran goes
                # again once with --again, with a new wait, to another machine if any.
                sent += 1
                began = caller is not None and (caller.began or unseen)
                if result["code"] != LOST or sent > 3 or (began and (again or not o["again"])) or (not began and wait <= 1):
                    break
                if began:
                    again, asked = True, time.monotonic()
                    say(f"{result['message'] or 'the machine was lost'}; --again: running it once more")
                else:
                    say(("AWS took the machine back" if caller and caller.reclaimed else "the machine lost it") + " before it started; sending it again")
                if began or (caller and caller.reclaimed):
                    gone.append(machine)
                machine.close()
            if result["kind"] != "exit":
                say(result["message"] or result["kind"])
            elif result["message"]:
                say(result["message"])
            return result["code"]
        finally:
            for m in workers:
                m.close()


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Stop as e:
        if e.message:
            say(e.message)
        sys.exit(e.code)
    except subprocess.CalledProcessError as e:
        say(f"{' '.join(e.cmd[:6])}: {(e.stderr or '').strip()[-300:]}")
        sys.exit(REFUSED)
