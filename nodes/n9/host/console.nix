{ lib, pkgs, ... }:

let
  consoles = {
    owner = {
      host = "n9.audacioustux.com";
      origin = "n9-web.service";
      sessions = "n9|tickify|anydrop|cortex|thegrid";
      sessionGuard = "";
    };
    viewer = {
      host = "tickify-n9.audacioustux.com";
      origin = "n9-viewer-web.service";
      sessions = "tickify";
      sessionGuard = ''if ($uri_args_blocked) { return 403; }'';
    };
  };
  root = "/srv/n9/console";
  volume = "n9-volume.service";
  common = {
    wantedBy = [ volume ];
    bindsTo = [ volume ];
    after = [ volume "srv-n9.mount" ];
    partOf = [ "srv-n9.mount" ];
    unitConfig = {
      AssertPathIsMountPoint = "/srv/n9";
      ConditionPathExists = "${root}/enabled";
    };
  };
  sandbox = {
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateDevices = true;
    PrivateTmp = true;
    InaccessiblePaths = [ "/srv/n9" "-/run/zellij-dev" ];
    RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
    UMask = "0007";
    Restart = "on-failure";
    RestartSec = 5;
  };
  gateway = role: spec:
    let
      name = "n9-${role}-gateway";
      runtime = "/run/${name}";
      conf = pkgs.replaceVars ../console/gateway.conf {
        inherit runtime;
        inherit (spec) host sessions sessionGuard;
      };
    in lib.nameValuePair name (common // {
      wantedBy = [ spec.origin ];
      bindsTo = common.bindsTo ++ [ spec.origin ];
      after = common.after ++ [ spec.origin ];
      partOf = common.partOf ++ [ spec.origin ];
      unitConfig = common.unitConfig // lib.optionalAttrs (role == "viewer") {
        JoinsNamespaceOf = spec.origin;
      };
      serviceConfig = sandbox // {
        User = name;
        Group = name;
        RuntimeDirectory = name;
        RuntimeDirectoryMode = "0750";
        PrivateNetwork = role == "viewer";
        ExecStart = "${lib.getExe pkgs.nginx} -e stderr -p ${runtime}/ -c ${conf}";
      };
    });
in
{
  users.groups = lib.mapAttrs' (role: _: lib.nameValuePair "n9-${role}-gateway" {}) consoles;
  users.users = lib.mapAttrs' (role: _: let name = "n9-${role}-gateway"; in
    lib.nameValuePair name { isSystemUser = true; group = name; }) consoles;
  systemd.services = lib.mapAttrs' gateway consoles // {
    n9-tunnel = common // {
      unitConfig = common.unitConfig // {
        ConditionPathExists = [ "${root}/enabled" "${root}/tunnel-token" ];
      };
      serviceConfig = sandbox // {
        DynamicUser = true;
        SupplementaryGroups = map (role: "n9-${role}-gateway") (builtins.attrNames consoles);
        LoadCredential = "tunnel-token:${root}/tunnel-token";
        ExecStart = "${lib.getExe pkgs.cloudflared} --no-autoupdate --metrics 127.0.0.1:20241 tunnel run --token-file %d/tunnel-token";
      };
    };
    n9-status = common // {
      wantedBy = [];
      path = [ pkgs.systemd ];
      script = builtins.readFile ./status.sh;
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "n9-status";
        RuntimeDirectoryPreserve = "yes";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateNetwork = true;
        NoNewPrivileges = true;
      };
    };
  };
  systemd.timers.n9-status = common // {
    timerConfig = { OnActiveSec = "1s"; OnUnitActiveSec = "30s"; AccuracySec = "2s"; };
  };
}
