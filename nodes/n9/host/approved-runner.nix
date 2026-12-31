# GitHub's JOB_STARTED hook runs after InitializeJob has prepared actions and
# registered post steps. Refuse mismatches before entering that code at all.
{ github-runner, coreutils, writeShellScript, writeText }:

let
  policy = writeShellScript "runner-check-under-test" ''
    set -- arm ${writeText "job" "company/project 27 15 ${builtins.concatStringsSep "" (builtins.genList (_: "a") 40)} 171\n"}
    ${builtins.readFile ./runner-check.sh}
  '';
in
github-runner.overrideAttrs (old: {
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
