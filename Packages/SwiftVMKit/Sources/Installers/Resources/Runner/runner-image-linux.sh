#!/bin/sh
# Sets up a new Ubuntu machine with Docker as the image that GitHub jobs run in copies of. SwiftVM runs
# this as root.
#
# Usage: runner-image-linux.sh <account that the jobs run as>
set -eu

log=/var/log/swiftvm-runner-image.log
exec 3>&2 > "$log" 2>&1
# SwiftVM shows the end of it when something goes wrong.
trap 'status=$?; [ "$status" -eq 0 ] || tail -n 3 "$log" >&3' EXIT

export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
# Nothing may take the package manager from a job, or change the image under it.
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service
printf 'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";\n' > /etc/apt/apt.conf.d/20auto-upgrades
snap refresh --hold
# One that is reading the package lists would make the update below fail at once.
systemctl stop apt-daily.service

# An upgrade that had already begun is waited for.
apt="apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
$apt update
$apt full-upgrade
# GitHub's runner doesn't start without ICU.
$apt install build-essential git curl jq zip unzip python3 libicu74
apt-get clean

# Nobody signs in with a password. sudo doesn't ask this account for one.
usermod --lock "$1"
