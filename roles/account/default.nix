# Accounts for work: ordinary users of this machine whose files, tools and
# servers stay in their own home. What they can and cannot reach: ./README.md.
{ config, lib, pkgs, ... }:

let
  inherit (lib) mkOption types;
  accounts = config.tux.accounts;
  each = f: lib.mapAttrsToList f accounts;
  zfs = "${config.boot.zfs.package}/bin/zfs";
  packing = lib.filterAttrs (_: box: box.packRepositories != [ ]) accounts;

  # Same retention as rpool/safe/home.
  snapshotPolicy = { hourly = 24; daily = 14; monthly = 3; autosnap = true; autoprune = true; };
  snapshotted = box: lib.attrNames (lib.filterAttrs (_: d: d.snapshots) box.datasets);

  # An account reaches a local server only if it runs that server itself: what
  # listens on localhost often trusts every local user. The first packet marks
  # the connection; an answer from anybody else's server is dropped. (TCP on
  # the loopback interface, which also carries the machine's own LAN address.)
  localRules = action: lib.concatStrings (each (_: box: let uid = toString box.uid; in ''
    ip46tables -w ${action} OUTPUT -o lo -p tcp --syn -m owner --uid-owner ${uid} -j CONNMARK --set-mark ${uid}
    ip46tables -w ${action} OUTPUT -o lo -p tcp -m connmark --mark ${uid} -m owner ! --uid-owner ${uid} -j DROP
  ''));

  accountOptions = { name, ... }: {
    options = {
      uid = mkOption {
        type = types.ints.between 1001 29999;
        description = "The account's uid, and the gid of its own group. Never an administrator's.";
      };

      authorizedKeys = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Public keys that may log in. There is no password.";
      };

      datasets = mkOption {
        default = { };
        description = "ZFS datasets that are the account's, by name. Created when missing, never destroyed.";
        type = types.attrsOf (types.submodule {
          options = {
            mountpoint = mkOption { type = types.path; description = "Where it is mounted."; };
            snapshots = mkOption {
              type = types.bool;
              default = true;
              description = "Snapshot it and send it off-machine. Off for what is rebuilt and churns.";
            };
          };
        });
      };

      memoryHigh = mkOption { type = types.str; example = "8G"; description = "Above this the account is slowed down."; };
      memoryMax = mkOption { type = types.str; example = "9G"; description = "Above this its programs are killed; the machine's are not."; };

      packages = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "nixpkgs packages in the account's shells. Projects bring theirs with a flake or mise.";
      };

      packRepositories = mkOption {
        type = types.listOf types.path;
        default = [ ];
        description = ''
          Git repositories packed at night, when the machine is idle, instead of by
          git's own gc (turned off in them). Only packing: nothing is deleted, so
          clones that borrow their objects are safe.
        '';
      };

      web = {
        enable = lib.mkEnableOption "reaching the account's web servers by name (./web.nix)";
        port = mkOption { type = types.port; description = "Loopback port of the web proxy."; };
        domain = mkOption { type = types.str; example = "example.com"; description = "`<name>-<port>.<domain>` is served from local port <port>."; };
        name = mkOption { type = types.strMatching "dev-[0-9]+"; example = "dev-3"; description = "`dev-` and a number."; };
        denyPorts = mkOption {
          type = types.listOf types.port;
          default = [ 3900 3901 3903 5432 6379 ];
          description = "Ports in 3000-9999 never served: databases, and this machine's own services.";
        };
      };
    };
  };
