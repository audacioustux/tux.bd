# Off-machine backup: ZFS replication with syncoid to another ZFS host.
#
# Each dataset in `tux.backup.datasets` is sent, raw, to <target>/<name> on
# <host>: its blocks leave this machine still encrypted and compressed, so the
# receiving host stores ciphertext and never holds the key. Nothing is mounted
# there. The snapshots sent are sanoid's (no extra syncoid snapshots), and
# snapshots sanoid prunes here are pruned there too, so both sides keep the same
# history (24 hourly, 14 daily, 3 monthly).
#
# A run while the host is off just fails and the next one catches up from the
# last snapshot both sides share.
#
# The receiving side: a dedicated account, limited by `zfs allow` to <target>
# (see ../imac/setup-backup-receiver.sh). This side's key:
# /var/lib/syncoid/backup_ed25519, made once with
#   sudo -u syncoid ssh-keygen -t ed25519 -N "" -f /var/lib/syncoid/backup_ed25519
#
# Restore a dataset, as root here:
#   ssh <user>@<host> zfs send -w <target>/<name>@<snapshot> | zfs receive -u <pool>/<dataset>
#   zfs load-key -L file:///etc/zfs/safe.key <pool>/<dataset> && zfs mount <pool>/<dataset>
{ config, lib, ... }:

let
  inherit (lib) mkOption types;
  cfg = config.tux.backup;

  # "rpool/safe/devbox/main/home" -> "safe-devbox-main-home": one flat name per dataset.
  name = dataset: lib.replaceStrings [ "/" ] [ "-" ] (lib.removePrefix "rpool/" dataset);
in
{
  options.tux.backup = {
    enable = lib.mkEnableOption "off-machine ZFS backup with syncoid";

    host = mkOption {
      type = types.str;
      description = "The receiving ZFS host: an address or a resolvable name.";
    };

    hostKey = mkOption {
      type = types.str;
      description = "The receiving host's sshd ed25519 public key, pinned so no key is trusted on first use.";
    };

    user = mkOption {
      type = types.str;
      default = "zfsrecv";
      description = "The receiving account; `zfs allow` limits it to `target`.";
    };

    target = mkOption {
      type = types.str;
      example = "imac/backup/hp1";
      description = "The parent dataset on the receiving host.";
    };

    datasets = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = ''
        Local datasets to replicate, each to <target>/<name> (slashes become
        dashes, the pool name is dropped). Each must be snapshotted by sanoid.
      '';
    };

    interval = mkOption {
      type = types.str;
      default = "hourly";
      description = "How often to replicate (a systemd calendar expression).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.syncoid = {
      enable = true;
      inherit (cfg) interval;
      # A string, not a Nix path, so the private key is never copied into the store.
      sshKey = "/var/lib/syncoid/backup_ed25519";
      commands = lib.listToAttrs (map (ds: lib.nameValuePair "backup-${name ds}" {
        source = ds;
        target = "${cfg.user}@${cfg.host}:${cfg.target}/${name ds}";
        sendOptions = "w"; # raw: encrypted and compressed as stored
        recvOptions = "u"; # never mounted on the receiving host
        extraArgs = [
          "--compress=none"            # raw blocks are ciphertext: nothing to gain
          "--no-sync-snap"             # send sanoid's snapshots only
          "--delete-target-snapshots"  # prune there what sanoid pruned here
          "--no-privilege-elevation"   # zfs allow, not sudo, on both sides
          # A host that sleeps or drops off Wi-Fi fails the run in about 3 minutes
          # instead of hanging it; the next run resumes the interrupted receive.
          "--sshoption=ServerAliveInterval=30"
          "--sshoption=ServerAliveCountMax=6"
        ];
      }) cfg.datasets);
    };

    programs.ssh.knownHosts.tux-backup = {
      hostNames = [ cfg.host ];
      publicKey = cfg.hostKey;
    };
  };
}
