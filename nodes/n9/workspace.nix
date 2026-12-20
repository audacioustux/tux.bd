{ lib, pkgs, ... }:

let
  # Keep the Bun executable intact, including its embedded application.
  omp = pkgs.runCommand "omp-19.8.6" {
    src = pkgs.fetchurl {
      url = "https://github.com/can1357/oh-my-pi/releases/download/v19.8.6/omp-linux-arm64";
      hash = "sha256-8QEpuxDyNiflMtBF6oMWPF5tAu1tnCV5N39DSIzC8ds=";
    };
  } ''
    install -Dm755 "$src" "$out/bin/omp"
  '';

  # OMP passes container flags even on a host with user namespaces.
  browser = pkgs.writeShellApplication {
    name = "chromium";
    text = ''
      args=()
      for arg do
        case $arg in
          --no-sandbox|--disable-setuid-sandbox) ;;
          *) args+=("$arg") ;;
        esac
      done
      exec ${lib.getExe pkgs.chromium} "''${args[@]}"
    '';
  };

  # Give the system services the same environment as an SSH login, but
  # source it only as dev. Both the web client and SSH see one socket tree.
  session = command: settings: {
    wantedBy = [ "n9-volume.service" ];
    bindsTo = [ "n9-volume.service" ];
    after = [ "n9-volume.service" "srv-n9.mount" ];
    partOf = [ "srv-n9.mount" ];
    unitConfig.AssertPathIsMountPoint = "/srv/n9";
    serviceConfig = {
      User = "dev";
      WorkingDirectory = "/workspaces";
      UMask = "0077";
      Type = "exec";
    } // settings;
    environment.TERM = "xterm-256color";
    script = ''
      . /etc/set-environment
      exec ${lib.getExe pkgs.zellij} ${command}
    '';
  };
in
{
  programs.nix-ld.enable = true;
  environment.localBinInPath = true;
  environment.systemPackages = with pkgs; [
    omp browser zellij
    bun nodejs_24 typescript typescript-language-server
    cargo rustc clippy rustfmt rust-analyzer gcc gnumake pkg-config python3
    git gh fd ripgrep jq unzip zip shellcheck nixfmt
  ];
  fonts.packages = with pkgs; [ dejavu_fonts noto-fonts ];
  environment.sessionVariables = {
    PUPPETEER_EXECUTABLE_PATH = lib.getExe browser;
    ZELLIJ_SOCKET_DIR = "/run/zellij-$USER";
    ZELLIJ_CONFIG_FILE = pkgs.writeText "n9.kdl" ''
      web_sharing "on"
      session_serialization false
      show_release_notes false
      show_startup_tips false
    '';
  };
  systemd.tmpfiles.rules = [ "d /run/zellij-dev 0700 dev dev -" ];

  systemd.services.n9-web = session "web --ip 127.0.0.1 --port 8082" {
    Restart = "on-failure";
    RestartSec = "5s";
  };
  # The profile arrives over dev SSH after first initialization. On later
  # boots open the saved conversation, not a serialized pane or pending job.
  systemd.services.n9-omp = session ''attach --create-background n9 -- omp --session-id "$(</srv/n9/session)"'' {
    ExecCondition = map (name: "${pkgs.coreutils}/bin/test -s /srv/n9/dev/.omp/agent/${name}") [
      "config.yml" "models.yml" "omni.tux.bd.key"
    ];
    ExitType = "cgroup"; # the CLI exits after spawning the detached server
  };
}
