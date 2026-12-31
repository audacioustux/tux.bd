                    var policy = Environment.GetEnvironmentVariable("CI_JOB_POLICY");
                    if (string.IsNullOrEmpty(policy) || !Path.IsPathFullyQualified(policy))
                    {
                        throw new InvalidOperationException("Missing admission policy");
                    }
                    var approval = new System.Diagnostics.ProcessStartInfo(policy) { UseShellExecute = false };
                    approval.Environment.Clear();
                    approval.Environment["CI_CHECK_RUN_ID"] = jobContext.JobContext?.CheckRunId?.ToString(System.Globalization.CultureInfo.InvariantCulture);
                    foreach (var key in new[] { "repository", "repository_id", "event_name", "ref", "sha",
                        "workflow_ref", "workflow_sha", "job", "run_id", "run_attempt" })
                    {
                        approval.Environment["GITHUB_" + key.ToUpperInvariant()] = jobContext.GetGitHubContext(key);
                    }
                    using (var gate = System.Diagnostics.Process.Start(approval))
                    {
                        await gate.WaitForExitAsync(jobRequestCancellationToken);
                        if (gate.ExitCode != 0)
                        {
                            throw new InvalidOperationException("Not the approved GitHub job");
                        }
                    }
