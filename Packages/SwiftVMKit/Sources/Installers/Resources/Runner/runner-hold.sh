#!/bin/bash
# Holds the job that GitHub's runner is given in a Linux or macOS copy, until SwiftVM says that it may run.
#
# It says "ready", waits for the hook in runner-job-started.sh to say which run the job belongs to, and
# passes that on. Its input is the answer. Without one it says nothing to the hook, which then waits until
# SwiftVM cuts the power.
set -eu
cd "$(dirname "$0")"

mkfifo -m 600 asked answered
echo ready
IFS= read -r run < asked
echo "run $run"
IFS= read -r answer
if [ "$answer" = go ]; then
    echo go > answered
fi
