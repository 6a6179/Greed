# Greed

Greed is a proxy server that runs on an iPhone, plus a Mac menu bar app that forwards the Mac's traffic to it over USB. Every connection the Mac makes is re-opened by the phone over its own cellular data, which is the idea: traffic the phone originates is the phone's, not tethered traffic.

Two parts:

- **iOS app** (`App/iOS`): a SOCKS4/4a/5 and HTTP proxy on port 41080 (SOCKS5 CONNECT, HTTP CONNECT, plain HTTP, and a small JSON control API under `/greed/v1/`), with keepalive layers so iOS keeps it running in the background.
- **Mac app** (`App/macOS`): a menu bar app that listens on `127.0.0.1:47080` and relays to the phone through `usbmuxd`. No admin rights, no system changes. Point a browser or `ALL_PROXY=socks5h://127.0.0.1:47080` at it.

All real code lives in the Swift package `Packages/GreedKit`; the two apps are thin shells. `greedctl` (in the package) is a command line tool for tests and probes.

## Status

Early. The pieces build and are unit-tested on a Mac. What has **not** been verified yet:

- Anything on a real iPhone: background survival, how long iOS keeps the proxy alive, how it behaves on a locked phone.
- Carrier behaviour. Whether your carrier meters or throttles traffic that reaches it this way is unknown until measured. Check your own plan.
- Re-signing: that a given signing service keeps `UIBackgroundModes` and the usage strings. `scripts/inspect-signed-ipa.sh` exists to check that.

Using this is on you: your device, your carrier's terms, your data plan. Nothing here is advice about any of them.

There is no licence file yet because none has been chosen. Until one is added, the default is "all rights reserved".

## Requirements

macOS with Xcode 26.5 selected, [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0 or newer (`brew install xcodegen`). Nothing else: the package has no third-party dependencies. `xcbeautify` is used for prettier output if it happens to be installed.

## Build

```sh
make gen      # generate Greed.xcodeproj from project.yml (not committed)
make test     # swift test for Packages/GreedKit (macOS)
make ios-test # the iOS-only phone tests (PhoneController, keepalive layers) in the simulator
make ipa      # build/out/Greed-<version>-unsigned.ipa, then lint it
make mac      # build/out/Greed-<version>-macOS-arm64.zip (ad-hoc signed)
make smoke    # simulator end-to-end check, see below
make clean
```

The version is the latest `v*` git tag (`0.0.0` if there is none); the build number is the commit count; the short commit hash is stored in `Info.plist` as `GreedGitSHA`. Override with `GREED_VERSION`, `GREED_BUILD`, `GREED_SHA`.

### The IPA

`make ipa` runs `xcodebuild` for generic iOS with signing switched off entirely and zips `Payload/Greed.app`. The result has no signature, no entitlements and no provisioning profile: it is meant to be re-signed. `scripts/lint-ipa.sh <file.ipa>` checks that (arm64 only, no `_CodeSignature`, no embedded code, `UIBackgroundModes` with `audio` and `location`, usage strings, and so on) and exits non-zero on any violation. It runs automatically at the end of `make ipa` and works on any IPA.

**On GitHub:** the `build` workflow runs on every push to `main`, on pull requests and on tags. Open the run and download the `Greed-*-unsigned.ipa` artifact (it is uploaded as a plain `.ipa`, not zipped), plus `greed-extras` with the Mac zip and `SHA256SUMS.txt`. Pushing a `v*` tag also attaches them to a GitHub release. The repository is public, so artifacts and logs are too. No signing material exists in CI.

### Re-signing and installing

The IPA is unsigned, so it cannot be installed as is. Re-sign it with whatever you use (your own Apple ID or developer account, or a signing service) and install the result. Two things to know:

- The signer will rewrite the bundle identifier. Greed does not depend on it.
- Some signers strip `UIBackgroundModes` or inject extra libraries. Run `scripts/inspect-signed-ipa.sh <signed.ipa>` before installing: it prints the bundle ID, the embedded profile's expiry and entitlements, and diffs `Info.plist` against the unsigned build, flagging lost background modes or usage strings. The app also checks `UIBackgroundModes` at launch and turns off keepalive layers that were stripped.

A free-account or ad-hoc profile expires (often after 7 days); a paid or service profile lasts longer. The inspect script shows the exact date.

### The Mac app

`make mac` produces an **ad-hoc signed** build (Apple Silicon will not run truly unsigned code). A copy you download from CI or a release is quarantined, so Gatekeeper will refuse it. Unzip, move `Greed.app` where you want it, then either right-click, Open, Open Anyway, or:

```sh
xattr -dr com.apple.quarantine /Applications/Greed.app
```

An ad-hoc signature changes with every build, so macOS may ask for privacy permissions again after an update. `GREED_MAC_SIGN_IDENTITY="Apple Development: ..." make mac` signs with an identity of yours for a stable one (refused when `CI` is set).

### Simulator smoke test

`make smoke` builds Debug for an iPhone simulator, launches it with `-greed.autostart YES -greed.smoke YES`, waits for the control API on `127.0.0.1:41080`, then fetches a file from a throwaway loopback web server through the proxy as SOCKS5 (with and without remote name resolution), SOCKS4, SOCKS4a, HTTP CONNECT and plain absolute-form HTTP, plus eight in parallel. It saves `build/out/smoke.png`. It needs the real phone app, and fails with a clear message against the placeholder shell. `GREED_SIM_DEVICE` picks the simulator by name.

## Device tests

What to run on a real phone, and how to read the results: [docs/DEVICE-TESTS.md](docs/DEVICE-TESTS.md).

## Layout

```
project.yml            XcodeGen spec; Info.plist files are generated from it
Makefile  scripts/     build, lint, inspect, smoke, icon generator
.github/workflows/     CI
App/iOS  App/macOS     SwiftUI shells and asset catalogs (icons come from scripts/make-icons.swift)
Packages/GreedKit/     protocol, support, proxy engine, phone kit, Mac link, greedctl, tests
docs/                  device test procedure
```
