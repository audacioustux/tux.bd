{ config, pkgs, lib, ... }:

let
  runner = pkgs.callPackage ./approved-runner.nix { };
  # n9 is ARM. The other is for runner-vm.nix on an ordinary computer.
  platform = {
    aarch64-linux = {
      bun = "bun-linux-aarch64";
      hash = "sha256-uqa7NvUdblhWHgK76oJQOKnfRU9nPW13bou/hvjHhQ4=";
      interpreter = "/lib/ld-linux-aarch64.so.1";
    };
    x86_64-linux = {
      bun = "bun-linux-x64-baseline";
      hash = "sha256-4ERutVmVdy65iUvrrppr42jZhai5Jx7hJEhvmUbu3XY=";
      interpreter = "/lib64/ld-linux-x86-64.so.2";
    };
  }.${pkgs.stdenv.hostPlatform.system};
  # Rewriting the ARM binary's interpreter makes it crash at startup. Supply
  # its original loader path inside the mount namespace, not on the host.
  bun = pkgs.runCommand "bun-1.4.4" {
    nativeBuildInputs = [ pkgs.unzip ];
    src = pkgs.fetchurl {
      url = "https://github.com/oven-sh/bun/releases/download/bun-v1.4.4/${platform.bun}.zip";
      inherit (platform) hash;
    };
  } ''
    unzip -q "$src"
    install -Dm755 ${platform.bun}/bun "$out/bin/bun"
  '';
  tools = pkgs.buildEnv {
    name = "ci-pilot-tools";
    pathsToLink = [ "/bin" ];
    paths = [ runner bun ] ++ (with pkgs; [ bash coreutils gitMinimal gawk gnugrep gnutar gzip socat which ]);
  };
  filter = pkgs.runCommandCC "runner-filter" { buildInputs = [ pkgs.libseccomp ]; } ''
    $CC -Wall -Wextra -Werror -o filter ${./runner-filter.c} -lseccomp
    ./filter > $out
  '';
  check = pkgs.writeShellScript "runner-check" ("set -- arm /etc/ci-job\n" + builtins.readFile ./runner-check.sh);
  listen = pkgs.writeShellScript "runner-listen" (builtins.readFile ./runner-listen.sh);
  smoke = pkgs.writeShellScript "runner-smoke" (builtins.readFile ./runner-smoke.sh);
  closure = pkgs.closureInfo { rootPaths = [ tools check listen smoke ]; };
  sandbox = pkgs.writeShellScript "runner-sandbox" (builtins.readFile ./runner-sandbox.sh);
  stop = pkgs.writeShellScript "runner-stop" (builtins.readFile ./runner-stop.sh);
  # Half as much again as earlyoom leaves.
  memory = pkgs.writeShellScriptBin "runner-memory" (
    "percent=${toString (config.services.earlyoom.freeMemThreshold * 3 / 2)}\n" + builtins.readFile ./runner-memory.sh);
  input = "/run/ci-input/n9";
  pilot = mode: {
    description = "Run a disposable ARM CI ${mode}";
    restartIfChanged = false; # deploy.sh refuses while one runs
    path = [ pkgs.bubblewrap pkgs.coreutils ];
    environment = {
      tools = "${tools}";
      closure = "${closure}/store-paths";
      ca = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      loader = pkgs.stdenv.cc.bintools.dynamicLinker;
      inherit (platform) interpreter;
      check = "${check}";
      listen = "${listen}";
      smoke = "${smoke}";
      stop = "${stop}";
      filter = "${filter}";
      # The job's disks, in bytes. They are memory, and count as the unit's.
      work_size = "6442450944";
      tmp_size = "536870912";
      shm_size = "536870912";
    };
    serviceConfig = {
      Type = "exec";
      ExecStart = "${sandbox} ${mode}";
      Restart = "no";
      # Every end but the job's own goes through ExecStop: a stop, the time
      # limit and a shutdown. Only the listener is told, and after 20 seconds
      # all is killed: n9-volume unmounts everyone's disk only after this.
      RuntimeMaxSec = "15min";
      ExecStop = "${stop} $MAINPID";
      TimeoutStopSec = "20s";
      TimeoutStopFailureMode = "kill";
      KillMode = "control-group";
      KillSignal = "SIGKILL"; # of what is left once the listener has ended
      DynamicUser = true;
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateNetwork = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      # Not ProtectKernelTunables, ProtectKernelLogs or ProtectHostname: each
      # covers a part of /proc, and the kernel then refuses bubblewrap a fresh
      # one. The user has no rights to those parts, and this filter refuses the
      # log. The calls it adds are bubblewrap's; runner-filter.c takes them
      # from the job.
      SystemCallFilter = [ "@system-service" "mount" "umount2" "pivot_root" "sethostname" ];
      SystemCallErrorNumber = "EPERM";
      SystemCallArchitectures = "native";
      ProtectControlGroups = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
      LimitCORE = 0;
      InaccessiblePaths = [ "-/srv/n9" "-/workspaces" "-/nix/var" "-/run/ci-input" ];
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
      # Reserve the last four CPUs for the existing timed verification lane.
      AllowedCPUs = "0-3";
      CPUQuota = "400%";
      Slice = "ci.slice";
      CPUWeight = "idle"; # behind its own broker
      MemoryMax = "12G";
      MemorySwapMax = 0;
      TasksMax = 512;
      # At the limit the kernel ends the greedy step, and GitHub hears of it.
      # Should n9 itself run short, this goes before anyone's session.
      OOMPolicy = "continue";
      OOMScoreAdjust = 900;
    } // lib.optionalAttrs (mode == "start") {
      SupplementaryGroups = [ "ci-egress-clients" ];
      LoadCredential = [ "job:${input}/job" ];
      # Descriptors 3 and 4, from ci-receive and to it. The registration is
      # never a file, an argument or a property of this unit.
      OpenFile = [ "${input}/registration:registration:read-only" "${input}/ready:ready" ];
      TimeoutStartSec = "10s";
      StandardOutput = "null";
      StandardError = "null";
    };
  };
