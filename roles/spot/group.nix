# A unit as its Auto Scaling group's machine (../../docs/plan-stable-spot.md, step
# 2): booted from an image of this system (spot.sh image), it may be any type of
# machine, and what makes it the unit is on the unit's own volume, which it
# attaches at start. User data names it: volume=vol-... (no secrets).
#
# Every way down ends the machine and lowers the group's size (spot-end): a
# machine that powers off is replaced by the group, forever if the cause stays.
{ lib, pkgs, ... }:

let
  tool = name: inputs: pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = inputs;
    text = builtins.readFile ./${name}.sh;
  };
  spot-end = tool "spot-end" [ pkgs.awscli2 pkgs.curl ];
  unit-volume = tool "unit-volume" [ pkgs.awscli2 pkgs.curl pkgs.coreutils pkgs.util-linux pkgs.systemd spot-end ];
  # What must be the unit's volume before it starts, never the machine's own disk.
  needs = paths: { RequiresMountsFor = lib.concatStringsSep " " paths; AssertPathIsMountPoint = paths; };
in
{
  systemd.services.unit-volume = {
    description = "Attach this unit's own volume";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe unit-volume;
      TimeoutStartSec = "15min"; # ten of them for a reclaimed machine to let it go
    };
  };

  # Labelled `unit` when made (spot.sh migrate): one machine has one unit's volume.
  # nofail and _netdev: it comes over the network, after boot, or not at all.
  fileSystems."/unit" = {
    device = "/dev/disk/by-label/unit";
    fsType = "ext4";
    options = [ "nofail" "_netdev" "x-systemd.requires=unit-volume.service" "x-systemd.after=unit-volume.service" "x-systemd.device-timeout=20min" ]; # beyond the service's own bound
  };
  fileSystems."/var/lib/docker" = { device = "/unit/docker"; fsType = "none"; options = [ "bind" "nofail" ]; depends = [ "/unit" ]; };
  fileSystems."/var/lib/spot" = { device = "/unit/spot"; fsType = "none"; options = [ "bind" "nofail" ]; depends = [ "/unit" ]; };

  # Docker never starts on an empty /var/lib/docker, however it is asked to (its
  # socket, idle.sh's docker ps); nor anything that is the unit without its identity.
  systemd.services.docker.unitConfig = needs [ "/var/lib/docker" ];
  systemd.sockets.docker.unitConfig.RequiresMountsFor = "/var/lib/docker";
  systemd.services.guest.unitConfig = needs [ "/var/lib/docker" "/var/lib/spot" ];
  # The volume has served as the unit: spot.sh migrate never copies over it again.
  systemd.services.guest.serviceConfig.ExecStartPre = "${pkgs.coreutils}/bin/touch /unit/served";
  systemd.services.reclaim.unitConfig = needs [ "/var/lib/docker" "/var/lib/spot" ];
  systemd.services.idle = {
    unitConfig = needs [ "/var/lib/docker" "/var/lib/spot" ];
    path = [ spot-end ];
    environment.SPOT_GROUP = "1"; # idle.sh ends the machine instead of powering off
  };
  environment.systemPackages = [ spot-end ];
}
