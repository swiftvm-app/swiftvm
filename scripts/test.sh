#!/bin/zsh
# Runs the unit tests of both packages and the app.
set -euo pipefail
cd "$(dirname "$0")/.."
swift test --package-path Packages/SwiftVMProtocol "$@"
swift test --package-path Packages/SwiftVMKit "$@"
swift test "$@"
