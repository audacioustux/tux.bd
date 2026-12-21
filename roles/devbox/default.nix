# Devboxes: NixOS virtual machines for development work, one per entry in
# `tux.devboxes`. What they are, how to add one, and how to roll back: ./README.md.
#
# A devbox is a VM, not a container, because it needs its own kernel: relay's
# sandbox mounts a fresh /proc, and projects run nested containers, which
# systemd-nspawn does not allow.
#
# Each devbox gets the same layout on the host:
#
#   rpool/safe/devbox/<name>/home        -> /srv/devbox/<name>/home         snapshotted
#   rpool/safe/devbox/<name>/workspaces  -> /srv/devbox/<name>/workspaces   snapshotted
#   rpool/local/devbox/<name>/<slug>     -> /srv/devbox/<name>/local/<slug> not snapshotted
#   rpool/local/devbox/<name>/vm         -> /srv/devbox/<name>/vm           not snapshotted
#
# and inside the VM those appear as /home/<user>, /workspaces, and
# /home/<user>/<path> for each entry of `unsnapshottedPaths`, shared over
# virtiofs. The vm dataset holds the VM's disk images: /var, which persists
# (Docker's data, the sshd host key), and the writable Nix store layer, which
# is recreated on every start.
{ config, lib, pkgs, ... }:

let
  inherit (lib) mkOption types;

  # microvm.nix, pinned. To update: pick a commit, then
  #   nix-prefetch-url --unpack https://github.com/microvm-nix/microvm.nix/archive/<rev>.tar.gz
  microvm = builtins.fetchTarball {
    url = "https://github.com/microvm-nix/microvm.nix/archive/430a46d03ef15f1b8b715fafa85f21847960b783.tar.gz";
    sha256 = "1bw4ma5ykr5hz8r0hcikw3adgnfnmcgaww147rqm0f9aayxqzfws";
  };

  devboxes = config.tux.devboxes;

  root = name: "/srv/devbox/${name}";

  # ".local/share/relay" -> "local-share-relay": one flat dataset name per path.
  slug = path: lib.replaceStrings [ "/" ] [ "-" ] (lib.removePrefix "." path);

  snapshotted = lib.concatMap (name: [
    "rpool/safe/devbox/${name}/home"
    "rpool/safe/devbox/${name}/workspaces"
  ]) (lib.attrNames devboxes);

  datasetsFor = name: box:
    let
      shares = lib.concatMap (path: [ (slug path) path ]) box.unsnapshottedPaths;
      args = [ name (root name) (toString box.uid) ] ++ shares;
    in "prepare_devbox ${lib.escapeShellArgs args}";

  devboxOptions = { name, ... }: {
    options = {
      sshPort = mkOption {
        type = types.port;
        description = ''
          Host port forwarded to the devbox's sshd, on 127.0.0.1 only. Every
          devbox needs a port of its own. Reach it from the host, or through the
          host's Cloudflare connector, which connects on localhost.
        '';
      };

      vcpu = mkOption {
        type = types.ints.positive;
        default = 4;
        description = "Virtual CPU cores.";
      };

      memory = mkOption {
        type = types.ints.positive;
        default = 4096;
        description = "Memory in MiB. Fixed while the devbox runs; the host keeps the rest.";
      };

      varSize = mkOption {
        type = types.ints.positive;
        default = 131072;
        description = ''
          Size in MiB of the VM's /var image (sparse: it takes only what is
          written). Holds Docker's images and volumes. Growing it later means
          resizing the image; see ./README.md.
        '';
      };

      storeSize = mkOption {
        type = types.ints.positive;
        default = 65536;
        description = ''
          Size in MiB of the VM's writable Nix store layer (sparse). It is
          recreated on every start; see ./README.md.
        '';
      };

      user = mkOption {
        type = types.str;
        default = "vscode";
        description = "The developer account inside the devbox.";
      };

      uid = mkOption {
        type = types.int;
        default = 1000;
        description = ''
          The account's uid. It matches the host owner's uid, so files in the
          shared datasets need no chown in either direction.
        '';
      };

      authorizedKeys = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Public keys allowed to log in as the developer account.";
      };

      docker = mkOption {
        type = types.bool;
        default = false;
        description = "A Docker daemon inside the devbox, with the developer in its group.";
      };

      zram = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = ''
          Compressed swap in the devbox's own memory, in MiB. Memory spikes slow
          it down instead of killing programs, and nothing is written to disk.
        '';
      };

      packages = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "postgresql_18" "redis" ];
        description = ''
          nixpkgs packages every shell in the devbox has. They come from the
          host's store, so unlike `nix profile` they survive a restart.
        '';
      };

      web = {
        enable = lib.mkEnableOption "reaching the devbox's web servers by name (./web.nix)";
        port = mkOption {
          type = types.port;
          description = "Host port (127.0.0.1) forwarded to the devbox's web proxy.";
        };
        domain = mkOption {
          type = types.str;
          example = "example.com";
          description = "`<name>-<port>.<domain>` is served from port <port> inside the devbox.";
        };
        name = mkOption {
          type = types.strMatching "dev-[0-9]+";
          example = "dev-3";
          description = "`dev-` and the devbox's node number.";
        };
        denyPorts = mkOption {
          type = types.listOf types.port;
          default = [ 5432 6379 ];
          description = "Ports in 3000-9999 never served: databases.";
        };
      };

      unsnapshottedPaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ ".local/share/relay" ];
        description = ''
          Paths under the account's home kept on a dataset without snapshots.
          For large data that churns, such as clones and caches, where
          snapshots would pin deleted space for months.
        '';
      };
    };
  };

  # The VM side of one devbox: hardware, shares and ports, then ./guest.nix.
  vmFor = name: box: {
    autostart = true;
    config = {
      imports = [ ./guest.nix ./web.nix ];
      tux.devbox = { inherit (box) user uid authorizedKeys docker packages web zram; };

      # The host's kernel, so the devbox has the same io_uring and eBPF features.
      boot.kernelPackages = config.boot.kernelPackages;

      microvm = {
        hypervisor = "qemu";
        inherit (box) vcpu;
        mem = box.memory;

        # User-mode networking: outbound access with no host network setup.
        # Inbound, only sshd and the web proxy, and only from the host itself.
        interfaces = [ { type = "user"; id = "usernet"; mac = "02:00:00:00:00:01"; } ];
        forwardPorts = [ { from = "host"; host.address = "127.0.0.1"; host.port = box.sshPort; guest.port = 22; } ]
          ++ lib.optional box.web.enable { from = "host"; host.address = "127.0.0.1"; host.port = box.web.port; guest.port = 8088; };

        shares = [
          { proto = "virtiofs"; tag = "ro-store"; source = "/nix/store"; mountPoint = "/nix/.ro-store"; posixAcl = false; }
          { proto = "virtiofs"; tag = "home"; source = "${root name}/home"; mountPoint = "/home/${box.user}"; }
          { proto = "virtiofs"; tag = "workspaces"; source = "${root name}/workspaces"; mountPoint = "/workspaces"; }
        ] ++ map (p: {
          proto = "virtiofs";
          tag = slug p;
          source = "${root name}/local/${slug p}";
          mountPoint = "/home/${box.user}/${p}";
        }) box.unsnapshottedPaths;

        # Builds inside the VM go to a layer over the shared host store.
        writableStoreOverlay = "/nix/.rw-store";
        volumes = [
          { image = "${root name}/vm/var.img"; mountPoint = "/var"; size = box.varSize; }
          { image = "${root name}/vm/nix-store-overlay.img"; mountPoint = "/nix/.rw-store"; size = box.storeSize; }
        ];
      };
    };
  };
