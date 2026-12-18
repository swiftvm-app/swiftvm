#!/bin/zsh
# Package the signed host from build-release.sh. In CI the host's ticket is stapled first.
#   scripts/package-cli.sh [release folder]
set -euo pipefail
root=${0:A:h:h}
source "$root/scripts/common.sh"
cd "${1:-$root/build/release}"

helpers=SwiftVM.app/Contents/Helpers
host="SwiftVM Host.app"
version=$(plutil -extract CFBundleShortVersionString raw "$helpers/$host/Contents/Info.plist")
is_release_version "$version" || fail "“$version” isn't a release version."
archive=swiftvm-cli-$version-macos-arm64.tar.gz
# Keep macOS from adding AppleDouble files alongside the bundle.
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$helpers" "$host"
shasum -a 256 "$archive" > "$archive.sha256"
cat "$archive.sha256"
