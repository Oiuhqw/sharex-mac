#!/bin/bash
# Compiles the real storage actor and capture service on Linux under Swift 6, with stand-ins for the Apple capture
# frameworks, and runs them against a temporary home folder. The check covers request retries, stored results,
# storage limits, recovery after a restart, deletion of old captures, and a repeated manual start.
#
# It does not compile ScreenCaptureKit, AVFoundation, or UI code. Only a macOS build proves those.
# When one of the two service files starts to use a new Apple API, add a stand-in to Stubs.swift.
#
# Usage, in a Swift 6 Linux environment such as the swift:6.0 container image:
#   bash scripts/linux-service-check/run.sh
set -euo pipefail
if [[ "$(uname -s)" != Linux ]]; then
  echo "This check uses Linux stand-ins for Apple frameworks. Run it in a Swift Linux container." >&2
  exit 2
fi
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp -r "$ROOT/Packages/ShareXAgent" "$WORK/ShareXAgent"
rm -rf "$WORK/ShareXAgent/.build"
mkdir -p "$WORK/check/Sources/Driver" "$WORK/home"
cp "$HERE/Package.swift" "$WORK/check/Package.swift"
cp "$HERE/Stubs.swift" "$HERE/Driver.swift" "$WORK/check/Sources/Driver/"

# The two files import Apple modules by name. Replace each import with what Linux has.
# A checkout on Windows can hold carriage returns, which `tr` removes. The escape is written as two characters,
# so that no editor or line-ending conversion can change it.
tr -d '\r' < "$ROOT/App/Sources/CaptureSessions.swift" |
  sed -e '/^import CryptoKit$/d' -e 's/^import Darwin$/import Glibc/' -e '/^import ImageIO$/d' \
  > "$WORK/check/Sources/Driver/CaptureSessions.swift"
tr -d '\r' < "$ROOT/App/Sources/AgentCaptureService.swift" |
  sed -e 's/^import AppKit$/import Foundation/' \
  > "$WORK/check/Sources/Driver/AgentCaptureService.swift"

cd "$WORK/check"
# grep exits with 1 when every line is progress output. That must not hide a failed build.
swift build 2>&1 | { grep -v '^\[' || true; }
# The driver deletes and writes the agent session folder below the home folder, so it gets a temporary one.
HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" swift run --skip-build Driver
