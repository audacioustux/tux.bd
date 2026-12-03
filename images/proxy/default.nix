# The devbox's only way out: HTTP(S) to public addresses. See ../../roles/guest/README.md.
{ pkgs, runCommand, pkgsStatic }:

runCommand "proxy-image" { } ''
  mkdir -p $out/{etc,tmp,run,var/cache/squid,var/log/squid}
  cp ${pkgsStatic.busybox}/bin/busybox $out/busybox
  cp ${./squid.conf} $out/etc/squid.conf
  echo 'exec ${pkgs.squid}/bin/squid -N -f /etc/squid.conf' > $out/init
  echo 'root:x:0:0:root:/:/bin/false' > $out/etc/passwd
  echo 'squid:x:1000:1000:squid:/:/bin/false' >> $out/etc/passwd
  echo 'squid:x:1000:' > $out/etc/group
  echo 'hosts: files dns' > $out/etc/nsswitch.conf
''
