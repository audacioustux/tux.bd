# A spot unit (README.md): NixOS on EC2 with the newest kernel, Docker, and the
# devbox of ../guest, as on every worker. Who it is (its name, its tunnel's
# token, its devbox's host key) came once, from user data, to /var/lib/spot.
{ config, lib, pkgs, modulesPath, repo, ... }:

let
  script = name: inputs: lib.getExe (pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = inputs;
    text = builtins.readFile ./${name}.sh;
  });
  guest = script "guest" [ pkgs.docker pkgs.coreutils pkgs.gnugrep pkgs.gawk pkgs.jq ];
  # The syscalls Docker's own default filter allows (from the source of the Docker
  # that runs here), and more. Docker leaves io_uring out because it has often
  # been a way into the kernel; here the kernel is the newest, and what runs is
  # the owner's own work.
  filter = name: syscalls: pkgs.runCommand name { nativeBuildInputs = [ pkgs.jq ]; } ''
    jq --argjson names '${builtins.toJSON syscalls}' '.syscalls += [{ names: $names, action: "SCMP_ACT_ALLOW" }]' \
      ${config.virtualisation.docker.package.moby-src}/vendor/github.com/moby/profiles/seccomp/default.json > $out
  '';
  uring = [ "io_uring_setup" "io_uring_enter" "io_uring_register" ];
  # The devbox's: io_uring and a process's own performance counters, as a
  # project's runtime is built on the one and measures itself with the other.
  seccomp = filter "devbox-seccomp.json" (uring ++ [ "perf_event_open" ]);
  # The eBPF lane's (lanes.json): io_uring, and no performance counters. Docker's
  # filter allows bpf itself to a container that holds CAP_BPF.
  laneSeccomp = filter "lane-seccomp.json" uring;
in
{
  imports = [ "${modulesPath}/virtualisation/amazon-image.nix" ];

  system.stateVersion = "26.05";
  boot.kernelPackages = pkgs.linuxPackages_latest;
  # The kernel's own ENA driver: amazon-image's newer one is built from source,
  # and may not build yet for the newest kernel; a unit that cannot build its
  # system stays on the stock one.
  boot.extraModulePackages = lib.mkForce [ ];
  boot.loader.grub.configurationLimit = 5;
  time.timeZone = "UTC";

  # User data is read once, by the stock image's first start (user-data.sh).
  virtualisation.amazon-init.enable = false;

  # Old images and build cache go after each build (guest.sh), not on a timer
  # that could empty the cache just before a start.
  virtualisation.docker = {
    enable = true;
    daemon.settings.log-driver = "local"; # rotated, compressed
  };
  # Docker sends bridged traffic through the host's firewall, and the guest's
  # isolated networks give the host no route back to the devbox or the proxy:
  # a strict reverse-path check drops what they send each other.
  networking.firewall.checkReversePath = "loose";
  # Nor does the host take addresses on the containers' links.
  networking.dhcpcd.denyInterfaces = [ "veth*" "br-*" "docker*" ];

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    auto-optimise-store = true;
  };
  nix.gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 14d"; };

  # sshd (from amazon-image) is for the owner only, by key, through the
  # account's Instance Connect Endpoint: the security group lets nothing else in.
  services.openssh.settings.PasswordAuthentication = false;

  systemd.services.guest = {
    description = "The devbox, its proxy and its tunnel (../guest)";
    wantedBy = [ "multi-user.target" ];
    requires = [ "docker.service" ];
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    # A new system takes effect at the next start: no run is cut off.
    restartIfChanged = false;
    environment = {
      COMPOSE_FILE = "${repo}/roles/spot/compose.yaml";
      GUEST_SECCOMP = "${seccomp}";
      GUEST_LANE_SECCOMP = "${laneSeccomp}";
      CHECK = "${repo}/roles/guest/check.sh";
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = guest;
      ExecStop = "${guest} stop";
      TimeoutStartSec = "1h"; # the first start builds the images
    };
  };

  systemd.services.idle = {
    description = "Stop this machine once nothing has run or waited in it for a while";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = script "idle" [ pkgs.docker pkgs.jq pkgs.coreutils pkgs.systemd ];
      TimeoutStartSec = "10min";
    };
  };
  systemd.services.reclaim = {
    description = "Hold this machine when AWS warns it takes it back";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = script "reclaim" [ pkgs.curl pkgs.coreutils ];
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
  systemd.timers.idle = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "1min"; OnUnitActiveSec = "1min"; };
  };
}
