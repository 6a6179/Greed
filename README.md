# Greed

Greed is a proxy server that runs on an iPhone, plus a Mac menu bar app that forwards the Mac's traffic to it over USB. Every connection the Mac makes is re-opened by the phone over its own cellular data, which is the idea: traffic the phone originates is the phone's, not tethered traffic.

Two parts:

- **iOS app** (`App/iOS`): a SOCKS4/4a/5 and HTTP proxy on port 41080 (SOCKS5 CONNECT, HTTP CONNECT, plain HTTP, and a small JSON control API under `/greed/v1/`), with keepalive layers so iOS keeps it running in the background.
- **Mac app** (`App/macOS`): a menu bar app that listens on `127.0.0.1:47080` and relays to the phone through `usbmuxd`, or, as a fallback when the cable is out or attached but not answering (a locked phone may pass nothing over USB), over a token-authenticated LAN leg (the phone refuses it until you turn LAN access on in Details > Security > LAN access). It has four modes:
  - **Off.**
  - **Direct (SOCKS proxy):** only the listener. No admin rights, no system changes. Point a browser or `ALL_PROXY=socks5h://127.0.0.1:47080` at it.
  - **System proxy:** sets the HTTP, HTTPS and SOCKS proxy of the network services that are enabled when you turn it on. A service that appears later (a USB Ethernet adapter, a new Wi-Fi service) is not covered and goes out direct.
  - **Full tunnel:** a utun interface, routes and a fake primary service, run by the bundled `greed-tun` engine (built from the pinned `hev-socks5-tunnel` submodule).

  The last two need a **root helper**. Installing it (from the app's helper window, or by hand with `sudo sh scripts/install-helper.sh /path/to/Greed.app/Contents/Helpers "$(id -u)"`, see T11 in [docs/DEVICE-TESTS.md](docs/DEVICE-TESTS.md)) puts `greedd` in `/Library/PrivilegedHelperTools`, a LaunchDaemon plist in `/Library/LaunchDaemons`, a config in `/Library/Application Support/Greed`, and writes its socket and log under `/var/run` and `/var/log`. The helper restores your network settings when the app goes away, but **deleting Greed.app does not remove it: the root daemon stays behind** until you uninstall it from the app, or run `sudo sh scripts/uninstall-helper.sh`.

  The LAN leg is not encrypted and the Mac does not verify the phone on it; use it only on a network you trust.

All real code lives in the Swift package `Packages/GreedKit`; the two apps are thin shells. `greedctl` (in the package) is a command line tool for tests and probes.

## Status

Early. The pieces build and are unit-tested on a Mac. What has **not** been verified yet:

- Anything privileged. The helper, the tunnel and the system-proxy code have only run against recording fakes and in `greedd --dry-run`; none of it has run as root against a real network configuration.
- CI. The workflow file has never run on GitHub.
- Most things on a real iPhone. One short session checked the USB link and the download speed ([docs/DECISIONS.md](docs/DECISIONS.md)). Background survival, how long iOS keeps the proxy alive and how it behaves on a locked phone are untested.
- Carrier behaviour. Whether your carrier meters or throttles traffic that reaches it this way is unknown until measured. Check your own plan.
- Re-signing: that a given signing service keeps `UIBackgroundModes` and the usage strings. `scripts/inspect-signed-ipa.sh` exists to check that.

Using this is on you: your device, your carrier's terms, your data plan. Nothing here is advice about any of them.

Greed's own code is under the MIT licence, see [LICENSE](LICENSE). The tunnel engine is built from other people's code, which keeps its own licences: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Requirements

macOS with Xcode 26.5 selected, [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0 or newer (`brew install xcodegen`). The Swift package has no third-party dependencies. The Mac tunnel engine does: `Vendor/hev-socks5-tunnel` is a git submodule with nested submodules of its own, so clone with `git clone --recurse-submodules` (or run `git submodule update --init --recursive` in an existing clone). Without it `make mac` and `make engine-test` stop with that instruction. `xcbeautify` is used for prettier output if it happens to be installed.

## Build

```sh
make gen      # generate Greed.xcodeproj from project.yml (not committed)
make test     # swift test for Packages/GreedKit (macOS)
make ios-test # the iOS-only phone tests (PhoneController, keepalive layers) in the simulator
make ipa      # build/out/Greed-<version>-unsigned.ipa, then lint it
make mac-test # the Mac app's own unit tests (Xcode project)
make hev      # build the greed-tun tunnel engine from the submodule
make engine-test # the engine's own tests (builds it first)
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

`make smoke` builds Debug for an iPhone simulator, launches it with `-greed.autostart YES -greed.smoke YES`, waits for the control API on `127.0.0.1:41080`, then fetches a file from a throwaway loopback web server through the proxy as SOCKS5 (with and without remote name resolution), SOCKS4, SOCKS4a, HTTP CONNECT and plain absolute-form HTTP, plus eight in parallel. It saves `build/out/smoke.png`. It needs the real phone app. `GREED_SIM_DEVICE` picks the simulator by name.

## Device tests

What to run on a real phone, and how to read the results: [docs/DEVICE-TESTS.md](docs/DEVICE-TESTS.md).

## Layout

```
project.yml            XcodeGen spec; Info.plist files are generated from it
Makefile  scripts/     build, lint, inspect, smoke, install and restore, icon generator
Mac/                   the greed-tun engine wrapper (C), its config template and its test harness
Vendor/                hev-socks5-tunnel (git submodule)
.github/workflows/     CI
App/iOS  App/macOS     SwiftUI shells and asset catalogs (icons come from scripts/make-icons.swift)
Packages/GreedKit/     protocol, support, proxy engine, phone kit, Mac link, greedctl, tests
docs/                  device test procedure, decision table
LICENSE                MIT, for Greed's own code
THIRD_PARTY_NOTICES.md licences of the tunnel engine's components
```

## When the iPhone app stops launching

A re-signed app stops launching when the provisioning profile or the certificate that signed it expires, whichever comes first, and the certificate can run out days before the profile. `scripts/inspect-signed-ipa.sh` reads the signing certificate from the code signature, prints both dates and says which is first. The iPhone app reports the earlier date too, with an info line from 14 days out and a warning from 3 days out, and the Mac shows "Phone signature ends in N days" (in the Diagnostics window from 14 days out, in the menu from 3 days out). Re-sign and reinstall before that date: a dead app cannot warn anyone. The Mac remembers the last date it saw, and when the app stops answering after that date it says the signature has probably run out.

The app itself only has the profile's list of certificates to go by. If the profile lists more than one, the app uses the earliest one that was still valid when it was launched, which can be earlier than the real date; the script prints a note when that is the case. None of this has been checked against a profile from a real signing service yet.

## If your network is broken

If Greed's system proxy or tunnel is left on after a crash, try these in order. The first three are safe to run when there is nothing to fix. The last one removes the helper, so run it only when you want that:

```sh
Packages/GreedKit/.build/release/greedctl helper restore   # needs: (cd Packages/GreedKit && swift build -c release --product greedctl)
sh scripts/greed-restore.sh --check                        # lists what it would change, needs no sudo
sudo sh scripts/greed-restore.sh                           # switches Greed's proxies off with plain networksetup
sudo sh scripts/uninstall-helper.sh                        # restores, then removes the helper (--force if the restore keeps failing)
```

`greed-restore.sh` looks for Greed's proxy on port 47080. If the app had to use another port, pass it (`sh scripts/greed-restore.sh --check 47081`), or run `sudo sh scripts/greed-restore.sh --all` to switch off the web, secure web and SOCKS proxies of every service.

Or open System Settings, Network, your service, Details, Proxies, and switch the proxies off by hand.

The full tunnel is built so that its state (the utun interface, its routes and the temporary service keys) only lives as long as the helper process, so a reboot should clear it. That is the design; it has not been tested on a real install yet. System proxy settings are saved preferences and do survive a reboot, which is what the commands above are for.
