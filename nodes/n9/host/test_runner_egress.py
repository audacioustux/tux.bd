"""python3 test_runner_egress.py   (needs nix and unprivileged user namespaces)

The broker exactly as runner-egress.nix configures it: its nginx, its command,
its nftables table and its user ID. It runs in a network namespace whose only
neighbour is a made-up internet, so nothing here can reach the real one."""

import ctypes
import json
import os
import queue
import shlex
import socket
import struct
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
UID = 1198
SOCK = "/run/ci-egress/proxy.sock"
JOURNAL = "/run/systemd/journal/dev-log"
QUERIES = "/run/queries"
RESOLVER = "169.254.169.253"
HOST, PUBLIC, SILENT = "203.0.113.1", "203.0.113.10", "198.51.100.7"
PRIVATE = [
    "10.0.0.9", "100.64.0.9", "169.254.169.254", "172.16.0.9", "172.31.0.2",
    "192.0.0.9", "192.168.0.9", "198.18.0.9",
]
ZONE = "actions.githubusercontent.com"
RESULTS = "productionresultssa{}.blob.core.windows.net"

FIXTURE = """
let
  flake = builtins.getFlake "path:%s";
  system = flake.inputs.nixpkgs.lib.nixosSystem {
    modules = [ %s/runner-egress.nix {
      nixpkgs.hostPlatform = builtins.currentSystem;
      networking.nftables.enable = true;
    } ];
  };
  inherit (system) config pkgs;
  unit = config.systemd.services.ci-egress;
  table = config.networking.nftables.tables.ci-egress;
in pkgs.writeText "ci-egress-test.json" (builtins.toJSON {
  exec = unit.serviceConfig.ExecStart;
  check = config.systemd.sockets.ci-egress.socketConfig.ExecStartPre;
  environment = { inherit (unit.environment) NGINX; };
  table = "table ${table.family} ${table.name} { ${table.content} }";
  bash = "${pkgs.bash}/bin/bash";
  coreutils = "${pkgs.coreutils}/bin";
  ip = "${pkgs.iproute2}/bin/ip";
  nft = "${pkgs.nftables}/bin/nft";
  socat = "${pkgs.socat}/bin/socat";
  unshare = "${pkgs.util-linux}/bin/unshare";
})
"""


def ip(*args):
    subprocess.run([FIX["ip"], *args], check=True)


