#!/bin/bash
# Runs the iOS-only GreedPhoneKit tests in the simulator. `swift test` on the Mac compiles them to nothing, and the
# package's own scheme also builds the macOS-only test targets, which cannot compile for iOS, so this writes a scheme
# for just the phone tests.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh

# Env: GREED_SIM_DEVICE (default "iPhone 17 Pro"), or IOS_TEST_DESTINATION for a whole xcodebuild destination.
if [ -n "${IOS_TEST_DESTINATION:-}" ]; then
  DEST="$IOS_TEST_DESTINATION"
else
  NAME="${GREED_SIM_DEVICE:-iPhone 17 Pro}"
  UDID="$(simulator_udid "$NAME")"
  [ -n "$UDID" ] || die "no available simulator named '$NAME' (set GREED_SIM_DEVICE or IOS_TEST_DESTINATION)"
  DEST="platform=iOS Simulator,id=$UDID"
fi
SCHEME_DIR="Packages/GreedKit/.swiftpm/xcode/xcshareddata/xcschemes"
mkdir -p "$SCHEME_DIR"
REF='<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="GreedPhoneKitTests" BuildableName="GreedPhoneKitTests" BlueprintName="GreedPhoneKitTests" ReferencedContainer="container:"></BuildableReference>'
cat > "$SCHEME_DIR/GreedPhoneKitTests.xcscheme" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
    <BuildActionEntries>
      <BuildActionEntry buildForTesting="YES" buildForRunning="NO" buildForProfiling="NO" buildForArchiving="NO" buildForAnalyzing="NO">
        $REF
      </BuildActionEntry>
    </BuildActionEntries>
  </BuildAction>
  <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebugAgent.Debugger" selectedLauncherIdentifier="Xcode.DebugAgent.Launcher" shouldUseLaunchSchemeArgsEnv="YES">
    <Testables>
      <TestableReference skipped="NO">
        $REF
      </TestableReference>
    </Testables>
  </TestAction>
</Scheme>
XML

xcodebuild test -workspace Packages/GreedKit -scheme GreedPhoneKitTests -destination "$DEST" \
  -derivedDataPath "${IOS_TEST_DERIVED_DATA:-build/dd-iostest}"
