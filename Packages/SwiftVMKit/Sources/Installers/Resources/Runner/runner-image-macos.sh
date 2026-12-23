#!/bin/bash
# Sets up a new macOS machine as the image that GitHub jobs run in copies of. SwiftVM runs this as root,
# with Homebrew's package next to it. Xcode is in the Applications folder already if there is to be one.
#
# Usage: runner-image-macos.sh <account that the jobs run as>
set -eu
cd "$(dirname "$0")"
account=$1

log=/var/log/swiftvm-runner-image.log
exec 3>&2 > "$log" 2>&1
# SwiftVM shows the end of it when something goes wrong.
trap 'status=$?; [ "$status" -eq 0 ] || tail -n 3 "$log" >&3' EXIT

# Nothing may put the machine to sleep under a job, or change the image.
pmset -a sleep 0 displaysleep 0 disksleep 0
for setting in AutomaticCheckEnabled AutomaticDownload AutomaticallyInstallMacOSUpdates ConfigDataInstall CriticalUpdateInstall; do
    defaults write /Library/Preferences/com.apple.SoftwareUpdate "$setting" -bool false
done
# Searching isn't needed, and its index would be written anew in each copy.
mdutil -a -i off

if [ -d /Applications/Xcode.app ]; then
    xcode-select -s /Applications/Xcode.app/Contents/Developer
    xcodebuild -license accept
    xcodebuild -runFirstLaunch
else
    # With this file there, Apple's updates offer the Command Line Tools to a system that has none.
    offer=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    touch "$offer"
    tools=$(softwareupdate --list | sed -n 's/^\* Label: \(Command Line Tools.*\)$/\1/p' | sort -V | tail -n 1)
    [ -n "$tools" ] || { echo "Apple offers no Command Line Tools for this macOS"; exit 1; }
    softwareupdate --install "$tools" --verbose
    rm -f "$offer"
    xcode-select -p
fi
xcrun --find clang

installer -pkg Homebrew.pkg -target /
sudo -H -u "$account" /opt/homebrew/bin/brew --version

# SwiftVM signed in over SSH to install its guest tools. Copies share a network, so that way is closed.
rm -f "$(dscl . -read "/Users/$account" NFSHomeDirectory | awk '{ print $2 }')/.ssh/authorized_keys"
launchctl disable system/com.openssh.sshd
launchctl bootout system/com.openssh.sshd || true
