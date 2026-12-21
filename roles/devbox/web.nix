# Only the host reaches this listener, through a port on the host's loopback.
{ config, lib, ... }:

let
  web = config.tux.devbox.web;
  guestPort = 8088; # web.port is the forwarded port on the host
in {
  options.tux.devbox.web = with lib.types; {
    enable = lib.mkOption { type = bool; };
    port = lib.mkOption { type = port; };
    name = lib.mkOption { type = str; };
    domain = lib.mkOption { type = str; };
    denyPorts = lib.mkOption { type = listOf port; };
  };

  config = lib.mkIf web.enable {
    networking.firewall.allowedTCPPorts = [ guestPort ];
    services.caddy = import ../dev-web lib [ {
      inherit web;
      port = guestPort;
      id = "dev";
      loopback = false;
    } ];
  };
}
