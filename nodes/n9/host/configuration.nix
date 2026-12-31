{ lib, pkgs, modulesPath, ... }:

{
  imports = [
    "${modulesPath}/virtualisation/amazon-image.nix"
    ./workspace.nix
    ./viewer.nix
    ./console.nix
    ./runner.nix
  ];
  system.stateVersion = "26.05";
  networking.hostName = "n9";
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # One crashed browser or language server can fill the root disk with its
  # memory image and stop every project on the host.
  systemd.coredump.settings.Coredump = {
    Storage = "none";
    ProcessSizeMax = 0;
  };

  # Without swap, a full memory makes the kernel read programs from disk over
  # and over: on 24 December n9 stopped answering for 15 minutes and had to be
  # rebooted. End the largest job before that; sessions and SSH come last.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 6;
    freeMemKillThreshold = 3;
    extraArgs = [ "--avoid" "^(omp( daemon)?|zellij|sshd.*|systemd.*|nginx|cloudflared)$" ];
  };

  # Keep the stock metadata fetcher and root key installation, but never
  # interpret user data as a script or a Nix expression on a running host.
  virtualisation.amazon-init.enable = false;
  services.amazon-ssm-agent.enable = lib.mkForce false;
  services.openssh = {
    hostKeys = [ { type = "ed25519"; path = "/etc/ssh/ssh_host_ed25519_key"; } ];
    settings = {
      AllowUsers = [ "root" "dev" ];
      AuthenticationMethods = "publickey";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AllowAgentForwarding = false;
      AllowStreamLocalForwarding = false;
      PermitOpen = "127.0.0.1:8082";
      PermitListen = "127.0.0.1:19222";
    };
    # Only n9-volume can publish this link. Never accept a key from an
    # unverified mount, even if it happens to contain a populated home.
    extraConfig = ''
      Match User dev
        AuthorizedKeysFile /run/n9-volume/authorized_keys
    '';
  };
  systemd.services.print-host-key.script = lib.mkForce ''
    printf 'N9HOST %s\n' "$(</etc/ssh/ssh_host_ed25519_key.pub)" > /dev/console
  '';

  # The instance role belongs to the host, not to shells or the browser.
  # nftables reloads atomically. Keep the last rules even on service stop.
  networking.nftables = {
    enable = true;
    tables.imds = {
      family = "inet";
      content = builtins.readFile ./imds.nft;
    };
  };
  systemd.services.nftables.serviceConfig.ExecStop = lib.mkForce [ ];
  systemd.services.sshd = {
    bindsTo = [ "nftables.service" ];
    after = [ "nftables.service" ];
  };

  users.groups.dev.gid = 1100;
  users.users.dev = {
    isNormalUser = true;
    uid = 1100;
    group = "dev";
    home = "/srv/n9/dev";
    createHome = false;
    # Without it, logind deletes dev's files in /dev/shm, running databases'
    # shared memory included, each time dev's last SSH login ends.
    linger = true;
  };
  systemd.tmpfiles.rules = [
    "d /srv/n9 0755 root root -"
    "L /workspaces - - - - /srv/n9/dev/workspaces"
  ];

  systemd.services.n9-volume = {
    description = "Attach and verify the n9 workspace disk";
    restartIfChanged = false; # every session and service on the disk is bound to it
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" "fetch-ec2-metadata.service" ];
    bindsTo = [ "nftables.service" ];
    after = [ "network-online.target" "fetch-ec2-metadata.service" "nftables.service" ];
    path = with pkgs; [ awscli2 curl diffutils util-linux ];
    script = builtins.readFile ./volume.sh;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      RuntimeDirectory = "n9-volume";
      Restart = "on-failure";
      RestartSec = "10s";
      TimeoutStartSec = "1min";
    };
  };
}