in
{
  imports = [ "${microvm}/nixos-modules/host" ];

  options.tux.devboxes = mkOption {
    type = types.attrsOf (types.submodule devboxOptions);
    default = { };
    description = "Development VMs, by name. See ./README.md.";
  };

  config = lib.mkIf (devboxes != { }) {
    microvm.vms = lib.mapAttrs vmFor devboxes;

    systemd.services = lib.mkMerge [
      {
        devbox-datasets = {
          description = "Ensure ZFS datasets for the devboxes exist";
          wantedBy = [ "multi-user.target" ];
          after = [ "zfs.target" ];
          before = map (name: "microvm@${name}.service") (lib.attrNames devboxes);
          serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
          path = [ config.boot.zfs.package ];
          script = builtins.readFile ./datasets.sh + lib.concatLines (lib.mapAttrsToList datasetsFor devboxes);
        };
      }

      # A devbox never starts before its datasets are mounted. Its writable
      # store layer starts empty each time: the Nix database inside the VM
      # forgets what it built across a restart, so a kept layer would be stale.
      (lib.mapAttrs' (name: _: lib.nameValuePair "microvm@${name}" {
        requires = [ "devbox-datasets.service" ];
        after = [ "devbox-datasets.service" ];
        preStart = lib.mkBefore "rm -f ${root name}/vm/nix-store-overlay.img";
      }) devboxes)
    ];

    # Only the snapshotted datasets go off-machine (../backup-sender).
    tux.backup.datasets = snapshotted;
    services.sanoid.datasets = import ../backup-sender/snapshots.nix lib snapshotted;
  };
}
