#!/bin/bash
# Runs GitHub's runner in a Linux or macOS copy, for one job. Its input is one line: what GitHub gave the
# runner to say who it is.
set -eu
cd "$(dirname "$0")"

IFS= read -r configuration
# The runner takes it from here, keeps it out of its log and clears it.
export ACTIONS_RUNNER_INPUT_JITCONFIG="$configuration"
# Runs before anything of the job does.
export ACTIONS_RUNNER_HOOK_JOB_STARTED="$PWD/runner-job-started.sh"
exec runner/run.sh
