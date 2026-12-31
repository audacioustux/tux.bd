        // approved-runner.nix puts this into the runner's own JobRunnerL0.cs.
        // The policy is n9's runner-check.sh, for the job described here.
        [Theory]
        [Trait("Level", "L0")]
        [Trait("Category", "Worker")]
        [InlineData("", true)]
        [InlineData("wrong repository", false)]
        [InlineData("wrong repository_id", false)]
        [InlineData("wrong event_name", false)]
        [InlineData("wrong ref", false)]
        [InlineData("wrong sha", false)]
        [InlineData("wrong workflow_ref", false)]
        [InlineData("wrong workflow_sha", false)]
        [InlineData("wrong job", false)]
        [InlineData("wrong run_id", false)]
        [InlineData("wrong run_attempt", false)]
        [InlineData("wrong check_run_id", false)]
        [InlineData("missing check_run_id", false)]
        [InlineData("missing sha", false)]
        [InlineData("no policy", false)]
        [InlineData("relative policy", false)]
        public async Task OnlyTheApprovedJobReachesItsActions(string change, bool approved)
        {
            var sha = new string('a', 40);
            var github = new Dictionary<string, string>
            {
                ["repository"] = "company/project",
                ["repository_id"] = "27",
                ["event_name"] = "workflow_dispatch",
                ["ref"] = "refs/heads/main",
                ["sha"] = sha,
                ["workflow_ref"] = "company/project/.github/workflows/runner-pilot.yml@refs/heads/main",
                ["workflow_sha"] = sha,
                ["job"] = "arm",
                ["run_id"] = "15",
                ["run_attempt"] = "1",
            };
            double? checkRun = 171;
            var policy = Environment.GetEnvironmentVariable("CI_JOB_POLICY_UNDER_TEST");
            Assert.False(string.IsNullOrEmpty(policy));
            var words = change.Split(' ');
            switch (change)
            {
                case "": break;
                case "no policy": policy = null; break;
                case "relative policy": policy = "true"; break;
                case "wrong check_run_id": checkRun = 172; break;
                case "missing check_run_id": checkRun = null; break;
                default:
                    Assert.True(github.Remove(words[1]));
                    if (words[0] == "wrong")
                    {
                        github[words[1]] = "wrong";
                    }
                    break;
            }

            var usual = Environment.GetEnvironmentVariable("CI_JOB_POLICY");
            try
            {
                Environment.SetEnvironmentVariable("CI_JOB_POLICY", policy);
                using (TestHostContext hc = CreateTestContext())
                {
                    var message = GetMessage();
                    var context = new Pipelines.ContextData.DictionaryContextData();
                    foreach (var pair in github)
                    {
                        context[pair.Key] = new Pipelines.ContextData.StringContextData(pair.Value);
                    }
                    message.ContextData["github"] = context;
                    if (checkRun.HasValue)
                    {
                        message.ContextData["job"] = new Pipelines.ContextData.DictionaryContextData
                        {
                            ["check_run_id"] = new Pipelines.ContextData.NumberContextData(checkRun.Value),
                        };
                    }

                    await _jobRunner.RunAsync(message, _tokenSource.Token);

                    // InitializeJob is what downloads a job's actions.
                    var reached = approved ? Times.Once() : Times.Never();
                    _jobExtension.Verify(x => x.InitializeJob(It.IsAny<IExecutionContext>(), It.IsAny<Pipelines.AgentJobRequestMessage>()), reached);
                    _stepRunner.Verify(x => x.RunAsync(It.IsAny<IExecutionContext>()), reached);
                    Assert.Equal(approved ? TaskResult.Succeeded : TaskResult.Failed, _jobEc.Result ?? TaskResult.Succeeded);
                }
            }
            finally
            {
                Environment.SetEnvironmentVariable("CI_JOB_POLICY", usual);
            }
        }

