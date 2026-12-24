#!/bin/sh
# Prepares a Linux or macOS copy for GitHub's runner, which runs as the account that this folder belongs to.
# SwiftVM runs this as root.
set -eu
cd "$(dirname "$0")"

# Jobs use sudo without a password, as they do on GitHub's own machines. The account goes by its number,
# since its name could have characters that mean something else in this file.
account=$(ls -nd . | awk '{ print $3 }')
rule=/etc/sudoers.d/swiftvm-runner
mkdir -p /etc/sudoers.d
printf '#%s ALL=(ALL) NOPASSWD: ALL\n' "$account" > "$rule"
chmod 440 "$rule"
visudo -cqf "$rule" || { rm -f "$rule"; echo "sudo doesn't take the rule for the runner" >&2; exit 1; }

if [ "$(uname -s)" = Linux ]; then
    # A job in a container knows its folder as /__w. When it has Docker mount that folder into another
    # container, Docker looks for the path out here.
    ln -sfn "$PWD/runner/_work" /__w
    # The runner doesn't start without ICU, which small systems leave out. This is GitHub's own script.
    if ! ldconfig -p | grep -q libicuuc; then
        runner/bin/installdependencies.sh >&2
    fi
fi
