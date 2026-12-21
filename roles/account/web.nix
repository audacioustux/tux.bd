# The host's Cloudflare connector reaches each account on its own loopback port.
{ config, lib, ... }:

let
  boxes = lib.filter (box: box.web.enable) (lib.attrValues config.tux.accounts);
  site = { web, ... }: {
    inherit web;
    inherit (web) port;
    id = "p${toString web.port}";
    loopback = true;
  };
in {
  config = lib.mkIf (boxes != [ ]) {
    services.caddy = import ../dev-web lib (map site boxes);
  };
}
