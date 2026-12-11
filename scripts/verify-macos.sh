#!/usr/bin/env bash
# Runs every iOS SDK check that needs a Mac, in order, and stops at the first failure.
#
#   sdks/ios/scripts/verify-macos.sh                 # builds and unit tests only
#   LYNKORIA_IT_BASE_URL=http://127.0.0.1:3401 \
#   LYNKORIA_IT_SERVICE_KEY=lynk_test_... \
#   LYNKORIA_EXAMPLE_BACKEND=http://127.0.0.1:3100 \
#   sdks/ios/scripts/verify-macos.sh                 # plus API, realtime, media and backend tests
#   LYNKORIA_SIMULATOR=<udid> sdks/ios/scripts/verify-macos.sh   # also build, install and launch the
#                                                    # example on that simulator (`xcrun simctl list devices`)
#
# The API values come from `pnpm --filter @lynkoria/api run e2e:server` (it prints url and serviceKey);
# the example backend is `examples/nextjs` started against that API. Never point these at production.
set -euo pipefail
cd "$(dirname "$0")/.."

step() { printf '\n== %s\n' "$*"; }
skipped=()

step "Swift toolchain"
swift --version
xcodebuild -version

step "LynkoriaCore and Lynkoria tests on macOS (unit, API, realtime, two-party call)"
[[ -z "${LYNKORIA_IT_BASE_URL:-}" ]] && skipped+=("API, realtime and call integration tests (LYNKORIA_IT_* not set)")
swift test 2>&1 | tee /tmp/lynkoria-swift-test.log
if grep -q "skipped" /tmp/lynkoria-swift-test.log; then grep "skipped" /tmp/lynkoria-swift-test.log; fi

step "Lynkoria for the iOS Simulator and for devices"
for destination in "generic/platform=iOS Simulator" "generic/platform=iOS"; do
  xcodebuild -scheme Lynkoria -destination "$destination" -skipPackagePluginValidation build CODE_SIGNING_ALLOWED=NO | tail -3
done

step "Example support package (directory, backend client, timeline)"
[[ -z "${LYNKORIA_EXAMPLE_BACKEND:-}" ]] && skipped+=("example backend test (LYNKORIA_EXAMPLE_BACKEND not set)")
(cd Examples/LynkoriaExample && swift test)

step "SwiftUI example app for the iOS Simulator"
if command -v xcodegen >/dev/null; then
  destination="generic/platform=iOS Simulator"
  if [[ -n "${LYNKORIA_SIMULATOR:-}" ]]; then
    # Say exactly which simulator and runtime ran, so a different iOS version is never used silently.
    xcrun simctl list devices | grep "$LYNKORIA_SIMULATOR" || { echo "No simulator $LYNKORIA_SIMULATOR"; exit 1; }
    destination="platform=iOS Simulator,id=$LYNKORIA_SIMULATOR"
  fi
  derived="$(mktemp -d)"
  (cd Examples/LynkoriaExample && xcodegen generate --quiet &&
    xcodebuild -project LynkoriaExample.xcodeproj -scheme LynkoriaExample -destination "$destination" \
      -derivedDataPath "$derived" build CODE_SIGNING_ALLOWED=NO | tail -3)
  if [[ -n "${LYNKORIA_SIMULATOR:-}" ]]; then
    step "Install and launch the example on $LYNKORIA_SIMULATOR"
    xcrun simctl boot "$LYNKORIA_SIMULATOR" 2>/dev/null || true
    xcrun simctl install "$LYNKORIA_SIMULATOR" "$derived/Build/Products/Debug-iphonesimulator/LynkoriaExample.app"
    xcrun simctl launch "$LYNKORIA_SIMULATOR" com.lynkoria.example.LynkoriaExample
    sleep 5
    # Capture first: `grep -q` closing the pipe early would fail the pipeline under pipefail.
    running="$(xcrun simctl spawn "$LYNKORIA_SIMULATOR" launchctl list)"
    if grep -q LynkoriaExample <<<"$running"; then echo "Example is running"; else echo "Example exited after launch"; exit 1; fi
  else
    skipped+=("example launch on a simulator (set LYNKORIA_SIMULATOR=<udid>)")
  fi
else
  skipped+=("example app build (brew install xcodegen)")
fi

step "Done"
if ((${#skipped[@]})); then printf 'Skipped:\n'; printf '  - %s\n' "${skipped[@]}"; fi
echo "Still manual: the simulator journeys and device checks in docs/internal/implementation/ios-readiness-checklist.md (calls with a browser or Android, background audio, CallKit VoIP push, screen share)."
