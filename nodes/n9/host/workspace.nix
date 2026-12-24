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
    text = builtins.replaceStrings [ "@chromium@" ] [ (lib.getExe pkgs.chromium) ]
      (builtins.readFile ./chromium.sh);
  };

  # Give the system services the same environment as an SSH login, but
  # source it only as dev. Both the web client and SSH see one socket tree.
  # A live deploy leaves running agents alone; they take changes on a restart.
  session = command: settings: {
    restartIfChanged = false;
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
      # One project may not take the whole machine. Above this the kernel
      # kills one of its processes: normally a job, as omp marks its shell
      # jobs to go first, but possibly omp itself. The unit stays active.
      MemoryMax = "40%";
      OOMPolicy = "continue";
    } // settings;
    environment.TERM = "xterm-256color";
    script = ''
      . /etc/set-environment
      exec ${lib.getExe pkgs.zellij} ${command}
    '';
  };

  test = "${pkgs.coreutils}/bin/test";
  profile = map (name: "${test} -s /srv/n9/dev/.omp/agent/${name}") [
    "config.yml" "models.yml" "omni.tux.bd.key"
  ];

  # Opt-in project coordinators: Zellij session <name> resumes the OMP
  # conversation whose UUID dev keeps in ~/.config/n9/<name>.session, in the
  # dedicated checkout /workspaces/<name>-coordinator, with that checkout's
  # local coordinator rules. Without all three, a dev-owned ID file, or the
  # profile, the unit is skipped; also while a session of that name exists,
  # such as one started by hand before this unit was deployed.
  projects = [ "tickify" "anydrop" "cortex" "thegrid" ];
  project = name:
    let
      dir = "/workspaces/${name}-coordinator";
      id = "/srv/n9/dev/.config/n9/${name}.session";
      rules = ".omp/rules/n9-coordinator.md";
    in
    lib.nameValuePair "n9-project-${name}" (session
      ''attach --create-background ${name} -- omp --session-id "$(<${id})" --append-system-prompt ${rules}''
      {
        WorkingDirectory = "-${dir}"; # missing: ExecCondition skips the unit
        ExecCondition = profile ++ map (check: "${test} ${check}") [
          "-d ${dir}" "-s ${dir}/${rules}" "-s ${id}" "-O ${id}"
        ] ++ [
          (pkgs.writeShellScript "n9-project-${name}-absent" ''
            . /etc/set-environment
            ! ${lib.getExe pkgs.zellij} list-sessions --short 2>/dev/null | ${lib.getExe pkgs.gnugrep} -qxF ${name}
          '')
        ];
        ExitType = "cgroup";
      });
in
{
  imports = [ { systemd.services = lib.listToAttrs (map project projects); } ];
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
    ZELLIJ_CONFIG_FILE = "${./n9.kdl}";
  };
  systemd.tmpfiles.rules = [ "d /run/zellij-dev 0700 dev dev -" ];

  # Browsers reconnect after a restart. A session first opened in the browser
  # is this unit's child and would end with it; deploy.sh refuses in that case.
  systemd.services.n9-web = session "web --ip 127.0.0.1 --port 8082" {
    Restart = "on-failure";
    RestartSec = "5s";
  } // { restartIfChanged = true; };
  # The profile arrives over dev SSH after first initialization. On later
  # boots open the saved conversation, not a serialized pane or pending job.
  systemd.services.n9-omp = session ''attach --create-background n9 -- omp --session-id "$(</srv/n9/session)"'' {
    ExecCondition = profile;
    ExitType = "cgroup"; # the CLI exits after spawning the detached server
  };
}
