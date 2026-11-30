# The inside of every devbox: the developer account, key-only sshd, Nix with
# flakes, optional Docker, and a few base tools. Nothing project-specific:
# projects bring their own tools (mise, Nix shells) into the home and
# workspaces, which outlive the VM.
#
# The VM's root filesystem is a tmpfs, rebuilt from this file on every start.
# Only /var (a disk image) and the shared datasets persist; see ./default.nix.
{ config, lib, pkgs, ... }:

let
  cfg = config.tux.devbox;
in
{
  # Set by ./default.nix from the devbox's entry in `tux.devboxes`.
  options.tux.devbox = with lib.types; {
    user = lib.mkOption { type = str; };
    uid = lib.mkOption { type = int; };
    authorizedKeys = lib.mkOption { type = listOf str; };
    docker = lib.mkOption { type = bool; };
    packages = lib.mkOption { type = listOf str; };
    zram = lib.mkOption { type = nullOr int; };
  };

  config = {
    system.stateVersion = "25.11";

    # The account is declared here in full; nothing inside the VM adds users.
    users.mutableUsers = false;
    users.users.${cfg.user} = {
      isNormalUser = true;
      inherit (cfg) uid;
      group = "users";
      home = "/home/${cfg.user}";
      createHome = false; # the home is the shared home dataset
      shell = pkgs.zsh;
      hashedPassword = "!"; # keys only
      extraGroups = [ "wheel" ] ++ lib.optional cfg.docker "docker";
      openssh.authorizedKeys.keys = cfg.authorizedKeys;
    };
    # The VM is the isolation boundary, so the developer is root inside it,
    # as in a devcontainer.
    security.sudo.wheelNeedsPassword = false;

    services.openssh = {
      enable = true;
      # On /var, so the host key survives restarts.
      hostKeys = [ { path = "/var/lib/ssh/ssh_host_ed25519_key"; type = "ed25519"; } ];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "no";
      };
    };

    # Containers for projects that simulate clusters. Rootful is fine: the VM
    # holds it. Its data is under /var, so images survive restarts.
    virtualisation.docker.enable = cfg.docker;

    # The numbers are zram's usual ones: prefer compressing idle memory early,
    # and never read ahead.
    zramSwap = lib.mkIf (cfg.zram != null) {
      enable = true;
      algorithm = "zstd";
      memoryPercent = 100;
      memoryMax = cfg.zram * 1024 * 1024;
      priority = 100;
    };
    boot.kernel.sysctl = lib.mkIf (cfg.zram != null) {
      "vm.swappiness" = 150;
      "vm.page-cluster" = 0;
    };

    nix.settings = {
      experimental-features = [ "nix-command" "flakes" ];
      trusted-users = [ cfg.user ];
    };

    # Prebuilt toolchains that mise and rustup download expect a standard
    # Linux loader; nix-ld provides it. So mise may take prebuilt binaries:
    # on NixOS it otherwise compiles every tool from source (all_compile
    # defaults to true there), which takes an hour for Node alone.
    programs.nix-ld.enable = true;
    environment.etc."mise/config.toml".text = ''
      [settings]
      all_compile = false
    '';
    # ~/.local/bin (Claude Code, relay) on every shell's PATH, login or not,
    # so `ssh devbox claude ...` works too.
    environment.localBinInPath = true;
    programs.zsh.enable = true;
    programs.direnv.enable = true;

    # bubblewrap: relay's job sandbox. perf: hardware counters (the VM gets
    # the host CPU's PMU). mise: the tool manager projects and the developer's
    # global tools (~/.config/mise) are declared in. gh: git's credential
    # helper for GitHub (`gh auth setup-git`). cloudflared: ssh to hosts behind
    # Cloudflare Access (`cloudflared access ssh`), such as ssh-2.
    environment.systemPackages = with pkgs; [
      bubblewrap
      cloudflared
      curl
      gh
      git
      mise
      perf
      rsync
    ] ++ map (name: pkgs.${name}) cfg.packages;
  };
}
