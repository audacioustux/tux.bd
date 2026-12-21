# Cloudflare Tunnel connects outbound, so none of these ports needs WAN access.
# Limit the services and devcontainer ranges to the LAN on the Wi-Fi interface.
lib:
let
  tcp = [ 22 1080 3900 3901 ];
  udp = [ 1080 ];
  ranges = [ { from = 8000; to = 8007; } { from = 4433; to = 4440; } ];
  devPorts = lib.concatMapStringsSep "," (r: "${toString r.from}:${toString r.to}") ranges;

  rules = action: suffix:
    let refuse = protocol: ports:
      "iptables ${action} -p ${protocol} -m multiport --dports ${ports} ! -s 192.168.31.0/24 -i wlo1 -j nixos-fw-refuse${suffix}";
    in lib.concatLines [
      (refuse "tcp" (lib.concatMapStringsSep "," toString tcp))
      (refuse "udp" (lib.concatMapStringsSep "," toString udp))
      (refuse "tcp" devPorts)
      (refuse "udp" devPorts)
    ];
in {
  enable = true;
  allowedTCPPorts = tcp;
  allowedUDPPorts = udp;
  allowedTCPPortRanges = ranges;
  allowedUDPPortRanges = ranges;
  extraCommands = rules "-I nixos-fw 1" "";
  extraStopCommands = rules "-D nixos-fw" " 2>/dev/null || true";
}
