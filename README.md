<p align="center">
  <img src="docs/images/icon.png" alt="Greed app icon" width="110">
</p>

<h1 align="center">Greed</h1>

<p align="center">
  <a href="https://github.com/6a6179/Greed/actions/workflows/build.yml"><img src="https://github.com/6a6179/Greed/actions/workflows/build.yml/badge.svg" alt="build workflow status"></a>
</p>

Your Mac's traffic, re-originated by your iPhone over its own cellular data. No Personal Hotspot needed.

Greed is two apps: a proxy that runs on the iPhone, and a menu bar app on the Mac that forwards traffic to it over USB (or the phone's hotspot as a fallback). The phone opens every connection itself.

<p align="center">
  <img src="docs/images/phone-off.png" alt="iPhone app showing Off and a green Start button" width="220">
  <img src="docs/images/phone-on.png" alt="iPhone app showing On, a red Stop button and a traffic rate line" width="220">
  <img src="docs/images/phone-details.png" alt="iPhone Details sheet with port, cellular, uptime, traffic, sessions and links to Security, Lab and Diagnostics" width="220">
</p>
<p align="center"><sub>The iPhone app, captured in the iOS Simulator. On a real phone, Cellular reads OK instead of Skipped, and Keep-alive shows a state such as OK instead of Off.</sub></p>

<p align="center">
  <img src="docs/images/mac-menu.png" alt="Mac menu bar popover: On, LAN, a switch, a bypass warning, Direct, System and Tunnel mode buttons with Tunnel selected, and a rate line" width="280">
</p>
<p align="center"><sub>The Mac menu bar popover on a real Mac, with Tunnel selected. This capture is on the hotspot link, with the Mac on the phone's hotspot. It was taken before 1.1, so it reads "LAN" where 1.1 reads "Hotspot". The orange line means traffic skipped Greed on that hotspot, which counts as tethering.</sub></p>

```mermaid
flowchart LR
  A[Mac apps] --> B["Mac app<br/>127.0.0.1:47080"]
  B -->|"USB, or hotspot fallback"| C["iPhone app<br/>port 41080"]
  C -->|cellular| D[Internet]
```

## Use it at your own risk

It is your device, your carrier's terms and your data plan. Whether a carrier counts this traffic as tethering on your bill is not measured here. Speed was measured: proxied traffic was not held to the hotspot throttle, except plain HTTP that names a desktop browser in its User-Agent. Check your plan.

## Get it running

You need an iPhone on iOS 18 or newer, an Apple Silicon Mac on macOS 15 or newer, a USB cable, and a way to re-sign an IPA.

1. **Get the files.** From the newest release on the [Releases page](https://github.com/6a6179/Greed/releases), download `Greed-<version>-unsigned.ipa` for the phone and `Greed-<version>-macOS-arm64.zip` for the Mac. `SHA256SUMS.txt` is there too. Or [build from source](#build-from-source).
2. **Turn on Developer Mode** on the phone (Settings, Privacy & Security, Developer Mode). iOS 16 and newer ask for it for most re-signed apps.
3. **Re-sign the IPA and install it on the phone.** The IPA ships unsigned on purpose. Use your own Apple ID, a developer account or a signing service. To check what the signer did to it, see "Signing, expiry and the inspect script" under [Reference](#reference). The phone app's bundle ID is `id.shen.greed` (it was `app.greed.ios` before 1.1.1). If your signer keeps the ID, a 1.1.1 install is a separate app beside an older one, with fresh settings. Delete the old one first: both want port 41080.
4. **Unzip the Mac app and open it.** Move `Greed.app` to `/Applications`. macOS blocks the first launch of a downloaded copy. Run this, or allow it in System Settings, Privacy & Security:
   ```sh
   xattr -dr com.apple.quarantine /Applications/Greed.app
   ```
5. **Start the phone side.** Open Greed and tap **Start**. Allow notifications and location (While Using the App) when asked. It should read **On**. If it does not, check that Cellular Data is on for Greed and Low Power Mode is off.
6. **Plug the phone into the Mac.** Unlock it and tap Trust if asked.
7. **Turn Greed on in the Mac menu bar.** The popover reads Off until you flip the switch. Flipping it selects **Direct** mode: a local SOCKS proxy and no change to the Mac. The port is usually 47080, or up to 47095 if that one is busy. The Mode row in Diagnostics (`···` menu) shows the real one.
8. **Use it.** In the `···` menu, "Copy proxy env" puts proxy variables, with the real port, on the clipboard. The globe button opens Chrome through Greed, if Chrome is installed. Or point any client at `socks5h://127.0.0.1:<port>`. The `h` makes the client send host names to the proxy, so they resolve on the phone.

If the popover shows a problem, it names the fix in a few words, such as "Unlock it" or "Open it on the iPhone, tap Start."

That is the whole basic setup. System proxy and Full tunnel need the root helper, covered further down. It has been tested on one real iPhone and Mac only; see [What is tested](#what-is-tested).

## Modes

| Mode | What it does | Needs the helper |
| --- | --- | --- |
| Direct | Listens on `127.0.0.1:47080`. Changes nothing on the Mac. | No |
| System | Sets the HTTP, HTTPS and SOCKS proxy on the network services that are enabled when you switch it on. A service that appears later goes out direct. | Yes |
| Tunnel | Raises a `utun` interface with routes, so apps need no proxy setting. | Yes |

The popover buttons read Direct, System and Tunnel. The app calls the last two System proxy and Full tunnel in Diagnostics and notices.

The phone speaks SOCKS5, SOCKS4/4a, HTTP CONNECT and plain HTTP on port 41080. UDP, including QUIC, is not carried. Apps fall back to TCP. Each UDP flow costs one refused connection on the phone, so a busy Tunnel session shows many refusals. That is normal.

With the **kill switch** on (the default), System and Tunnel modes are meant to stop traffic while the phone is unavailable instead of letting it out the normal network. Leak behaviour is not tested. Turn it off and Greed switches the mode off once the phone has been unavailable for 20 seconds.

## The root helper

System and Tunnel modes need a small root helper. Open `···`, then **Helper…** (**Update helper…** when it is out of date). Pick one of the actions the window offers (Install, Update, Uninstall, or Repair for a half-removed helper), then press the button below it. It asks for your password.

<p align="center">
  <img src="docs/images/mac-helper.png" alt="Greed Helper window showing Update available, Update and Uninstall choices, an explanation and the list of installed files" width="460">
</p>

The window lists every file before it installs anything. "Show every step (no changes)" runs a dry run. Only your account can talk to the helper. It sets proxy and tunnel settings and nothing else, and it is designed to put your network back if the app quits or crashes. On real hardware three restores have been seen: a clean System proxy restore, a requested tunnel take-down, and the old helper restoring when it was replaced during an update. The `kill -9` cases were not run, and if the helper itself dies, settings stay on (see below).

**Deleting Greed.app does not remove the helper: the root daemon stays behind.** Pick Uninstall in the Helper window, or run `sudo sh scripts/uninstall-helper.sh` (the script is also in the app's Resources folder).

<details>
<summary>Files the helper leaves on the Mac</summary>

| Path | What |
| --- | --- |
| `/Library/PrivilegedHelperTools/app.greed.greedd` | the root helper |
| `/Library/PrivilegedHelperTools/app.greed.greed-tun` | the tunnel engine |
| `/Library/LaunchDaemons/app.greed.helper.plist` | the launchd job |
| `/Library/Application Support/Greed/` | `helper.plist`, `journal.plist`, `last-restore.json` |
| `/var/run/app.greed.helper.sock` | the socket, owned by your user |
| `/var/log/app.greed.helper.log` | the log |

`sudo sh scripts/uninstall-helper.sh` removes all of it. It restores the network first. If the restore fails it refuses to delete anything unless you add `--force`. If the restore only leaves services you changed yourself, it warns and carries on, so check System Settings, Network, Proxies afterwards.

</details>

## If your network is broken

If Greed's System proxy or tunnel stays on after a crash, try these in order. The order itself has not been tested on real hardware.

Run the scripts from a clone, or from `/Applications/Greed.app/Contents/Resources/`, which holds `greed-restore.sh`, `uninstall-helper.sh` and `install-helper.sh`. `greedctl` needs a clone.

```sh
# optional, gentlest, no sudo. Needs a build. Refused as busy while the Mac app holds the helper.
(cd Packages/GreedKit && swift build -c release --product greedctl)
Packages/GreedKit/.build/release/greedctl helper restore

sh scripts/greed-restore.sh --check     # dry run, no sudo. Looks only at 127.0.0.1:47080; pass another port, e.g. --check 47081
sudo sh scripts/greed-restore.sh        # switches Greed's proxies off
sudo sh scripts/greed-restore.sh --all  # every service: turns off web, secure web and SOCKS proxies
sudo sh scripts/uninstall-helper.sh     # restores, then removes the helper; add --force if the restore keeps failing
```

`greed-restore.sh` only turns proxies off, cannot bring back your earlier settings, and leaves the exceptions list Greed wrote (System Settings, Network, your service, Details, Proxies).

You can also switch the proxies off by hand in System Settings. A reboot should clear a Full tunnel, but that has not been tested.

## What is tested

Short version: it works on one real iPhone and Mac, but coverage is thin.

| Test on real hardware | Result |
| --- | --- |
| USB link | 20 of 20 status requests answered |
| Plain HTTP, USB | 92 to 97 Mbit/s |
| HTTPS, USB | about 82 Mbit/s |
| Hotspot on, USB | 77 Mbit/s plain HTTP, 70 HTTPS, while a direct hotspot download got almost nothing |
| Full tunnel over the hotspot link (Mac on the phone's hotspot, measured on 1.0), plain `curl` | 44.9 Mbit/s down (10 s average). Upload 4.5 Mbit/s through the tunnel, 5.6 straight into the proxy port |

The one throttle seen: plain HTTP with a desktop Safari User-Agent, 0.56 to 0.57 Mbit/s on two hosts (HTTPS with the same User-Agent: about 82). Runs were single and shortened, with no phone-direct baseline.

- **Checked on real hardware:** the above, plus the helper installing, the hotspot fallback (as it was in 1.0, with a token), and System proxy going on for 8 network services and being restored.
- **Not checked:** billing and metering, which keep-alive layer survives a locked phone, overnight runs, the phone on Wi-Fi instead of cellular, System proxy as a full test, the `kill -9` cases and most other root-helper failure cases, and the output of `inspect-signed-ipa.sh` on a real re-signed IPA. One first Full tunnel start failed and the cause was not found.
- **Burst:** on a newer phone build, 120 connections opened at once were all served once the Mac paced its dials.
- **Helper scripts:** the recovery commands (`greed-restore.sh`, `uninstall-helper.sh`, `greedctl helper restore`) have not been run on real hardware, and the "Fresh rollback" test is not done. The helper has been installed once and updated once, in place, with the tunnel up. Read the dry run first.

Procedure: [docs/DEVICE-TESTS.md](docs/DEVICE-TESTS.md). Results: [docs/DECISIONS.md](docs/DECISIONS.md).

## Reference

<details>
<summary>Signing, expiry and the inspect script</summary>

A re-signed app stops launching when its provisioning profile or signing certificate expires, whichever is first. From a clone, `scripts/inspect-signed-ipa.sh <re-signed.ipa> <unsigned.ipa>` prints both dates and says which comes first. The second argument is the unsigned IPA you downloaded, and may be left out after `make ipa`. It exits 1 and prints a problem line if the signature is missing, the signer is not in the profile, extra code was added, or the profile or certificate has expired or ends within 7 days, or the background modes (`audio`, `location`) or usage strings were lost. Greed does not depend on the bundle identifier, so a signer may rewrite it.

The phone warns from 14 days out (info) and 3 days out (warning), and says "Signature expired. Re-sign, reinstall." after that. The Mac shows "Phone signature ends in N days. Re-sign." in the menu from 3 days out, and in Diagnostics from 14. When the phone does not answer after the remembered date, the menu says the signature ended and to reinstall.

If the profile lists several certificates, the app cannot tell which one signed it and uses the earliest one that was still valid at launch. The script reads the real signer. Re-sign before the date: a dead app cannot warn anyone.

If a signer strips a background mode, the phone shows a warning such as "Background mode missing. Re-sign the app." and that keep-alive layer is unavailable.

</details>

<details>
<summary>How the Mac picks USB or the hotspot</summary>

USB wins whenever a device is selected. The hotspot is used only when USB is absent or silent (a locked phone, for example) and Hotspot fallback is on in the `···` menu (the default). There is no pairing. Hotspot access is on by default. To turn it off, tap the ellipsis button (top right) on the phone, then Security, then Hotspot access. It stays where you leave it, and wiping the app's data turns it back on.

The Mac tries its default routers and the addresses the phone listed for itself over the cable (`greedctl lan probe --manual` adds more). On the phone's own hotspot the phone is the default router. Nothing in 1.1 has been run on a real phone; the hotspot link was run on real hardware only as it was in 1.0.

With Hotspot access on, any device on the phone's hotspot can use the phone's data and read unencrypted traffic: there is no token, no password and no encryption on this leg, and the Mac does not check what answers as the phone: with no cable and Hotspot fallback on, it asks the default router of whatever network it is on, as a paired 1.0 Mac did, and that router is already on the path of all the Mac's traffic. The phone is meant to refuse a device that reaches it over a Wi-Fi network the phone has joined, so it is not an open proxy on someone else's network. It refuses when it can tell: the device's link-local scope is the phone's Wi-Fi, or its address is in the Wi-Fi's subnet, or the connection's path names only the Wi-Fi. A device that is on-link on another interface (the hotspot) is never refused by that last guess, and when the phone cannot tell it lets the device in. That refusal has not been checked on a real phone. No address range is built in on either side, because on some carriers a Mac on the hotspot reaches the phone only at its IPv6 link-local address. A device on the hotspot shares the phone's connection limits with the cable, so one can crowd it out. Turn Hotspot access off when you are not using it.

Over the hotspot the Mac can read the phone's ping, status and time and nothing more. Logs, the export, the config, marks, the survey and the self-test answer only over the cable. Both apps must be 1.1 for the hotspot link. The cable works between any two versions.

</details>

<details>
<summary>What the phone refuses</summary>

"Block local targets" is on by default. The phone refuses loopback, private ranges, link-local, `localhost`, `*.local` and the tunnel's fake range `198.18.0.0/15`. Turning it off asks for confirmation. The phone also caps total sessions and handshakes in progress, and a device on the hotspot gets the same limits as the cable. The Mac paces its dials to stay under the handshake cap. If the phone is at a limit, the popover says "iPhone at its connection limit."

</details>

<details>
<summary>Mac diagnostics window</summary>

Open it from the `···` menu, Diagnostics. It shows the listener, session counts, traffic totals and the current mode. This capture is on the hotspot link with Personal Hotspot on.

<p align="center">
  <img src="docs/images/mac-diagnostics.png" alt="Top of the Greed Diagnostics window showing the forwarder listener on 127.0.0.1:47080, session counts, traffic totals and the mode Full tunnel" width="640">
</p>

</details>

## Build from source

You need macOS with Xcode 26.5 selected and [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0 or newer (`brew install xcodegen`). The tunnel engine is a git submodule with nested submodules, so clone with `--recurse-submodules`, or run `git submodule update --init --recursive`.

```sh
make ipa          # build/out/Greed-<version>-unsigned.ipa, then lint it
make mac          # build/out/Greed-<version>-macOS-arm64.zip, ad-hoc signed
make test         # swift test for Packages/GreedKit (the two load tests run last, by themselves)
                  # also: ios-test, mac-test, engine-test, smoke
make gen          # generate Greed.xcodeproj from project.yml (not committed)
make clean
```

The version is the nearest `v*` git tag with the `v` and any `-suffix` removed, or `0.0.0` with no tag. The build number is the commit count. Override them with `GREED_VERSION`, `GREED_BUILD` and `GREED_SHA`. `GREED_MAC_SIGN_IDENTITY="..." make mac` signs the Mac app with your own identity for a stable signature. An ad-hoc signature changes every build, so macOS may re-ask for permissions after an update.

<details>
<summary>CI and releases</summary>

The `build` workflow runs on pushes to `main`, pull requests, `v*` tags and manual dispatch. It builds the IPA and uploads it, builds the Mac zip and uploads it with `SHA256SUMS.txt`, then runs the tests, so a failing test still leaves the files on the run page. The IPA is uploaded as a plain `.ipa`. The Mac zip and `SHA256SUMS.txt` go in an artifact named `greed-extras`. Separate jobs run the phone tests in the simulator and, outside pull requests, the smoke test, which is allowed to fail. No signing material exists in CI.

A release is made by pushing a tag. Once the build and the phone tests pass, the unsigned IPA, the Mac zip and `SHA256SUMS.txt` are attached to a GitHub release, marked prerelease if the tag contains a hyphen. The text of the release is that version's section of [CHANGELOG.md](CHANGELOG.md), and a tag without one fails. The debug-symbols zip stays on the run page.

Versions start at 1.0. A small update adds 0.0.1 (1.0.1), a medium one adds 0.1 (1.1), a major one adds 1.0 (2.0). Between tags, builds from `main` keep the last version and only the build number grows.

```sh
git tag -a v1.0.1 -m "Greed 1.0.1" && git push origin v1.0.1
```

</details>

<details>
<summary>Simulator smoke test</summary>

`make smoke` builds Debug for an iPhone simulator, starts the app, and fetches a file through the proxy using SOCKS5 (with and without remote name resolution), SOCKS4, SOCKS4a, HTTP CONNECT and plain HTTP, then eight in parallel. It stops if something already listens on port 41080. It saves `build/out/smoke.png`. `GREED_SIM_DEVICE` or `GREED_SIM_UDID` picks the simulator. With neither set, it needs the default simulator named in `scripts/smoke-sim.sh` and fails if there is none. `make ios-test` uses the same default and `GREED_SIM_DEVICE`; `IOS_TEST_DESTINATION` replaces the whole destination.

</details>

## Layout

<details>
<summary>Repository layout</summary>

```
project.yml            XcodeGen spec; Info.plist files are generated from it
Makefile  scripts/     build, lint, inspect, smoke, install and restore, icon generator
Mac/                   the greed-tun engine wrapper (C), config template, tests
Vendor/                hev-socks5-tunnel (git submodule)
.github/workflows/     CI
App/iOS  App/macOS     SwiftUI shells and asset catalogs
Packages/GreedKit/     protocol, proxy engine, phone kit, Mac link, greedctl, tests
docs/                  device test procedure, decision table, screenshots
```

</details>

Greed's own code is MIT, see [LICENSE](LICENSE). The tunnel engine is built from other people's code under its own licences: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
