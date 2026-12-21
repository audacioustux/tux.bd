# The connector checks Cloudflare Access. Match only <name>-<port>.<domain>,
# never the proxy's own port. Development servers expect a localhost Host.
lib: sites:
let
  template = builtins.readFile ./site.caddy;
  site = { web, port, id, loopback }:
    let
      host = ports: ''^${web.name}-(${ports})\.${lib.escapeRegex web.domain}(:[0-9]+)?$'';
      denied = lib.concatMapStringsSep "|" toString (web.denyPorts ++ [ port ]);
      bind = lib.optionalString loopback "  bind 127.0.0.1\n";
    in builtins.replaceStrings
      [ "@port@"        "@bind@\n" "@id@" "@deniedHost@" "@devHost@" ]
      [ (toString port) bind       id     (host denied)  (host "[3-9][0-9]{3}") ]
      template;
in {
  enable = true;
  globalConfig = ''
    admin off
    auto_https off
    persist_config off
  '';
  extraConfig = lib.concatMapStrings site sites;
}
