# GitHub's JOB_STARTED hook runs after InitializeJob has prepared actions and
# registered post steps. Refuse mismatches before entering that code at all.
{ github-runner, lib, coreutils, writeShellScript, writeText }:

let
  # GitHub refuses a version 63 days after the next one, and nixpkgs can be
  # later than that. issue.py reads the same file and warns in time. To update,
  # change both lines of it and write the list of packages anew (README.md).
  pinned = lib.importJSON ./runner-version.json;
  current = github-runner.override (old: {
    buildDotnetModule = package: old.buildDotnetModule (final:
      let theirs = package final; in theirs // {
        inherit (pinned) version;
        src = theirs.src.override { inherit (pinned) hash; };
        nugetDeps = ./runner-deps.json;
      });
  });
  policy = writeShellScript "runner-check-under-test" ''
    set -- arm ${writeText "job" "company/project 27 15 ${builtins.concatStringsSep "" (builtins.genList (_: "a") 40)} 171\n"}
    ${builtins.readFile ./runner-check.sh}
  '';
in
current.overrideAttrs (old: {
  # Of the self-updater, which never runs here. They need a /bin/bash, and
  # Nix's sandbox has none.
  dotnetTestFilters = (old.dotnetTestFilters or [ ]) ++ [ "FullyQualifiedName!~UpdateScriptL0" ];
  postPatch = old.postPatch + ''
    substituteInPlace src/Runner.Worker/JobRunner.cs \
      --replace-fail 'jobSteps = await jobExtension.InitializeJob(jobContext, message);' \
      "$(cat ${./runner-admit.cs})
                    jobSteps = await jobExtension.InitializeJob(jobContext, message);"
    substituteInPlace src/Test/L0/Worker/JobRunnerL0.cs \
      --replace-fail '        private Pipelines.AgentJobRequestMessage GetMessage(' \
      "$(cat ${./runner-admit-test.cs})

            private Pipelines.AgentJobRequestMessage GetMessage("
  '';
  # The upstream job fixtures aren't GitHub dispatches. Only the test process
  # can use this policy; the installed worker has no allow-by-default path.
  preCheck = old.preCheck + ''
    export CI_JOB_POLICY=${coreutils}/bin/true CI_JOB_POLICY_UNDER_TEST=${policy}
  '';
})
