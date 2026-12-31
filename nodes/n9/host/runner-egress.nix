{ config, lib, pkgs, ... }:

# The CI runner's only way out: HTTPS CONNECT to GitHub, over a Unix socket.
# The runner itself has no network. Its unit needs exactly:
#   requires = after = [ "ci-egress.socket" ];
#   serviceConfig.SupplementaryGroups = [ "ci-egress-clients" ];
# The first connection starts the broker; both stop when the runner does.
let
  name = "ci-egress";
  socket = "/run/${name}/proxy.sock";
  # Amazon's resolver has this address in every VPC.
  resolver = "169.254.169.253";
  uid = toString config.users.users.${name}.uid;

  # https://docs.github.com/en/actions/reference/runners/self-hosted-runners
  # Essential operations and downloading actions. No package registries,
  # release assets, LFS or runner updates.
  github = [ "github.com" "api.github.com" "codeload.github.com" ];
  # Job logs and summaries go to these storage accounts of GitHub's. The names
  # are domains.actions in https://api.github.com/meta, read on 2026-12-31;
  # *.blob.core.windows.net would admit every Azure customer.
  results = map (n: "productionresultssa${toString n}.blob.core.windows.net")
    (lib.range 0 19 ++ lib.range 30 49 ++ lib.range 100 199);
  destinations = kind: lib.concatMapStrings (host: "${host} ${kind};\n");

  conf = pkgs.writeText "${name}.conf" ''
    daemon off;
    worker_processes 1;
    pid /tmp/nginx.pid;
    # Anything below emerg can quote the client's request.
    error_log stderr emerg;
    events { worker_connections 256; }
    http {
        # One line per request: what kind of destination, never which one.
        log_format outcome "$destination status=$status up=$upstream_bytes_sent down=$bytes_sent seconds=$request_time";
        access_log syslog:server=unix:/run/systemd/journal/dev-log,nohostname,tag=ci_egress outcome;
        server_tokens off;
        map_hash_bucket_size 128;
        map $host $destination {
            default denied;
            ${destinations "github" github}
            "~^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.actions\.githubusercontent\.com$" github;
            ${destinations "results" results}
        }
        map "$request_method:$request_port:$http_proxy_authorization" $https_connect {
            default 0;
            "CONNECT:443:" 1;
        }
        limit_conn_zone $server_name zone=tunnels:32k;
        server {
            listen unix:${socket};
            server_name ${name};
            if ($https_connect = 0) { return 403; }
            if ($destination = denied) { return 403; }
            limit_conn tunnels 64;

            # Every failure answers within seconds, so an upload cannot hang.
            client_header_timeout 5s;
            keepalive_timeout 0;
            resolver ${resolver} ipv6=off;
            resolver_timeout 5s;
            tunnel_connect_timeout 5s;
            tunnel_next_upstream_timeout 10s;
            # Longer than the runner's own 100-second limit on a request.
            tunnel_read_timeout 2m;
            tunnel_buffer_size 16k;
            tunnel_pass;
        }
    }
  '';
in
{
  users.groups.ci-egress-clients = { };
  users.groups.${name}.gid = 1198;
  users.users.${name} = {
    isSystemUser = true;
    uid = 1198;
    group = name;
  };

  # nginx picks an address; the kernel decides whether the broker may use it,
  # so a name that resolves to a private address, now or later, is refused.
  # Match the user first: packets without a socket have none, and must pass.
  networking.nftables.tables.${name} = {
    family = "inet";
    content = ''
      chain output {
        type filter hook output priority filter; policy accept;
        meta skuid ${uid} goto broker
      }
      chain broker {
        ip daddr ${resolver} meta l4proto { tcp, udp } th dport 53 accept
        ip daddr {
          0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
          172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15,
          224.0.0.0/3
        } reject
        fib daddr type != unicast reject
        meta nfproto ipv4 tcp dport 443 accept
        reject
      }
    '';
  };

  systemd.sockets.${name} = {
    description = "CI runner's way out to GitHub";
    # Without the address rules there is no socket, and so no job. The unit
    # stays active when a reload fails, so look at the rules themselves.
    bindsTo = [ "nftables.service" ];
    after = [ "nftables.service" ];
    unitConfig.StopWhenUnneeded = true;
    listenStreams = [ socket ];
    socketConfig = {
      ExecStartPre = "${lib.getExe pkgs.nftables} list chain inet ${name} broker";
      StandardOutput = "null";
      SocketGroup = "ci-egress-clients";
      SocketMode = "0660";
      Backlog = 64;
      RemoveOnStop = true;
    };
  };

  systemd.services.${name} = {
    description = "HTTPS broker from the CI runner to GitHub";
    restartIfChanged = false; # a deploy must not cut a job; the next one gets it
    # Requires= would keep the socket needed, and neither would ever stop.
    partOf = [ "${name}.socket" ];
    unitConfig.RefuseManualStart = true;
    environment.NGINX = "3:"; # nginx's own name for sockets it inherits
    serviceConfig = {
      Type = "exec";
      ExecStart = "${lib.getExe pkgs.nginxMainline} -e stderr -p /tmp/ -c ${conf}"; # CONNECT needs 1.31
      User = name;
      Group = name;
      NonBlocking = true;
      RuntimeMaxSec = "20min"; # a job ends after 15
      TimeoutStopSec = "5s";
      # The same four CPUs as the runner; the others belong to timed checks.
      AllowedCPUs = "0-3";
      CPUQuota = "100%";
      Slice = "ci.slice";
      # A line for each request, and a job can send them without end. journald
      # allows several times the burst while its disk has room.
      LogRateLimitIntervalSec = "20min";
      LogRateLimitBurst = 500;
      MemoryMax = "128M";
      MemorySwapMax = 0;
      TasksMax = 8;
      LimitNOFILE = 512;
      UMask = "0077";
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      InaccessiblePaths = [ "-/srv/n9" ];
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
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" ];
    };
  };
}
