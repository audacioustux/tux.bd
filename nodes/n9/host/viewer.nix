{ lib, pkgs, ... }:

# The project viewer: a separate Zellij with its own user, token database and
# sockets. Read-only tokens attach as watchers to the one session, tickify,
# which shows only a status file the trusted publisher replaces atomically.
# Nothing here reaches dev's home, /workspaces or dev's Zellij sockets.
let
  user = "n9-viewer";
  home = "/srv/n9/viewer"; # on the verified, encrypted workspace volume
  data = "${home}/.local/share/zellij"; # Zellij keeps tokens.db here
  sockets = "/run/n9-viewer";
  zellij = lib.getExe pkgs.zellij;
  execline = "${pkgs.execline}/bin/execlineb";

  # A fixed program, never a shell: watch execs cat on one root-published file.
  renderer = pkgs.writeScript "n9-tickify-status" ''
    #!${execline} -P
    ${pkgs.procps}/bin/watch -t -n 10 -x ${pkgs.coreutils}/bin/cat -- /run/n9-status/tickify.txt
  '';
  # The fixed client: a sane size on script's PTY, then attach. Its stdin
  # carries nothing, and the session accepts no keys anyway.
  client = pkgs.writeScript "n9-viewer-client" ''
    #!${execline} -P
    ${pkgs.execline}/bin/if { ${pkgs.coreutils}/bin/stty rows 40 cols 120 }
    ${zellij} attach --create tickify
  '';
  layout = pkgs.writeText "n9-viewer-layout.kdl" ''
    layout {
        pane borderless=true command="${renderer}"
    }
  '';
  # Any pane this server could create runs the renderer, and no key reaches
  # a Zellij action. Watchers' input never reaches the session at all.
  config = pkgs.writeText "n9-viewer.kdl" ''
    default_shell "${renderer}"
    default_layout "${layout}"
    default_mode "locked"
    keybinds clear-defaults=true {
    }
    pane_frames false
    mouse_mode false
    web_sharing "on"
    session_serialization false
    show_release_notes false
    show_startup_tips false
  '';

  # Created only on the verified mount, with tmpfiles' safe path handling.
  state = pkgs.writeText "n9-viewer-tmpfiles.conf" ''
    d ${home} 0700 ${user} ${user} -
    d ${home}/.local 0700 ${user} ${user} -
    d ${home}/.local/share 0700 ${user} ${user} -
    d ${data} 0700 ${user} ${user} -
  '';
  # Zellij's own schema, plus triggers: this database never holds a token
  # that can type. Zellij's later ALTER TABLE expects the duplicate column.
  readOnly = pkgs.writeText "n9-viewer-tokens.sql" ''
    PRAGMA busy_timeout = 5000;
    BEGIN IMMEDIATE;
    CREATE TABLE IF NOT EXISTS tokens (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        token_hash TEXT UNIQUE NOT NULL,
        name TEXT UNIQUE NOT NULL,
        created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
        read_only BOOLEAN NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS session_tokens (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_token_hash TEXT UNIQUE NOT NULL,
        auth_token_hash TEXT NOT NULL,
        remember_me BOOLEAN NOT NULL DEFAULT 0,
        created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
        expires_at DATETIME NOT NULL,
        FOREIGN KEY (auth_token_hash) REFERENCES tokens(token_hash)
    );
    CREATE TRIGGER IF NOT EXISTS n9_viewer_insert BEFORE INSERT ON tokens
        WHEN NEW.read_only IS NOT 1
        BEGIN SELECT RAISE(ABORT, 'n9 viewer tokens are read-only'); END;
    CREATE TRIGGER IF NOT EXISTS n9_viewer_update BEFORE UPDATE OF read_only ON tokens
        WHEN NEW.read_only IS NOT 1
        BEGIN SELECT RAISE(ABORT, 'n9 viewer tokens are read-only'); END;
    DELETE FROM session_tokens WHERE auth_token_hash NOT IN
        (SELECT token_hash FROM tokens WHERE read_only IS 1);
    DELETE FROM tokens WHERE read_only IS NOT 1;
    COMMIT;
  '';

  environment = {
    HOME = home;
    XDG_DATA_HOME = "${home}/.local/share";
    ZELLIJ_SOCKET_DIR = sockets;
    ZELLIJ_CONFIG_FILE = "${config}";
    TERM = "xterm-256color";
    LANG = "C.UTF-8";
  };

  # Every viewer unit runs only after n9-volume verified and mounted /srv/n9,
  # and only once root opted in; only root can create the flag below the
  # root-owned /srv/n9. Nothing starts at build or activation otherwise.
  unit = description: deps: extra: settings: {
    inherit description;
    wantedBy = [ "n9-volume.service" ];
    bindsTo = [ "n9-volume.service" ] ++ deps;
    after = [ "n9-volume.service" "srv-n9.mount" ] ++ deps;
    partOf = [ "srv-n9.mount" ];
    unitConfig = {
      ConditionPathExists = "/srv/n9/console/enabled";
      AssertPathIsMountPoint = "/srv/n9";
    };
    environment = environment // extra;
    serviceConfig = {
      User = user;
      Group = user;
      UMask = "0077";
      PrivateNetwork = true;
      PrivateTmp = true;
      PrivateDevices = true; # keeps /dev/ptmx and /dev/pts
      ProtectSystem = "strict";
      ProtectHome = true;
      # Only the viewer's home is visible on the volume: no dev home,
      # /workspaces target, session file or console flag.
      TemporaryFileSystem = [ "/srv/n9:ro" ];
      BindPaths = [ home ];
      ReadWritePaths = [ home sockets ];
      InaccessiblePaths = [ "-/run/zellij-dev" "-/run/n9-volume" ];
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectProc = "invisible";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
    } // settings;
  };
in
{
  users.groups.${user}.gid = 1197;
  users.users.${user} = {
    isSystemUser = true;
    uid = 1197;
    group = user;
    inherit home;
    createHome = false;
  };
  systemd.tmpfiles.rules = [ "d ${sockets} 0700 ${user} ${user} -" ];

  # The private mount hides /srv/n9 even for a privileged ExecStartPre.
  # Create the real home before any viewer process binds it into its sandbox.
  systemd.services.n9-viewer-home = unit "Project viewer home on the workspace volume" [ ] { } {
    Type = "oneshot";
    RemainAfterExit = true;
    User = "root";
    Group = "root";
    TemporaryFileSystem = [ ];
    BindPaths = [ ];
    ReadWritePaths = [ "/srv/n9" ];
    CapabilityBoundingSet = [ "CAP_CHOWN" "CAP_DAC_OVERRIDE" "CAP_FOWNER" ];
    ExecStart = "${pkgs.systemd}/bin/systemd-tmpfiles --create ${state}";
    RestrictAddressFamilies = [ "AF_UNIX" ];
  };

  systemd.services.n9-viewer-state = unit "Project viewer read-only token store" [ "n9-viewer-home.service" ] { } {
    Type = "oneshot";
    RemainAfterExit = true;
    ExecStart = "${lib.getExe pkgs.sqlite} -bail ${data}/tokens.db \".read ${readOnly}\"";
    RestrictAddressFamilies = [ "AF_UNIX" ];
  };

  # The gateway joins this network namespace; 8082 exists only inside it.
  systemd.services.n9-viewer-web = unit "Project viewer for Zellij Web" [ "n9-viewer-state.service" ] { } {
    Type = "exec";
    WorkingDirectory = home;
    ExecStart = "${zellij} web --start --ip 127.0.0.1 --port 8082";
    Restart = "on-failure";
    RestartSec = "5s";
    RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
  };

  # Watchers render what the followed regular client sees, so one real client
  # stays attached. script gives it a real PTY as its controlling terminal,
  # runs the fixed client through execline instead of a shell, and records
  # nothing. Restarting this unit also restarts the session server.
  systemd.services.n9-viewer-tickify = unit "Project viewer tickify session" [ "n9-viewer-state.service" ] { SHELL = execline; } {
    Type = "exec";
    WorkingDirectory = home;
    ExecStart = "${pkgs.util-linux}/bin/script --quiet --return --command ${client} /dev/null";
    StandardInput = "null";
    StandardOutput = "null";
    Restart = "always";
    RestartSec = "5s";
    RestrictAddressFamilies = [ "AF_UNIX" ];
  };
}
