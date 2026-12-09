# A devbox's root filesystem: a login and work environment for one
# ordinary user. See ../../roles/guest/README.md.
{ lib, pkgs, runCommand, buildEnv, closureInfo, writeText, writeShellScript, pkgsStatic }:

let
  # What every shell has. Projects bring the rest: a flake (direnv), or mise.
  tools = with pkgs; [
    bashInteractive bubblewrap cacert coreutils curl diffutils direnv file findutils gawk getent gh git
    gnugrep gnused gnutar gzip jq less man mise nix nix-direnv openssh patch procps ripgrep
    rsync unzip util-linux which xz zellij zip zoxide zsh
  ];
  # ../../roles/remote: what its key may run here, and the only thing. Isolated
  # (-I) from Python files and settings that a run could leave in the home.
  remote-serve = pkgs.writeShellScriptBin "remote-serve" ''
    exec ${pkgs.python3}/bin/python3 -I ${pkgs.replaceVars ./remote-serve.py { hooks = ./hooks; }}
  '';
  env = buildEnv {
    name = "devbox-env";
    paths = tools ++ [ remote-serve ];
    pathsToLink = [ "/bin" "/share/man" "/share/zsh" "/share/nix-direnv" ];
    ignoreCollisions = true;
  };

  # Prebuilt programs (Bun, mise's tools) expect a standard Linux loader; nix-ld
  # provides it. Its libraries are where it looks without any environment, so a
  # program started with a clean one works too.
  ldLibraries = pkgs.runCommand "nix-ld-libraries" { } ''
    mkdir -p $out/lib
    for d in ${lib.concatStringsSep " " (map (p: "${lib.getLib p}/lib") (with pkgs; [ stdenv.cc.cc zlib openssl ]))}; do
      for f in $d/*.so*; do ln -sf $f $out/lib/; done
    done
    ln -s ${lib.fileContents "${pkgs.stdenv.cc}/nix-support/dynamic-linker"} $out/lib/ld.so
  '';
  # Fonts for headless browsers: with none, fontconfig finds nothing and Chromium
  # aborts on any page with a <select> (2026-12-09). DejaVu, and Noto (its Sans
  # covers the taka sign and Bengali), prebuilt; FONTCONFIG_FILE points every
  # session at them.
  fonts = pkgs.makeFontsConf { fontDirectories = with pkgs; [ dejavu_fonts noto-fonts ]; };

  loader = { aarch64-linux = "/lib/ld-linux-aarch64.so.1"; x86_64-linux = "/lib64/ld-linux-x86-64.so.2"; }
    .${pkgs.stdenv.hostPlatform.system};

  variables = {
    # The only way out is the proxy (a node's compose.yaml).
    HTTP_PROXY = "http://proxy:3128";
    HTTPS_PROXY = "http://proxy:3128";
    http_proxy = "http://proxy:3128";
    https_proxy = "http://proxy:3128";
    NO_PROXY = "localhost,127.0.0.1";
    LANG = "C.UTF-8";
    FONTCONFIG_FILE = "${fonts}";
    SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
    NIX_SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
    PATH = "/home/vscode/.local/bin:/home/vscode/.nix-profile/bin:/bin";
  };

  sshd = writeText "sshd_config" ''
    Port 2222
    HostKey /home/vscode/.devbox/ssh_host_ed25519_key
    PidFile none
    AllowUsers vscode
    AuthorizedKeysFile /etc/devbox/authorized_keys
    # the store's files are owned by this same user, not root
    StrictModes no
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitRootLogin no
    # A login box, not a way into its networks.
    DisableForwarding yes
    # notice a caller that vanished, so that what it started stops
    ClientAliveInterval 30
    Subsystem sftp internal-sftp
    SetEnv ${lib.concatStringsSep " " (lib.mapAttrsToList (n: v: "${n}=${v}") variables)}
  '';

  # sshd runs as the developer, so it can log in this user and nobody else.
  entrypoint = writeShellScript "devbox-entrypoint" ''
    set -eu
    export PATH=${env}/bin HOME=/home/vscode
    key=$HOME/.devbox/ssh_host_ed25519_key
    if [ ! -f "$key" ]; then
      mkdir -p -m 700 "$HOME/.devbox"
      ssh-keygen -q -t ed25519 -N "" -f "$key"
    fi
    exec ${pkgs.openssh}/bin/sshd -D -e -f ${sshd}
  '';

  # The whole system as one store path, so one garbage-collector root keeps it.
  system = runCommand "devbox-system" { } ''
    mkdir -p $out
    ln -s ${env} $out/env
    ln -s ${entrypoint} $out/entrypoint
    ln -s ${pkgs.nix-ld}/libexec/nix-ld $out/nix-ld
    ln -s ${ldLibraries} $out/nix-ld-libraries
    ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt $out/ca-bundle.crt
  '';
  closure = closureInfo { rootPaths = [ system ]; };
in
runCommand "devbox-image" { } ''
  mkdir -p $out/{etc/nix,etc/ssl/certs,etc/devbox,usr/bin,system,tmp,root} $out$(dirname ${loader})
  # where nix-ld looks on its own
  mkdir -p $out/run/current-system/sw/share/nix-ld
  ln -s ${system}/nix-ld-libraries/lib $out/run/current-system/sw/share/nix-ld/lib
  cp ${pkgsStatic.busybox}/bin/busybox $out/busybox
  cp ${./init.sh} $out/init
  cp ${closure}/registration $out/system/registration
  cp ${closure}/store-paths $out/system/store-paths
  echo ${system} > $out/system/path

  ln -s ${system}/env/bin $out/bin
  ln -s ${system}/env/bin/env $out/usr/bin/env
  ln -s ${system}/nix-ld $out${loader}
  ln -s ${system}/ca-bundle.crt $out/etc/ssl/certs/ca-bundle.crt
  ln -s ${system}/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt

  cat > $out/etc/passwd <<'E'
  root:x:0:0:root:/root:/bin/sh
  nobody:x:65534:65534:nobody:/:/bin/false
  vscode:x:1000:1000:developer:/home/vscode:/bin/zsh
  E
  cat > $out/etc/group <<'E'
  root:x:0:
  tty:x:5:
  nobody:x:65534:
  vscode:x:1000:
  E
  sed -i 's/^ *//' $out/etc/passwd $out/etc/group
  echo 'hosts: files dns' > $out/etc/nsswitch.conf
  cat > $out/etc/nix/nix.conf <<'E'
  experimental-features = nix-command flakes
  # One user, no privileges: no build users and no build sandbox.
  build-users-group =
  sandbox = false
  filter-syscalls = false
  max-jobs = 4
  # The store collects itself when the disk runs low, from 5 GiB free back to 15:
  # a worker's store grows with every project's shells and is never collected
  # otherwise (n8's reached 29 GB and filled its disk, 2026-12-08). Profiles are
  # roots, so the tools in them stay; a project's shell is fetched again if needed.
  min-free = 5368709120
  max-free = 16106127360
  E
  sed -i 's/^ *//' $out/etc/nix/nix.conf
  # Login shells reset PATH; put it back for every zsh, and load direnv.
  echo 'export PATH=${variables.PATH}' > $out/etc/zshenv
  cp $out/etc/zshenv $out/etc/profile
  cp ${./authorized_keys} $out/etc/devbox/authorized_keys
''