in
{
  imports = [ ./runner-egress.nix ];
  # Neither unit is wanted by boot, a timer, or an activation script.
  systemd.services.ci-pilot = pilot "start" // {
    requires = [ "ci-egress.socket" ];
    bindsTo = [ "n9-volume.service" "ci-memory.service" ];
    # Stop the runner before its broker without starting the broker at boot.
    after = [ "ci-egress.socket" "ci-egress.service" "n9-volume.service" "ci-memory.service" ];
    unitConfig.AssertPathExists = [ "${input}/job" "${input}/registration" "${input}/ready" ];
  };
  # Not in ci.slice: it must get its turn when n9 is busy.
  systemd.services.ci-memory = {
    description = "Stop the CI runner before n9 runs short of memory";
    unitConfig = { StopWhenUnneeded = true; RefuseManualStart = true; };
    path = [ pkgs.coreutils ];
    serviceConfig = {
      Type = "exec";
      ExecStart = "${lib.getExe memory} watch";
      DynamicUser = true;
      PrivateNetwork = true;
      CapabilityBoundingSet = "";
      InaccessiblePaths = [ "-/srv/n9" ];
      MemoryMax = "32M";
      TasksMax = 8;
    };
  };
  systemd.services.ci-pilot-smoke = lib.recursiveUpdate (pilot "smoke") {
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "30s";
      RuntimeMaxSec = "infinity";
    };
  };
  # Beside system.slice and user.slice, so that the coordinators in the one and
  # Orca in the other both come first.
  systemd.slices.ci = {
    description = "CI runner and its broker, behind all other work";
    sliceConfig = { CPUWeight = "idle"; IOWeight = 1; };
  };
  environment.systemPackages = [ (pkgs.writeShellApplication {
    name = "ci-receive";
    runtimeInputs = with pkgs; [ coreutils util-linux systemd memory ];
    text = builtins.readFile ./runner-receive.sh;
  }) ];
}
