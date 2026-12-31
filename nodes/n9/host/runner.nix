{ pkgs, lib, ... }:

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
  check = pkgs.writeShellScript "runner-check" ("set -- arm /etc/ci-job\n" + builtins.readFile ./runner-check.sh);
  listen = pkgs.writeShellScript "runner-listen" (builtins.readFile ./runner-listen.sh);
  smoke = pkgs.writeShellScript "runner-smoke" (builtins.readFile ./runner-smoke.sh);
  closure = pkgs.closureInfo { rootPaths = [ tools check listen smoke ]; };
  sandbox = pkgs.writeShellScript "runner-sandbox" (builtins.readFile ./runner-sandbox.sh);
  input = "/run/ci-input/n9";
  pilot = mode: {
    description = "Run a disposable ARM CI ${mode}";
    restartIfChanged = false;
    path = [ pkgs.bubblewrap ];
    environment = {
      tools = "${tools}";
      closure = "${closure}/store-paths";
      ca = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      loader = pkgs.stdenv.cc.bintools.dynamicLinker;
      inherit (platform) interpreter;
      check = "${check}";
      listen = "${listen}";
      smoke = "${smoke}";
    };
    serviceConfig = {
      Type = "exec";
      ExecStart = "${sandbox} ${mode}";
      Restart = "no";
      KillMode = "control-group";
      RuntimeMaxSec = "15min";
      TimeoutStopSec = "15s";
      DynamicUser = true;
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateNetwork = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectKernelLogs = true;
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
      CPUWeight = 25;
      IOWeight = 25;
      MemoryHigh = "10G";
      MemoryMax = "12G";
      MemorySwapMax = 0;
      TasksMax = 512;
      OOMPolicy = "kill";
      OOMScoreAdjust = 500;
    } // lib.optionalAttrs (mode == "start") {
      SupplementaryGroups = [ "ci-egress-clients" ];
      LoadCredential = [ "jit:${input}/jit" "job:${input}/job" ];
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
    bindsTo = [ "n9-volume.service" ];
    # Stop the runner before its broker without starting the broker at boot.
    after = [ "ci-egress.socket" "ci-egress.service" "n9-volume.service" ];
    unitConfig.AssertPathExists = [ "${input}/job" "${input}/jit" ];
  };
  systemd.services.ci-pilot-smoke = lib.recursiveUpdate (pilot "smoke") {
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "30s";
      RuntimeMaxSec = "infinity";
    };
  };
  environment.systemPackages = [ (pkgs.writeShellApplication {
    name = "ci-receive";
    runtimeInputs = with pkgs; [ coreutils util-linux gawk systemd ];
    text = builtins.readFile ./runner-receive.sh;
  }) ];
}
