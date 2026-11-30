{ config, lib, pkgs, ... }:

let
  cfg = config.tux.cloudflared;

  # A local config, so the connector serves the right routes between process
  # start and the first remote push. The dashboard stays authoritative — a
  # remotely managed tunnel's remote config replaces this file's ingress
  # (and an empty remote ingress is replaced with defaults that 503
  # everything) — but without this file a restart is a 503 window.
  # See the file for the reasoning; keep it in sync with the dashboard.
  inherit (cfg) configFile;

  # One connector. The token reaches it through LoadCredential, so the file
  # stays root-only and the service runs as a throwaway user.
  connector = { description, tokenFile, configFile, metricsPort }: {
    inherit description;
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # Don't crash-loop before the token has been provisioned.
    unitConfig.ConditionPathExists = tokenFile;
    serviceConfig = {
      Type = "simple";
      DynamicUser = true;
      LoadCredential = "tunnel-token:${tokenFile}";
      # --config is a global flag and must precede the `tunnel` subcommand.
      ExecStart = "${lib.getExe pkgs.cloudflared} --no-autoupdate --config ${configFile} --metrics 127.0.0.1:${toString metricsPort} tunnel run --token-file %d/tunnel-token";
      Restart = "on-failure";
      RestartSec = 5;
      # Hardening
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      LockPersonality = true;
    };
  };

  # The local mirror of an extra tunnel's routes (JSON is YAML to cloudflared).
  # The first match wins, so wildcards come last.
  ingressFile = name: ingress:
    let
      rule = hostname: route: { inherit hostname; } // (if builtins.isString route then { service = route; } else route);
      sorted = lib.partition (lib.hasPrefix "*") (lib.attrNames ingress);
    in pkgs.writeText "cloudflared-${name}.yml" (builtins.toJSON {
      ingress = map (h: rule h ingress.${h}) (sorted.wrong ++ sorted.right) ++ [ { service = "http_status:404"; } ];
    });
in
{
  options.tux.cloudflared = {
    enable = lib.mkEnableOption "Cloudflare Tunnel connector (token-managed)";

    tokenFile = lib.mkOption {
      type = lib.types.path;
      default = "/persist/cloudflared/token";
      description = ''
        Root-readable file containing the Cloudflare Tunnel token.
        The tunnel and its public hostnames (ingress) are managed in the
        Cloudflare Zero Trust dashboard.
      '';
    };
    configFile = lib.mkOption {
      type = lib.types.path;
      description = "The main tunnel's local route mirror, a node's own file.";
    };

    extraTunnels = lib.mkOption {
      default = { };
      description = ''
        Further tunnels whose connector runs here, by name: one tunnel per ssh
        endpoint (../docs/fabric.md). Each starts once its token file exists.
      '';
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options = {
          tokenFile = lib.mkOption {
            type = lib.types.str;
            default = "/persist/cloudflared/${name}.token";
            description = "Root-only file with this tunnel's token.";
          };
          metricsPort = lib.mkOption {
            type = lib.types.port;
            description = "Localhost metrics port; 20241 is the main tunnel's.";
          };
          ingress = lib.mkOption {
            type = lib.types.attrsOf (lib.types.either lib.types.str lib.types.attrs);
            description = ''
              Hostname to service, or to a whole ingress rule (service and
              originRequest), mirroring the dashboard (which is authoritative).
            '';
          };
        };
      }));
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d /persist/cloudflared 0700 root root -"
    ];

    systemd.services = {
      cloudflared = connector {
        description = "Cloudflare Tunnel connector";
        inherit (cfg) tokenFile;
        inherit configFile;
        metricsPort = 20241;
      };
    } // lib.mapAttrs' (name: t: lib.nameValuePair "cloudflared-${name}" (connector {
      description = "Cloudflare Tunnel connector (${name})";
      inherit (t) tokenFile metricsPort;
      configFile = ingressFile name t.ingress;
    })) cfg.extraTunnels;
  };
}
