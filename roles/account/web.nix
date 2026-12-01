# An account's web proxy: `<name>-<port>.<domain>` -> 127.0.0.1:<port>, for ports
# 3000-9999 minus `denyPorts`. Everything else is 404.
#
# It listens on the loopback only, and the Cloudflare connector passes it only
# requests that carry a valid Access login (../../docs/fabric.md). The Host
# header becomes localhost: development servers refuse names they do not know.
{ config, lib, ... }:

let
  boxes = lib.filter (box: box.web.enable) (lib.attrValues config.tux.accounts);
  site = box: let
    inherit (box) web;
    name = ports: ''^${web.name}-${ports}\.${lib.escapeRegex web.domain}(:[0-9]+)?$'';
    id = "p${toString web.port}";
  in ''
    http://:${toString web.port} {
      bind 127.0.0.1
      @denied header_regexp Host `${name "(${lib.concatMapStringsSep "|" toString (web.denyPorts ++ [ web.port ])})"}`
      @dev header_regexp ${id} Host `${name "([3-9][0-9]{3})"}`
      handle @denied {
        respond 404
      }
      handle @dev {
        reverse_proxy 127.0.0.1:{re.${id}.1} {
          header_up Host localhost:{re.${id}.1}
          header_up X-Forwarded-Proto https
        }
      }
      handle {
        respond 404
      }
    }
  '';
in
{
  config = lib.mkIf (boxes != [ ]) {
    services.caddy = {
      enable = true;
      globalConfig = ''
        admin off
        auto_https off
        persist_config off
      '';
      extraConfig = lib.concatMapStrings site boxes;
    };
  };
}
