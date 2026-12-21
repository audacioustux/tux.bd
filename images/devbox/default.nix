# A devbox's root filesystem: a login and work environment for one
# ordinary user. See ../../roles/guest/README.md.
{ lib, pkgs, runCommand, buildEnv, closureInfo, pkgsStatic }:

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
  libraryDirs = lib.concatMapStringsSep " " (p: "${lib.getLib p}/lib")
    (with pkgs; [ stdenv.cc.cc zlib openssl ]);
  ldLibraries = runCommand "nix-ld-libraries" { } ''
    mkdir -p $out/lib
    for d in ${libraryDirs}; do
      for f in $d/*.so*; do ln -sf $f $out/lib/; done
    done
    ln -s ${pkgs.stdenv.cc.bintools.dynamicLinker} $out/lib/ld.so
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

  sshd = pkgs.replaceVars ./sshd_config {
    environment = lib.concatStringsSep " " (lib.mapAttrsToList (n: v: "${n}=${v}") variables);
  };
  entrypoint = pkgs.replaceVarsWith {
    name = "devbox-entrypoint";
    src = ./entrypoint.sh;
    isExecutable = true;
    postCheck = ''${pkgs.stdenv.shellDryRun} "$target"'';
    replacements = {
      shell = pkgs.runtimeShell;
      inherit (pkgs) openssh;
      inherit env sshd;
    };
  };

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

  cp ${./passwd} $out/etc/passwd
  cp ${./group} $out/etc/group
  cp ${./nix.conf} $out/etc/nix/nix.conf
  echo 'hosts: files dns' > $out/etc/nsswitch.conf
  # Login shells reset PATH; put it back for every zsh.
  echo 'export PATH=${variables.PATH}' > $out/etc/zshenv
  cp $out/etc/zshenv $out/etc/profile
  cp ${./authorized_keys} $out/etc/devbox/authorized_keys
''