def serve(listener):
    """Say which address was reached, then echo."""
    def one(c):
        try:
            with c:
                c.sendall(f"{c.getsockname()[0]}\n".encode())
                while data := c.recv(65536):
                    c.sendall(data)
        except ConnectionError:
            pass  # runner-listen.sh hangs up before it has read that line

    def loop():
        while True:
            threading.Thread(target=one, args=(listener.accept()[0],), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def world():
    """The made-up internet, in its own network namespace."""
    print("up", flush=True)
    sys.stdin.readline()
    ip("link", "set", "lo", "up")
    ip("addr", "add", f"{PUBLIC}/24", "dev", "world0")
    ip("addr", "add", "2001:db8::10/64", "dev", "world0", "nodad")
    ip("link", "set", "world0", "up")
    ip("route", "add", "default", "via", HOST)
    for address in [RESOLVER, *PRIVATE]:
        ip("addr", "add", f"{address}/32", "dev", "lo")
    for port in (80, 443):
        serve(socket.create_server(("", port), backlog=128))
    serve(socket.create_server(("::", 443), family=socket.AF_INET6))
    dns = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dns.bind((RESOLVER, 53))
    print("ready", flush=True)
    rebound = False
    while True:
        query, client = dns.recvfrom(512)
        labels, at = [], 12
        while size := query[at]:
            labels.append(query[at + 1:at + 1 + size].decode())
            at += 1 + size
        with open(QUERIES, "a") as f:
            f.write(".".join(labels) + "\n")
        if labels[0] == "unanswered":
            continue
        address, code = PUBLIC, 0
        if labels[0] == "missing":
            code = 3
        elif labels[0].startswith("ip-"):
            address = labels[0][3:].replace("-", ".")
        elif labels[0] == "rebind":
            address, rebound = "10.0.0.9" if rebound else PUBLIC, True
        reply = query[:2] + struct.pack(">HHHHH", 0x8180 | code, 1, 0 if code else 1, 0, 0) + query[12:at + 5]
        if not code:
            reply += struct.pack(">HHHIH", 0xC00C, 1, 1, 0, 4) + socket.inet_aton(address)
        dns.sendto(reply, client)


def filtered(uid):
    table = FIX["table"].replace(f"skuid {UID} ", f"skuid {uid} ")
    subprocess.run([FIX["nft"], "-f", "-"], input="flush ruleset\n" + table, text=True, check=True)


def finish(s):
    """Hang up and wait for the broker to; by then it has logged the request."""
    with s:
        try:
            s.shutdown(socket.SHUT_WR)
            while s.recv(65536):
                pass
        except ConnectionError:
            pass


def ask(request, path=SOCK):
    """The status, and the tunnel if there is one."""
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(20)
    s.connect(path)
    s.sendall(request)
    head = b""
    while b"\r\n\r\n" not in head:
        data = s.recv(1)
        if not data:
            break
        head += data
    status = int(head.split()[1]) if head else None
    if status == 200:
        return status, s
    finish(s)
    return status, None


def connect(target, extra=""):
    return ask(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n{extra}\r\n".encode())


class Egress(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        libc = ctypes.CDLL(None, use_errno=True)
        for d in ("/run", "/tmp"):
            if libc.mount(b"none", d.encode(), b"tmpfs", 0, None):
                raise OSError(ctypes.get_errno(), d)
        for path in (SOCK, JOURNAL):
            os.makedirs(os.path.dirname(path))
        Path(QUERIES).touch()
        journal = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        journal.bind(JOURNAL)
        cls.lines = queue.Queue()

        def read():  # always, like journald: few unread lines fit, the rest are lost
            while True:
                cls.lines.put(journal.recv(4096).decode())

        threading.Thread(target=read, daemon=True).start()

        cls.world = subprocess.Popen(
            [FIX["unshare"], "--net", sys.executable, __file__, "world"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        assert cls.world.stdout.readline() == "up\n"
        ip("link", "set", "lo", "up")
        ip("link", "add", "host0", "type", "veth", "peer", "name", "world0", "netns", str(cls.world.pid))
        ip("addr", "add", f"{HOST}/24", "dev", "host0")
        ip("addr", "add", "2001:db8::1/64", "dev", "host0", "nodad")
        ip("link", "set", "host0", "up")
        ip("route", "add", "default", "via", PUBLIC)
        cls.world.stdin.write("\n")
        cls.world.stdin.flush()
        assert cls.world.stdout.readline() == "ready\n"
        serve(socket.create_server(("", 443)))  # services on the host itself

        filtered(UID)
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(SOCK)
        listener.listen(64)
        listener.setblocking(False)
        n = listener.fileno()
        cls.broker = subprocess.Popen(
            [FIX["bash"], "-c", f'exec 3<&{n}; exec "$@"', "-", *shlex.split(FIX["exec"])],
            env=FIX["environment"], pass_fds=(n,), stderr=subprocess.PIPE, text=True)
        listener.close()
        try:
            ask(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        except ConnectionError:
            raise AssertionError(cls.broker.communicate()[1])

    @classmethod
    def tearDownClass(cls):
        cls.broker.terminate()
        cls.broker.wait()
        cls.world.kill()
        cls.world.wait()

    def setUp(self):
        filtered(UID)
        self.logged()

    def logged(self, expect=0):
        """Everything logged since the last call; waits for `expect` lines."""
        lines = [self.lines.get(timeout=3) for _ in range(expect)]
        while not self.lines.empty():
            lines.append(self.lines.get())
        return lines

    def reaches(self, target, address=PUBLIC, **kw):
        status, s = connect(target, **kw)
        self.assertEqual(status, 200, target)
        with s.makefile("rwb") as f:
            self.assertEqual(f.readline().decode().strip(), address, target)
            f.write(b"ping\n")
            f.flush()
            self.assertEqual(f.readline(), b"ping\n", target)
        finish(s)

    def refused(self, target, expected=403, **kw):
        status, _ = connect(target, **kw)
        self.assertIn(status, expected if isinstance(expected, tuple) else (expected,), target)

    def test_reaches_github(self):
        for host in ("github.com", "api.github.com", "codeload.github.com", "GitHub.com", f"results-receiver.{ZONE}",
                     f"broker.{ZONE}", f"pipelinesghubeus1.{ZONE}", *(RESULTS.format(n) for n in (0, 19, 30, 49, 100, 199))):
            self.reaches(f"{host}:443")

    def test_refuses_other_names_without_looking_them_up(self):
        before = Path(QUERIES).read_text()
        for host in (
            "registry.npmjs.org", "example.com", "ghcr.io", "npm.pkg.github.com", "gist.github.com", "raw.githubusercontent.com",
            "objects.githubusercontent.com", "release-assets.githubusercontent.com", "github.com.example.com", "notgithub.com",
            "blob.core.windows.net", "example.blob.core.windows.net", *(RESULTS.format(n) for n in ("", 20, 29, 50, 99, 200, "00", "0x")),
            f"{RESULTS.format(0)}.example.com", f"x.{RESULTS.format(0)}", ZONE, f"a.b.{ZONE}", f"{ZONE}.example.com",
            "localhost", "n9", "metadata.google.internal", "instance-data",
        ):
            self.refused(f"{host}:443")
        self.assertEqual(Path(QUERIES).read_text(), before)

    def test_refuses_address_literals(self):
        for host in (PUBLIC, "127.0.0.1", "169.254.169.254", "2130706433", "0x7f000001", "127.1", "[::1]", "[2001:db8::10]",
                     "[::ffff:127.0.0.1]", "[fd00:ec2::254]"):
            self.refused(f"{host}:443")

    def test_refuses_malformed_names_and_credentials(self):
        before = Path(QUERIES).read_text()
        refusal = (400, 403)  # nginx's parser rejects some of these before the policy does
        for host in (f"-a.{ZONE}", f"a-.{ZONE}", f"a_b.{ZONE}", f"*.{ZONE}", f"a%2e.{ZONE}", f"$host.{ZONE}", f"{'a' * 64}.{ZONE}"):
            self.refused(f"{host}:443", refusal)
        for target in ("user:pass@github.com:443", "user@github.com:443", "github..com:443", "https://github.com:443", "github.com/:443",
                       "github.com", "github.com:", "github.com:443:443", "github.com:65979", "[::1:443", ":443", "github.com\0:443"):
            self.refused(target, refusal)
        self.refused("github.com:443", extra="Proxy-Authorization: Basic dXNlcjpwYXNz\r\n")
        self.assertEqual(Path(QUERIES).read_text(), before)

    def test_only_https_connect(self):
        for port in (80, 22, 8443, 0):
            self.refused(f"github.com:{port}")
        for request in ("GET http://github.com/ HTTP/1.1\r\nHost: github.com", "GET http://github.com:443/ HTTP/1.1\r\nHost: github.com",
                        "POST / HTTP/1.1\r\nHost: github.com"):
            self.assertEqual(ask(f"{request}\r\n\r\n".encode())[0], 403, request)
        # The request line decides; a second name in Host must not.
        self.assertEqual(ask(b"CONNECT example.com:443 HTTP/1.1\r\nHost: github.com:443\r\n\r\n")[0], 403)

    def test_refuses_names_that_resolve_to_private_addresses(self):
        # Each has a listener that answers when the rules name another user, so
        # these refusals are the rules' doing. 0.0.0.0 means this host.
        inside = [*PRIVATE, HOST, "127.0.0.1", "0.0.0.0"]
        target = "ip-{}." + ZONE + ":443"
        for address in inside:
            self.refused(target.format(address.replace(".", "-")), 502)
        filtered(UID + 1)
        for address in inside:
            self.reaches(target.format(address.replace(".", "-")), address.replace("0.0.0.0", "127.0.0.1"))

    def test_refuses_a_name_that_changes_to_a_private_address(self):
        self.reaches(f"rebind.{ZONE}:443")
        time.sleep(2)  # past the answer's lifetime
        self.refused(f"rebind.{ZONE}:443", 502)

    def test_the_user_reaches_only_https_and_its_resolver(self):
        def tries(address, port, family=socket.AF_INET, kind=socket.SOCK_STREAM):
            with socket.socket(family, kind) as s:
                s.settimeout(3)
                s.connect((address, port))
                if kind == socket.SOCK_DGRAM:
                    s.send(b"x")
                    s.recv(1)

        blocked = [(PUBLIC, 80), (RESOLVER, 443), (PUBLIC, 53, socket.AF_INET, socket.SOCK_DGRAM), ("2001:db8::10", 443, socket.AF_INET6)]
        tries(PUBLIC, 443)
        for args in blocked:
            with self.assertRaises((ConnectionError, PermissionError), msg=args):
                tries(*args)
        filtered(UID + 1)
        tries(PUBLIC, 80)
        tries("2001:db8::10", 443, socket.AF_INET6)

    def test_no_socket_without_the_rules(self):
        def check():
            return subprocess.run(shlex.split(FIX["check"]), capture_output=True).returncode

        self.assertEqual(check(), 0)
        subprocess.run([FIX["nft"], "flush", "ruleset"], check=True)
        self.assertNotEqual(check(), 0)

    def test_failures_answer_soon(self):
        for host, status in ((f"missing.{ZONE}", 502), (f"unanswered.{ZONE}", 502), (f"ip-{SILENT.replace('.', '-')}.{ZONE}", 504)):
            start = time.monotonic()
            self.refused(f"{host}:443", status)
            self.assertLess(time.monotonic() - start, 12, host)

    def test_limits_tunnels(self):
        held = [connect("github.com:443") for _ in range(64)]
        self.assertEqual({status for status, _ in held}, {200})
        self.refused("github.com:443", 503)
        for _, s in held:
            finish(s)
        self.reaches("github.com:443")

    def test_logs_outcomes_without_names(self):
        self.reaches(f"{RESULTS.format(7)}:443")
        self.refused("secret-name.example.com:443")
        self.refused(f"ip-10-0-0-9.{ZONE}:443", 502)
        self.refused("user:pass@github.com:443", 400)
        lines = self.logged(4)
        self.assertEqual([line.split("ci_egress: ")[1].split(" up=")[0] for line in lines],
                         ["results status=200", "denied status=403", "github status=502", "denied status=400"])
        for word in ("secret", "example", "github.com", "githubusercontent", "windows", "pass", "10.0.0.9", "10-0-0-9", PUBLIC):
            self.assertNotIn(word, "".join(lines))

    def test_registration_needs_a_way_to_github(self):
        # Exercise the actual listener wrapper with synthetic input and no GitHub connection.
        listener = Path("/run/Runner.Listener")
        listener.write_text(f'#!{FIX["bash"]}\n'
                            '[[ ! -e /proc/self/fd/3 && ! -e /proc/self/fd/4 ]] || exit 3\n'
                            '[[ $1 != --version ]] || exit 0\n'
                            '[[ $1 == run && $ACTIONS_RUNNER_INPUT_JITCONFIG == synthetic ]] || exit 2\n'
                            'echo registered\n')
        listener.chmod(0o700)
        link, registration, ready = Path("/run/ci-proxy.sock"), Path("/run/registration"), Path("/run/ready")

        def start(line="synthetic\n"):
            registration.write_text(line)
            env = {"PATH": f'/run:{Path(FIX["socat"]).parent}:{FIX["coreutils"]}'}
            result = subprocess.run(
                [FIX["unshare"], "--net", "--pid", "--fork", FIX["bash"], "-ec",
                 '"$1" link set lo up; exec "$2" "$3" 3< "$4" 4> "$5"', "-", FIX["ip"], FIX["bash"], HERE / "runner-listen.sh",
                 registration, ready], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=25)
            return result.returncode, result.stdout, ready.read_text()

        try:
            # socat listens, but has nowhere to forward to.
            self.assertEqual(start(), (1, "", "The broker does not answer.\n"))
            link.symlink_to(SOCK)
            self.assertEqual(start(), (0, "registered\n", "ready\n"))
            self.assertEqual([line.split("ci_egress: ")[1].split(" up=")[0] for line in self.logged(2)],
                             ["denied status=403", "github status=200"])
            self.assertEqual(start("synthetic"), (1, "", "ready\n"))  # cut short
            # The broker answers, but may not reach GitHub.
            subprocess.run([FIX["nft"], "insert", "rule", "inet", "ci-egress", "broker", "tcp", "dport", "443", "reject"], check=True)
            self.assertEqual(start(), (1, "", "GitHub cannot be reached through the broker.\n"))
        finally:
            for path in (link, listener, registration, ready):
                path.unlink(missing_ok=True)

    def test_from_a_namespace_without_a_network(self):
        # As in the runner's sandbox: socat on a private loopback, 3128.
        client = (
            "import http.client, subprocess, sys, time\n"
            "subprocess.run([sys.argv[2], 'link', 'set', 'lo', 'up'], check=True)\n"
            "relay = subprocess.Popen([sys.argv[1], 'TCP4-LISTEN:3128,bind=127.0.0.1,reuseaddr,fork', 'UNIX-CONNECT:' + sys.argv[3]])\n"
            "def via(host):\n"
            "    c = http.client.HTTPConnection('127.0.0.1', 3128, timeout=10)\n"
            "    c.set_tunnel(host, 443)\n"
            "    for _ in range(50):\n"
            "        try: c.connect(); break\n"
            "        except ConnectionRefusedError: time.sleep(.1)\n"
            "    c.sock.sendall(b'ping\\n')\n"
            # http.client may already have swallowed the peer's first line.
            "    got = b''\n"
            "    while not got.endswith(b'ping\\n'):\n"
            "        data = c.sock.recv(100)\n"
            "        if not data: raise SystemExit('closed')\n"
            "        got += data\n"
            "    return 'echoed'\n"
            "try:\n"
            "    print(via('github.com'))\n"
            "    try: via('registry.npmjs.org')\n"
            "    except OSError as e: print(e)\n"
            "finally: relay.kill()\n"
        )
        out = subprocess.run([FIX["unshare"], "--net", sys.executable, "-c", client, FIX["socat"], FIX["ip"], SOCK],
                             capture_output=True, text=True, timeout=30)
        self.assertEqual(out.stdout, "echoed\nTunnel connection failed: 403 Forbidden\n", out.stderr)

    def test_zz_stops_at_once_and_quietly(self):
        status, s = connect("github.com:443")
        self.assertEqual(status, 200)
        self.broker.terminate()
        self.assertEqual(self.broker.wait(5), 0)
        # Only the notice nginx writes before it has read its configuration.
        self.assertRegex(self.broker.stderr.read(), r'\A[^\n]* using inherited sockets from "3:"\n\Z')
        s.makefile("rb").read()  # ends, rather than times out
        s.close()
        self.assertTrue(os.path.exists(SOCK))  # systemd's to remove


if __name__ == "__main__":
    if "EGRESS_FIXTURE" not in os.environ:
        built = subprocess.run(["nix", "build", "--impure", "--no-link", "--print-out-paths", "--expr", FIXTURE % (HERE.parent, HERE)],
                               stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
        os.environ["EGRESS_FIXTURE"] = built
        os.execv(json.loads(Path(built).read_text())["unshare"], [
            "unshare", "--user", f"--map-user={UID}", f"--map-group={UID}", "--keep-caps", "--net", "--mount",
            sys.executable, __file__, *sys.argv[1:]])
    FIX = json.loads(Path(os.environ["EGRESS_FIXTURE"]).read_text())
    if sys.argv[1:] == ["world"]:
        world()
    else:
        unittest.main()
