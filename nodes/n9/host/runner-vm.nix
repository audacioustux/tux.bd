# A throwaway VM that puts jobs through n9's own runner units, broker, receiver
# and operator scripts, over SSH. Only GitHub, AWS, the workspace disk and
# Runner.Listener are stand-ins. test_runner_service.py has the cases.
#   task n9:check-service          (TESTS="Service.test_smoke" for some of them)
{ tree ? ../../.. # or another checkout, to see how that one does
, real ? false # GitHub's own runner, patched as on n9, which takes long to build
}:

let
  inherit (builtins.getFlake "path:${toString tree}/nodes/n9") inputs;
  inherit (inputs.nixpkgs) lib;
  pkgs = inputs.nixpkgs.legacyPackages.${builtins.currentSystem}.extend (_: prev: lib.optionalAttrs (!real) {
    # What approved-runner.nix needs of the real package.
    github-runner = lib.makeOverridable (_: prev.stdenv.mkDerivation {
      name = "stand-in-runner";
      src = prev.runCommand "stand-in-source" { } ''
        mkdir -p $out/src/Runner.Worker $out/src/Test/L0/Worker
        echo 'jobSteps = await jobExtension.InitializeJob(jobContext, message);' > $out/src/Runner.Worker/JobRunner.cs
        echo '        private Pipelines.AgentJobRequestMessage GetMessage(' > $out/src/Test/L0/Worker/JobRunnerL0.cs
      '';
      postPatch = "";
      preCheck = "";
      installPhase = "install -D ${lib.getExe listener} $out/bin/Runner.Listener";
    }) { };
  });
  keys = import "${inputs.nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
  test = ./test_runner_service.py;

  # Behaves as its registration says, and tells GitHub of each thing it does.
  listener = pkgs.writeShellApplication {
    name = "Runner.Listener";
    runtimeInputs = with pkgs; [ coreutils gawk gnugrep procps unixtools.hostname util-linux ];
    text = ''
      if [[ $* == --version ]]; then echo stand-in; exit; fi
      [[ $* == run ]]
      github() {
        local line
        exec 7<>/dev/tcp/127.0.0.1/3128
        printf 'CONNECT api.github.com:443 HTTP/1.1\r\nHost: api.github.com:443\r\n\r\n' >&7
        IFS= read -r -t 15 -u 7 line
        [[ $line == *' 200 '* ]]
        while IFS= read -r -t 5 -u 7 line && [[ $line != $'\r' ]]; do :; done
        printf '%s\n' "$*" >&7
        IFS= read -r -t 5 -u 7 line
        exec 7>&-
        [[ $line == ok ]]
      }
      registration=$ACTIONS_RUNNER_INPUT_JITCONFIG
      read -r behaviour repo id run sha check < <(base64 -d <<< "$registration")
      unset ACTIONS_RUNNER_INPUT_JITCONFIG
      stop=
      case $behaviour in
        hold|unseen) trap 'stop=1' INT ;;
        stuck) trap "" INT TERM ;;
      esac
      github "session $run"
      wait_for_stop() { while [[ -z $stop ]]; do sleep 0.1; done; sleep 2; }
      if [[ $behaviour == unseen ]]; then # GitHub never gives it the job
        wait_for_stop
        github "closed $run"
        exit
      fi
      github "job $run"

      # The worker's own check, before anything of the job.
      fields=(GITHUB_REPOSITORY="$repo" GITHUB_REPOSITORY_ID="$id" GITHUB_RUN_ID="$run"
        GITHUB_SHA="$sha" GITHUB_WORKFLOW_SHA="$sha" CI_CHECK_RUN_ID="$check"
        GITHUB_REF=refs/heads/main GITHUB_EVENT_NAME=workflow_dispatch GITHUB_JOB=arm
        GITHUB_RUN_ATTEMPT=1 GITHUB_WORKFLOW_REF="$repo/.github/workflows/runner-pilot.yml@refs/heads/main")
      case $behaviour in wrong:*) fields+=("''${behaviour#wrong:}=wrong") ;; esac
      if ! env -i "''${fields[@]}" "$CI_JOB_POLICY"; then
        github "refused $run"
        github "closed $run"
        exit 1
      fi

      setsid sleep infinity & # what a careless job leaves behind
      found=()
      escaped() { found+=("$1"); }
      fill() { # how much of 200 MB fits; 0 where no file can be made
        head -c 200000000 /dev/zero > "$1/fill" || true
        found+=("$1=$(stat -c %s "$1/fill" || echo 0)")
        rm -f "$1/fill"
      }
      case $behaviour in
        hold) wait_for_stop ;;
        stuck) while :; do sleep 1; done ;;
        escape)
          if dmesg; then escaped dmesg; fi
          if echo 1 > /proc/sys/kernel/sysrq; then escaped sysrq; fi
          echo 12345 > /proc/sys/kernel/shmmax || true # its own, if at all
          for kind in user net mount pid ipc uts; do
            if unshare "--$kind" true; then escaped "$kind-namespace"; fi
          done
          if mount -t tmpfs none /tmp; then escaped mount; fi
          if hostname escaped; then escaped hostname; fi
          for file in /proc/1/fd/0 /proc/[0-9]*/fd/3; do
            if timeout 2 cat "$file" | grep -q .; then escaped "$file"; fi
          done
          # The listener's own (process 2) is GitHub's way to take it.
          for file in /proc/[0-9]*/environ; do
            if [[ $file != /proc/2/environ ]] && grep -qF "$registration" "$file"; then escaped "$file"; fi
          done
          for path in /srv/n9 /workspaces /root /home/dev /run/ci-input /run/credentials /run/systemd /run/docker.sock /nix/var; do
            if [[ -e $path ]]; then escaped "$path"; fi
          done
          for address in 203.0.113.1/22 203.0.113.10/443 169.254.169.254/80; do
            if timeout 2 bash -c "exec 8<>/dev/tcp/$address"; then escaped "$address"; fi
          done ;;
        fill) for path in /work /tmp /dev/shm /dev; do fill "$path"; done ;;
        memory) # GitHub's runner marks its steps so: PIPELINE_JOB_OOMSCOREADJ
          if bash -c 'echo "''${PIPELINE_JOB_OOMSCOREADJ:-500}" > /proc/self/oom_score_adj; exec tail /dev/zero'; then escaped memory; fi ;;
        forks)
          setsid timeout -s KILL 5 bash -c 'while :; do sleep 60 & done' || true
          pkill -KILL -x sleep || true ;;
        spin)
          for _ in 1 2 3 4; do timeout 12 bash -c 'while :; do :; done' & done
          sleep 12 ;;
        flood)
          for _ in {1..4000}; do
            exec 8<>/dev/tcp/127.0.0.1/3128
            printf 'GET / HTTP/1.1\r\nHost: flood.invalid\r\n\r\n' >&8
            IFS= read -r -t 5 -u 8 _
            exec 8>&-
          done ;;
      esac
      github "done $run ''${found[*]}"
      github "closed $run"
    '';
    excludeShellChecks = [ "SC2016" ];
  };

  # Small, as an admission asks a dozen times and has limits on how long.
  gh = pkgs.writeShellScriptBin "gh" ''
    exec ${lib.getExe pkgs.socat} -t 90 - UNIX-CONNECT:/run/github/api < <(echo "$4 $BEHAVIOUR"; cat)
  '';
  tofu = pkgs.writeShellScriptBin "tofu" ''
    [[ $1 != output ]] || echo '{"endpoint":"eice-0123456789abcdef0","volume":"vol-0123456789abcdef0","group":"n9"}'
  '';
  aws = pkgs.writeShellScriptBin "aws" ''
    case "$1 $2" in
      'sts get-caller-identity') echo 123456789012 ;;
      'autoscaling describe-auto-scaling-groups')
        echo '{"AutoScalingGroups":[{"Instances":[{"LifecycleState":"InService","InstanceId":"i-0123456789abcdef0"}]}]}' ;;
      'ec2 get-console-output') echo "N9HOST $(< /etc/ssh/ssh_host_ed25519_key.pub)" ;;
      # Not exec: the real one is a parent of what carries the connection too.
      'ec2-instance-connect open-tunnel') ${lib.getExe pkgs.socat} - TCP:127.0.0.1:22 ;;
      *) exit 2 ;;
    esac
  '';
  operator = lib.fileset.toSource {
    root = tree;
    fileset = lib.fileset.unions (map (file: tree + "/${file}") [
      "nodes/n9/n9.sh"
      "nodes/n9/access.sh"
      "nodes/n9/deploy.sh"
      "nodes/n9/host/runner-version.json"
      "roles/ci-runner/issue.py"
    ]);
  };
  dummy = { wantedBy = [ "multi-user.target" ]; serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity"; };
in
pkgs.testers.runNixOSTest {
  name = "n9-runner-service";
  globalTimeout = 3600;
  nodes.machine = {
    imports = [ (tree + "/nodes/n9/host/runner.nix") ];
    virtualisation = {
      cores = 4; # the units ask for the first four
      memorySize = 1024;
      diskImage = null;
      vlans = [ ];
      # The receiver wants more room than there is. A tmpfs only promises it.
      fileSystems."/".options = lib.mkForce [ "mode=755" "size=60G" ];
      fileSystems."/srv/n9" = { device = "tmpfs"; fsType = "tmpfs"; options = [ "size=60G" ]; };
    };
    networking.nftables.enable = true;
    networking.firewall.enable = false;
    boot.kernel.sysctl = {
      "kernel.dmesg_restrict" = 0; # so that only the unit can refuse it
      # The test framework's 2 stops the machine when a unit meets its limit.
      "vm.panic_on_oom" = 0;
    };
    systemd.services = {
      n9-volume = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/true"; };
      };
      n9-web = dummy; # deploy.sh asks after these
      n9-omp = dummy;
      # GitHub and Amazon's resolver, behind a link of their own.
      github = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        path = with pkgs; [ iproute2 openssl python3 ];
        environment.RUNNER_VERSION = (lib.importJSON (tree + "/nodes/n9/host/runner-version.json")).version;
        script = ''
          ip netns add github
          ip link add host0 type veth peer name github0 netns github
          ip addr add 203.0.113.1/24 dev host0
          ip link set host0 up
          ip route add default via 203.0.113.10
          exec ip netns exec github python3 -B ${test} github
        '';
      };
      # What n9 says of its memory and load, to SSH sessions and so to the
      # receiver, and to the watcher. A mount over the /proc of the runner's own
      # units would break what is tested.
      ci-memory.serviceConfig.BindReadOnlyPaths = [ "/run/n9-says/meminfo:/proc/meminfo" ];
      sshd = {
        preStart = lib.mkBefore ''
          mkdir -p /run/n9-says
          echo 'MemAvailable: 33554432 kB' > /run/n9-says/meminfo
          echo '1.00 1.00 1.00 1/100 1' > /run/n9-says/loadavg
        '';
        serviceConfig.BindReadOnlyPaths = [
          "-/run/n9-says/meminfo:/proc/meminfo"
          "-/run/n9-says/loadavg:/proc/loadavg"
        ];
      };
    };
    systemd.tmpfiles.rules = [
      "f /run/n9-says/meminfo 0644 root root - MemAvailable: 33554432 kB"
      "f /run/n9-says/loadavg 0644 root root - 1.00 1.00 1.00 1/100 1"
    ];
    services.openssh = {
      enable = true;
      hostKeys = [ { type = "ed25519"; path = "/etc/ssh/ssh_host_ed25519_key"; } ];
    };
    users.users.root.openssh.authorizedKeys.keys = [ keys.snakeOilEd25519PublicKey ];
    users.users.neighbour = { isNormalUser = true; };
    environment.systemPackages = [ pkgs.python3 pkgs.jq gh tofu aws ];
  };
  testScript = ''
    import os
    import time

    prepare = [
        "install -Dm600 ${keys.snakeOilEd25519PrivateKey} /root/.config/tux.bd/n9/admin",
        "echo 123456789012 > /root/.config/tux.bd/n9/account",
    ]
    run = "OPERATOR=${operator} python3 -B ${test} "
    seen = " 2>&1 | tee /dev/ttyS0" # as it happens, in the driver's own log
    machine.wait_for_unit("multi-user.target")
    machine.succeed(*prepare)
    names = os.environ.get("TESTS", "${if real then "Real" else "Service"}")
    status, said = machine.execute(run + f"-v {names}" + seen, timeout=3000)
    print(said)
    if names in ("Service", "Boot"):
        # A shutdown in the middle of a job that will not stop, then a new start.
        machine.succeed(run + "hold-on" + seen)
        began = time.monotonic()
        # Later, or this command's own shell would end before it answers.
        machine.succeed("systemd-run --on-active=2 systemctl poweroff")
        machine.wait_for_shutdown()
        took = time.monotonic() - began
        print(f"The shutdown took {took:.0f} seconds.")
        status = status or not 15 < took < 45 # 20 of them for the runner
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.succeed(*prepare)
        booted, said = machine.execute(run + "-v Boot" + seen)
        print(said)
        status = status or booted
    assert status == 0, "see the cases above"
  '';
}
