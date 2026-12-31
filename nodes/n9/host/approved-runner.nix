# GitHub's JOB_STARTED hook runs after InitializeJob has prepared actions and
# registered post steps. Refuse mismatches before entering that code at all.
{ github-runner, coreutils }:

github-runner.overrideAttrs (old: {
  postPatch = old.postPatch + ''
    substituteInPlace src/Runner.Worker/JobRunner.cs \
      --replace-fail 'jobSteps = await jobExtension.InitializeJob(jobContext, message);' \
      "$(cat ${./runner-admit.cs})
                    jobSteps = await jobExtension.InitializeJob(jobContext, message);"
  '';
  # The upstream job fixtures aren't GitHub dispatches. Only the test process
  # can use this policy; the installed worker has no allow-by-default path.
  preCheck = old.preCheck + ''
    export CI_JOB_POLICY=${coreutils}/bin/true
  '';
})
