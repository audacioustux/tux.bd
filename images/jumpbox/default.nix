# The owner's way to the other machines: an ssh client and cloudflared, nothing
# else. See ./README.md.
{ pkgs, runCommand, buildEnv, pkgsStatic, writeShellScriptBin }:

let
  # Whether a machine answers ssh here, so that its direct address is used.
  at-home = writeShellScriptBin "at-home" ''
    exec timeout 1 ${pkgs.bash}/bin/bash -c 'exec 3<>"/dev/tcp/$1/22"' _ "$1" 2>/dev/null
  '';
  keygen = writeShellScriptBin "keygen" (builtins.readFile ./keygen.sh);
  env = buildEnv {
    name = "jumpbox-env";
    paths = with pkgs; [ bashInteractive cacert cloudflared coreutils openssh at-home keygen ];
    pathsToLink = [ "/bin" ];
    ignoreCollisions = true;
  };
in
runCommand "jumpbox-image" { } ''
  mkdir -p $out/{etc/ssh,etc/ssl/certs,tmp,run,home/jump}
  cp ${pkgsStatic.busybox}/bin/busybox $out/busybox
  ln -s ${env}/bin $out/bin
  ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
  cp ${./ssh_config} $out/etc/ssh/ssh_config
  cp ${./ssh_known_hosts} $out/etc/ssh/ssh_known_hosts
  cp ${./init.sh} $out/init
  echo 'root:x:0:0:root:/:/bin/false' > $out/etc/passwd
  echo 'jump:x:1000:1000:the owner:/home/jump:/bin/bash' >> $out/etc/passwd
  echo 'jump:x:1000:' > $out/etc/group
  echo 'hosts: files dns' > $out/etc/nsswitch.conf
''
