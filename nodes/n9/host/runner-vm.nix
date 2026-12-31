# A throwaway VM that puts jobs through n9's own runner units, receiver and
# operator scripts, over SSH. Only GitHub, AWS, the workspace disk and
# Runner.Listener are stand-ins. test_runner_service.py has the cases.
#   task n9:check-service
{ tree ? ../../.. }: # or another checkout, to see how that one does

let
  inherit (builtins.getFlake "path:${toString tree}/nodes/n9") inputs;
  inherit (inputs.nixpkgs) lib;
  pkgs = inputs.nixpkgs.legacyPackages.${builtins.currentSystem}.extend (_: prev: {
    # What approved-runner.nix needs of the real package, which takes long to build.
    github-runner = prev.stdenv.mkDerivation {
      name = "stand-in-runner";
      src = prev.writeTextDir "src/Runner.Worker/JobRunner.cs"
        "jobSteps = await jobExtension.InitializeJob(jobContext, message);";
      postPatch = "";
      preCheck = "";
      installPhase = "install -D ${lib.getExe listener} $out/bin/Runner.Listener";
    };
  });
  keys = import "${inputs.nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
  test = ./test_runner_service.py;

  # Behaves as its registration says. The only trace it can leave outside the
  # sandbox is the broker's log: one line for each request it gets answered.
  listener = pkgs.writeShellApplication {
    name = "Runner.Listener";
    runtimeInputs = with pkgs; [ coreutils util-linux ];
    text = ''
      [[ $* == run ]]
      request() {
        local status
        exec 5<>/dev/tcp/127.0.0.1/3128
        printf 'GET / HTTP/1.1\r\nHost: listener.invalid\r\n\r\n' >&5
        IFS= read -r -t 5 -u 5 status
        exec 5>&-
        [[ $status == *' 403 '* ]]
      }
      read -r behaviour repo id run sha check < <(base64 -d <<< "$ACTIONS_RUNNER_INPUT_JITCONFIG")
      unset ACTIONS_RUNNER_INPUT_JITCONFIG
      stop=
      case $behaviour in
        hold) trap 'stop=1' INT ;;
        stuck) trap "" INT TERM ;;
      esac
      request # opens the session
      env -i GITHUB_REPOSITORY="$repo" GITHUB_REPOSITORY_ID="$id" GITHUB_RUN_ID="$run" \
        GITHUB_SHA="$sha" GITHUB_WORKFLOW_SHA="$sha" CI_CHECK_RUN_ID="$check" \
        GITHUB_REF=refs/heads/main GITHUB_EVENT_NAME=workflow_dispatch GITHUB_JOB=arm \
        GITHUB_RUN_ATTEMPT=1 GITHUB_WORKFLOW_REF="$repo/.github/workflows/runner-pilot.yml@refs/heads/main" \
        "$CI_JOB_POLICY"
      if dmesg &> /dev/null; then exit 3; fi
      setsid sleep infinity & # what a careless job leaves behind
      case $behaviour in
        hold) while [[ -z $stop ]]; do sleep 0.1; done ;;
        stuck) while :; do sleep 1; done ;;
      esac
      sleep 2 # the worker winds down
      request # reports the outcome
      request # deletes the session
    '';
  };

  gh = pkgs.writeShellScriptBin "gh" ''exec python3 -B ${test} gh "$@"'';
  tofu = pkgs.writeShellScriptBin "tofu" ''
    [[ $1 != output ]] || echo '{"endpoint":"eice-0123456789abcdef0","volume":"vol-0123456789abcdef0","group":"n9"}'
  '';
  aws = pkgs.writeShellScriptBin "aws" ''
    case "$1 $2" in
      'sts get-caller-identity') echo 123456789012 ;;
      'autoscaling describe-auto-scaling-groups')
        echo '{"AutoScalingGroups":[{"Instances":[{"LifecycleState":"InService","InstanceId":"i-0123456789abcdef0"}]}]}' ;;
      'ec2 get-console-output') echo "N9HOST $(< /etc/ssh/ssh_host_ed25519_key.pub)" ;;
      'ec2-instance-connect open-tunnel') exec ${lib.getExe pkgs.socat} - TCP:127.0.0.1:22 ;;
      *) exit 2 ;;
    esac
  '';
  operator = lib.fileset.toSource {
    root = tree;
    fileset = lib.fileset.unions (map (file: tree + "/${file}") [
      "nodes/n9/n9.sh"
      "nodes/n9/access.sh"
      "roles/ci-runner/issue.py"
    ]);
  };
in
pkgs.testers.runNixOSTest {
  name = "n9-runner-service";
  globalTimeout = 600;
  nodes.machine = {
    imports = [ (tree + "/nodes/n9/host/runner.nix") ];
    virtualisation = {
      cores = 4; # the units ask for the first four
      memorySize = 1024;
      diskImage = null;
      vlans = [ ];
      # The receiver wants 25 GiB free on both. A tmpfs only promises them.
      fileSystems."/".options = lib.mkForce [ "mode=755" "size=40G" ];
      fileSystems."/srv/n9" = { device = "tmpfs"; fsType = "tmpfs"; options = [ "size=40G" ]; };
    };
    networking.nftables.enable = true;
    boot.kernel.sysctl."kernel.dmesg_restrict" = 0; # so that only the unit can refuse it
    systemd.services.n9-volume = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/true"; };
    };
    services.openssh = {
      enable = true;
      hostKeys = [ { type = "ed25519"; path = "/etc/ssh/ssh_host_ed25519_key"; } ];
    };
    users.users.root.openssh.authorizedKeys.keys = [ keys.snakeOilEd25519PublicKey ];
    # Memory the VM does not have, seen by SSH sessions and so the receiver. A
    # mount over the units' own /proc would break what is being tested.
    systemd.services.sshd.serviceConfig.BindReadOnlyPaths =
      "${pkgs.writeText "meminfo" "MemAvailable: 33554432 kB\n"}:/proc/meminfo";
    environment.systemPackages = [ pkgs.python3 pkgs.jq gh tofu aws ];
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "install -Dm600 ${keys.snakeOilEd25519PrivateKey} /root/.config/tux.bd/n9/admin",
        "echo 123456789012 > /root/.config/tux.bd/n9/account",
    )
    print(machine.succeed("OPERATOR=${operator} python3 -B ${test} -v 2>&1"))
  '';
}
