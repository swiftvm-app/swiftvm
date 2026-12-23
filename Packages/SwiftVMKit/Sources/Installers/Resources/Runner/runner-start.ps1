# Runs GitHub's runner in a Windows copy, for one job. Its input is one line: what GitHub gave the runner to
# say who it is.
$ErrorActionPreference = 'Stop'

# The runner takes it from here, keeps it out of its log and clears it.
$env:ACTIONS_RUNNER_INPUT_JITCONFIG = [Console]::In.ReadLine()
# Runs before anything of the job does.
$env:ACTIONS_RUNNER_HOOK_JOB_STARTED = Join-Path $PSScriptRoot 'runner-job-started.ps1'
# Windows runs no scripts unless it is told to. The hook is one, and so are a job's PowerShell steps, which
# GitHub's own machines run. Every PowerShell that is started from here reads this.
$env:PSExecutionPolicyPreference = 'Bypass'
& (Join-Path $PSScriptRoot 'runner\run.cmd')
exit $LASTEXITCODE
