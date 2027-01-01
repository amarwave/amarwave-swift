#!/bin/bash
# Builds the test app for the simulator: app.sh simulator, or the app of the README for an iPhone: app.sh iphone.
set -eo pipefail
cd "$(dirname "$0")"; out=${RUNNER_TEMP:-/tmp}
HOMEBREW_NO_AUTO_UPDATE=1 brew install --quiet xcodegen
if [ "$1" = iphone ]; then
  awk '/^```swift/ { on = 1; next } /^```/ { if (on) exit } on' ../../README.md > CallTest.swift
  echo 'let token = ""' >> CallTest.swift
fi
xcodegen --quiet
build() {
  xcodebuild -project CallTest.xcodeproj -scheme CallTest -configuration "$1" -destination "$2" -derivedDataPath "$out/build" \
    ARCHS=arm64 COMPILER_INDEX_STORE_ENABLE=NO > "$out/build.log" 2>&1 || { grep -E 'error:' "$out/build.log" | sort -u | head -40; tail -30 "$out/build.log"; exit 1; }
  grep -E '/Sources/AmarWave.*warning:' "$out/build.log" | sort -u || true
}
if [ "$1" = iphone ]; then build Release 'generic/platform=iOS'
else build Debug 'generic/platform=iOS Simulator'; tar -czf "$out/calltest.tgz" -C "$out/build/Build/Products/Debug-iphonesimulator" CallTest.app; fi
