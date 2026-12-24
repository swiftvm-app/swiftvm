#!/bin/bash
# GitHub's runner runs this before anything of a job, and waits for it to end.
#
# It ends only once SwiftVM has said that the job may run. It must never fail: after a hook that failed,
# the runner still runs the steps of the job that always run. The runner has bash end a script at its
# first error, which the next line undoes.
set +e
trap '' HUP INT TERM
cd "$(dirname "$0")"

echo "SwiftVM checks whether this job may run here."
echo "$GITHUB_RUN_ID" > asked
answer=
while [ "$answer" != go ]; do
    # Waits for as long as nobody writes to it. The pause is for a file that isn't there.
    IFS= read -r answer < answered || sleep 5
done
exit 0
