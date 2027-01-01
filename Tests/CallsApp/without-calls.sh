#!/bin/bash
# Builds an app that uses only AmarWave, with Xcode 16, as a package and as a project.
set -eo pipefail
package=$(cd "$(dirname "$0")/../.." && pwd)
sudo xcode-select -s "$(ls -d /Applications/Xcode_16*.app | sort -V | tail -1)"; xcodebuild -version
# A copy with a version, as from GitHub: Xcode treats a folder in another way.
git -c safe.directory='*' clone -q "$package" "${RUNNER_TEMP:-/tmp}/amarwave-swift"; cd "${RUNNER_TEMP:-/tmp}/amarwave-swift"; git tag 99.0.0
mkdir -p ../plain/Sources/plain; cd ../plain
cat > Package.swift <<X
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "plain", platforms: [.macOS(.v11)],
    dependencies: [.package(url: "file://$PWD/../amarwave-swift", from: "99.0.0")],
    targets: [.executableTarget(name: "plain", dependencies: [.product(name: "AmarWave", package: "amarwave-swift")])])
X
echo 'import AmarWave; print(AmarWaveConfiguration())' > Sources/plain/main.swift
bad=0
swift build 2>&1 | tail -5 && echo 'PASS a package' || { echo 'FAIL a package'; bad=1; }
HOMEBREW_NO_AUTO_UPDATE=1 brew install --quiet xcodegen
cat > project.yml <<X
name: Plain
packages: { AmarWave: { url: "file://$PWD/../amarwave-swift", from: 99.0.0 } }
targets:
  Plain:
    type: application
    platform: iOS
    deploymentTarget: "14.0"
    sources: [App.swift]
    dependencies: [{ package: AmarWave, product: AmarWave }]
    info: { path: Info.plist }
X
printf 'import AmarWave\nimport SwiftUI\n@main struct Plain: App { let c = AmarWaveConfiguration(); var body: some Scene { WindowGroup { Text("x") } } }\n' > App.swift
xcodegen --quiet
xcodebuild -project Plain.xcodeproj -scheme Plain -destination 'generic/platform=iOS Simulator' -derivedDataPath build CODE_SIGNING_ALLOWED=NO > build.log 2>&1 \
  && echo 'PASS a project' || { echo 'FAIL a project'; grep -E 'error|ackage' build.log | head; bad=1; }
find build/SourcePackages -maxdepth 2 | grep -i livekit || echo 'LiveKit was not loaded'
exit $bad