in
{
  imports = [ ./web.nix ];

  options.tux.accounts = mkOption {
    type = types.attrsOf (types.submodule accountOptions);
    default = { };
    description = "Accounts for work, by login name. See ./README.md.";
  };

  config = lib.mkIf (accounts != { }) {
    assertions = each (name: _: {
      assertion = !(lib.any (g: lib.elem g config.users.users.${name}.extraGroups) [ "wheel" "docker" "libvirtd" "kvm" "disk" ]);
      message = "tux.accounts.${name}: an account for work must not be in a group that amounts to root.";
    });

    users.users = lib.mapAttrs (name: box: {
      isNormalUser = true;
      inherit (box) uid;
      group = name;
      home = "/home/${name}";
      createHome = false; # a dataset
      homeMode = "700";
      shell = pkgs.zsh;
      hashedPassword = "!"; # keys only
      linger = true; # its services run without a login
      openssh.authorizedKeys.keys = box.authorizedKeys;
      packages = map (p: pkgs.${p}) box.packages;
    }) accounts;
    users.groups = lib.mapAttrs (_: box: { gid = box.uid; }) accounts;

    systemd.slices = lib.mapAttrs' (_: box: lib.nameValuePair "user-${toString box.uid}" {
      overrideStrategy = "asDropin";
      sliceConfig = {
        MemoryHigh = box.memoryHigh;
        MemoryMax = box.memoryMax;
        CPUWeight = 50; # the machine's services come first
        IOWeight = 50;
        TasksMax = 16384;
      };
    }) accounts;

    networking.firewall.extraCommands = localRules "-A";
    networking.firewall.extraStopCommands = lib.replaceStrings [ "\n" ] [ " 2>/dev/null || true\n" ] (localRules "-D");

    systemd.services = lib.mapAttrs' (name: box: lib.nameValuePair "git-pack-${name}" {
      description = "Pack ${name}'s git repositories";
      # not while others want the CPU
      unitConfig.ConditionCPUPressure = "user.slice:10%/1min";
      path = [ pkgs.git ];
      serviceConfig = { Type = "oneshot"; User = name; CPUSchedulingPolicy = "idle"; IOSchedulingClass = "idle"; Nice = 19; TimeoutStartSec = "1h"; };
      script = lib.concatMapStrings (repo: ''
        if [ -d ${repo}/.git ]; then
          git -C ${repo} config gc.auto 0
          git -C ${repo} config maintenance.auto false
          git -C ${repo} maintenance run --quiet --task=loose-objects
          git -C ${repo} -c core.multiPackIndex=true maintenance run --quiet --task=incremental-repack
          git -C ${repo} count-objects -v 2>/dev/null | grep -E "^(count|packs)" || true
        fi
      '') box.packRepositories;
    }) packing // {
      # `zfs mount -a` mounts these datasets, and nothing ordered it after the
      # fstab mounts they sit in: when it won the race, /home was mounted over
      # them and the account found an empty home that was not its own.
      zfs-mount.unitConfig.WantsMountsFor = lib.unique (lib.concatLists (each (_: box:
        map (d: dirOf d.mountpoint) (lib.attrValues box.datasets))));

      account-datasets = {
        description = "Ensure the accounts' ZFS datasets exist";
        wantedBy = [ "multi-user.target" ];
        after = [ "zfs.target" ];
        before = [ "sshd.service" "systemd-logind.service" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = lib.concatStrings (each (name: box: lib.concatStrings (lib.mapAttrsToList (dataset: d: ''
          if ! ${zfs} list ${dataset} >/dev/null 2>&1; then
            ${zfs} create -p -o mountpoint=${d.mountpoint} ${dataset}
            chown ${name}:${name} ${d.mountpoint}
          fi
        '') box.datasets)));
      };
    };

    systemd.timers = lib.mapAttrs' (name: _: lib.nameValuePair "git-pack-${name}" {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = "04:30"; RandomizedDelaySec = "20min"; };
    }) packing;

    services.sanoid.datasets = lib.mkMerge (each (_: box: lib.genAttrs (snapshotted box) (_: snapshotPolicy)));
    tux.backup.datasets = lib.concatLists (each (_: snapshotted));

    # What every account's tools expect of the machine. Prebuilt toolchains that
    # mise and rustup download want a standard Linux loader; nix-ld provides it,
    # so mise may take prebuilt binaries (on NixOS it compiles by default).
    programs.nix-ld.enable = true;
    environment.etc."mise/config.toml".text = ''
      [settings]
      all_compile = false
    '';
    environment.localBinInPath = true; # ~/.local/bin, in every shell
    programs.zsh.enable = true;
    programs.direnv.enable = true;

    # bubblewrap: relay's job sandbox. gh: git's credential helper.
    # cloudflared: ssh to machines behind Access. awscli2: `remote` wakes the
    # spot units with it (../spot).
    environment.systemPackages = with pkgs; [ awscli2 bubblewrap cloudflared curl gh git mise perf rsync ];

    # An account is not a trusted Nix user (that amounts to root), so the caches
    # it may use are named here.
    nix.settings = {
      trusted-substituters = [ "https://nix-community.cachix.org" "https://mirror.sjtu.edu.cn/nix-channels/store" ];
      trusted-public-keys = [ "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs=" ];
    };
  };
}
