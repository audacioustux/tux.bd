# The devbox's web proxy: `<name>-<port>.<domain>` -> 127.0.0.1:<port>, for ports
# 3000-9999 minus `denyPorts`. Everything else is 404.
#
# Only the host reaches it (a forwarded port on the host's loopback), and the
# host's Cloudflare connector passes it only requests that carry a valid Access
# login (../../docs/fabric.md). The Host header becomes localhost, because
# development servers refuse names they do not know.
{ config, lib, ... }:

let
  cfg = config.tux.devbox.web;
  name = ports: ''^${cfg.name}-${ports}\.${lib.escapeRegex cfg.domain}(:[0-9]+)?$'';
in
{
  options.tux.devbox.web = with lib.types; {
    enable = lib.mkOption { type = bool; };
    port = lib.mkOption { type = port; };
    name = lib.mkOption { type = str; };
    domain = lib.mkOption { type = str; };
    denyPorts = lib.mkOption { type = listOf port; };
  };

  config = lib.mkIf cfg.enable {
    networking.firewall.allowedTCPPorts = [ 8088 ];
    services.caddy = {
      enable = true;
      globalConfig = ''
        admin off
        auto_https off
        persist_config off
      '';
      extraConfig = ''
        http://:8088 {
          @denied header_regexp Host `${name "(${lib.concatMapStringsSep "|" toString (cfg.denyPorts ++ [ 8088 ])})"}`
          @dev header_regexp dev Host `${name "([3-9][0-9]{3})"}`
          handle @denied {
            respond 404
          }
          handle @dev {
            reverse_proxy 127.0.0.1:{re.dev.1} {
              header_up Host localhost:{re.dev.1}
              header_up X-Forwarded-Proto https
            }
          }
          handle {
            respond 404
          }
        }
      '';
    };
  };
}
