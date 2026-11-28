# Device tests

One attended session of about 90 minutes, one overnight soak, and a next-day billing check. Everything below runs from a Terminal on the Mac with the iPhone on USB. Every command sits in its own code block so you can paste it as is.

What this settles, in order of importance:

1. **T3**: does your carrier treat traffic the phone originates for the Mac as ordinary on-device data, or does it throttle or count it as tethering? If the answer is bad, the project does not work on your plan, and nothing else matters.
2. **T2**: does a USB link from the Mac to a port inside the app work on your iOS version.
3. Everything else: NAT64, the cellular pin, keeping the app alive with the screen locked, load, the hotspot case.

Only T2 and cut-down runs of T3, T8 and the hotspot case of T14 have been run on a real phone so far (see [DECISIONS.md](DECISIONS.md)), and of Part 2 only a first install and a first Full tunnel run have happened with real root privileges. Treat the thresholds as the plan's first guess and the failure notes as hypotheses to check, not as verdicts.

Terms used below: **the app** is Greed on the iPhone, **the forwarder** is the Mac side listening on `127.0.0.1:47080`, and **`greedctl`** is the command line tool in this repository.

## 0. Setup checklist

Do these once, in this order.

**Phone**

- [ ] Developer Mode is on (Settings > Privacy & Security > Developer Mode), which iOS 16 and later ask for with most re-signed apps.
- [ ] Low Power Mode is off.
- [ ] Wi-Fi is off (you turn it on for T5 only).
- [ ] Personal Hotspot is off (you turn it on for T8 only).
- [ ] Settings > Cellular > Greed: Cellular Data is on for the app.
- [ ] USB accessories are allowed while unlocked (Settings > Face ID & Passcode, Allow Access When Locked, Accessories). Locked-phone tests need this on or off as the test says; leave it as you found it and write down the setting.
- [ ] You launch Greed from the Home Screen, never from Xcode or a debugger. An attached debugger stops iOS from suspending the app, which makes every keepalive result meaningless.
- [ ] Greed has location permission set to While Using the App, and you have tapped Start in the app.

**Mac**

- [ ] Open a Terminal in the repository root (the folder with `Makefile`) and build the tool there. Every command in this document that says `scripts/...` is run from that folder, so each new Terminal window starts with a `cd` to it. The parentheses keep this shell in the root:

```bash
(cd Packages/GreedKit && swift build -c release --product greedctl)
```

- [ ] Give the binary a short name for this Terminal window. Every later command uses it:

```bash
export GC="$PWD/Packages/GreedKit/.build/release/greedctl"
```

- [ ] The phone is plugged in, unlocked, and you tapped Trust. This lists it without printing the serial number:

```bash
"$GC" devices
```

Expect `devices: 1`. With `none attached`, fix the cable and the Trust prompt before anything else.

- [ ] Start the forwarder in a **second** Terminal window (`cd` to the repository root first) and leave it running. It prints the phone state every time it changes:

```bash
Packages/GreedKit/.build/release/greedctl forward
```

Wait for `ready`. A request made before the first state is printed is held for up to 5 seconds until the link is decided, then served or refused; it is not dropped. The words you may see, and what to do:

| State | Meaning | Do this |
|---|---|---|
| `noDevice` | usbmuxd shows no usable device | cable, unlock, Trust |
| `lockedOrUntrusted` | a device is attached but will not talk | unlock it, tap Trust, wait a few seconds |
| `appNotListening` | the device is there, nothing listens on port 41080 | open Greed and tap Start |
| `phoneSuspended` | the connection is accepted and nobody answers, or the Mac is still on the phone's network and nothing answers there: the app is suspended or the phone is locked (the Mac shows "iPhone not answering") | unlock the phone and bring Greed to the foreground. If the phone's own journal shows no suspension, the link is the problem, not the app. If this happens while Greed should be running, that is a T6 failure |
| `offNetwork` | the link over the network worked, and the Mac is no longer on a network where the phone answered (the Mac shows "iPhone not on this network"). A network that reuses the phone's address, a link-local or manually entered address, or an address that discovery's cap on candidates cut off, still reads `phoneSuspended` | join the phone's hotspot again, or plug in |
| `noCellular` | the app is serving but has no cellular path | check Cellular Data for Greed, airplane mode, signal |
| `hotspotActive` | works, but Personal Hotspot is on | expected only in T8 |
| `apiMismatch` | app and Mac tool speak different API versions | rebuild both from the same commit |
| `ready` | all good | continue |

Tip: from here on, put a label in the phone's log before each test, so the Mac and phone logs can be lined up later:

```bash
"$GC" mark "T0 start"
```

## T0. Signer check (before installing anything)

Run this on the IPA your re-signer gave back, before you install it. Give it the exact unsigned IPA you sent to the signer as the second argument (the one the CI built, if you downloaded that):

```bash
scripts/inspect-signed-ipa.sh path/to/signed.ipa path/to/the-unsigned.ipa
```

The second argument is optional only if you built the app yourself: without it the script uses the newest `build/out/*-unsigned.ipa`, and exits 2 with "no unsigned reference IPA" if `make ipa` was never run here. A reference from a different build adds noise to the Info.plist diff.

| | |
|---|---|
| **Pass** | Exit code 0. `UIBackgroundModes` still lists `audio` and `location`, and every usage string survived. Note the dates it prints. |
| **If background modes are gone** | Do not install. Without `audio` and `location` only the foreground hold works, and the app turns those layers off by itself. Use another signer. |
| **If the bundle ID changed** | Expected; the app does not depend on it. The unsigned IPA's own ID is `id.shen.greed` (`app.greed.ios` before 1.1.1). A phone install under a new ID is a separate app with fresh settings; delete the old one, because both want port 41080. |
| **Which date matters** | The app stops launching when the provisioning profile **or** the certificate that signed it expires, whichever is first, and the certificate can run out days before the profile. The script reads the signing certificate from the code signature, marks it in the profile's list ("signed this app") and prints a "first to expire" line; that date is the one that matters. The iPhone app and the Mac menu show the same date (the phone reports it as `signingExpiry`, with `profileExpiry` and `certificateExpiry` beside it), unless the profile lists another certificate that runs out sooner: the app cannot tell which certificate signed it, so it warns from the earliest one, and the script prints a note saying so. |
| **If the signing certificate is not one the profile lists** | Do not install it: iOS normally refuses an app like that. Ask the signer for a certificate and profile that belong together. |
| **If the earlier date is within days** | The whole test plan has to fit before that date. The script reports a problem when it is under 7 days away. The phone shows a line from 14 days out and a warning from 3 days out, and the Mac shows "Phone signature ends in N days" (in Diagnostics from 14 days out, in the menu from 3 days out). |

## T1. Phone-only self-test

Fix problems here before any Mac test, because a phone-side bug makes every later number meaningless.

In the app, open Details > Diagnostics and run the self-test. It checks the pinned egress path, the NAT64 result and the interface survey. Then pull the result from the Mac:

```bash
"$GC" selftest > selftest-T1.json
```

and the phone log:

```bash
"$GC" get export > greed-log-T1.jsonl
```

| | |
|---|---|
| **Pass** | The self-test completes, `selftest-T1.json` is valid JSON, and the export is non-empty. |
| **Fail** | A phone-side bug. Stop and report it with the two files. |

## T2. Link: can the Mac reach a port inside the app over USB

```bash
"$GC" probe link --count 20
```

| | |
|---|---|
| **Pass** | `PASS`: 20 of 20 status requests answered, the slowest under 1000 ms. It also prints the app's full status; check `api 1`, the git SHA you expect, and `listener ready`. |
| **`appNotListening` / connection refused** | Greed is not running or has no listener on 41080. Tap Start. If it is running, read the Main screen for the listener state. |
| **`phoneSuspended` / no bytes** | The app was suspended, or the phone is locked and passes nothing over USB. Unlock it, bring Greed to the foreground and retest. Repeats while it is in the foreground are a phone bug. |
| **`offNetwork`** | The Mac left the network the phone was reached on. Join the phone's hotspot again, or use the cable. |
| **`muxError` / `lockedOrUntrusted`** | usbmuxd refuses the connection. Unlock the phone, accept Trust, try another cable or port. |
| **Everything fails** but `"$GC" devices` shows the phone | Compare with Apple's own tool in the next step before blaming the native client. |

Optional cross-check with the stock `iproxy` (only if you have libusbmuxd installed; it listens on loopback only). Run it in a third Terminal:

```bash
iproxy -s 127.0.0.1 47081:41080
```

Then, in the main Terminal:

```bash
curl -sS -H 'X-Greed: 1' http://127.0.0.1:47081/greed/v1/status
```

If `iproxy` works and `greedctl` does not, the bug is in this repository's usbmux client. If both fail while `"$GC" devices` lists the phone, the USB link itself is the problem on this iOS version, and the plan's fallbacks (USB-Ethernet link-local, the hotspot listener) are the next things to try. Stop `iproxy` with Control-C when done.

## T3. Carrier speed with the hotspot off (the make-or-break test)

Preconditions: phone Wi-Fi off, Personal Hotspot off, the Mac is not connected to the phone in any other way, the phone is unlocked with Greed in the foreground, signal is decent (note the bars).

You need two large static files on **plain HTTP** from two unrelated hosts, each at least 150 MB. Use ordinary file hosts such as a Linux mirror or a vendor download server, not speed-test sites: speed-test hosts are exactly what a carrier may treat differently. Write `HOST1` and `HOST2` URLs down. The probe measures plain HTTP only.

Leg A is the phone downloading by itself over its pinned cellular path. `probe speed` asks the phone for it through the self-test. Leg B is the Mac downloading through the proxy. Run them interleaved, A B A B, so a changing signal does not fool you.

Mac through the proxy, host 1, 15 seconds of warm-up and then a 60 second window. The probe first asks the phone to download up to 10 MB for at most 12 seconds over cellular (`--phone-bytes` and `--phone-seconds` change that), prints how much the phone moved, and compares:

```bash
"$GC" probe speed --url http://HOST1/bigfile --seconds 60 --warmup 15
```

That download counts against the phone's data plan, and it is from a speed-test host, which a carrier may treat differently from your two file hosts. Run it with the Mac idle: live Mac traffic shares the same link and makes the phone-direct number too low. If the phone stopped at the time limit, the line says so; the rate is still real.

If it says the phone-direct number is not available, the line says why. A phone app built before this feature, or a self-test that was already running without a speed test, has no speed result: update the phone app, or read the number off the app's Diagnostics screen (Details > Diagnostics, switch on "Speed test") and pass it in (Mbit/s):

```bash
"$GC" probe speed --url http://HOST1/bigfile --seconds 60 --warmup 15 --phone-mbps 40
```

Repeat the pair for host 2:

```bash
"$GC" probe speed --url http://HOST2/bigfile --seconds 60 --warmup 15
```

Then run host 1 and host 2 once more each, so each host has two B runs. Finally the user-agent check, on a plain HTTP file of about 50 MB. First as a desktop browser:

```bash
"$GC" probe speed --url http://HOST1/mediumfile --seconds 40 --warmup 10 --skip-selftest --user-agent "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
```

Then as an iPhone:

```bash
"$GC" probe speed --url http://HOST1/mediumfile --seconds 40 --warmup 10 --skip-selftest --user-agent "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
```

| | |
|---|---|
| **Pass** | On both hosts, B holds at least the larger of 3 Mbit/s and half of A, over the 60 s window after the 15 s warm-up. |
| **A is also near 0.6 Mbit/s** | The phone itself is limited (plan, signal, throttling after a data cap). Stop; this says nothing about the Mac path. |
| **B is near 0.6 Mbit/s while A is fast** | The carrier is classifying the traffic by content or fingerprint. There is no fix on the phone. This is the project-ending result: stop and write it down. (A server you own, reached through an encrypted phone-originated tunnel, is the only remedy and is not part of this build.) |
| **Only the desktop-UA run is slow** | The carrier is keying on the user agent of plain HTTP. HTTPS traffic would be unaffected. Note it. |

Also keep the numbers: they are the evidence for the T10 comparison tomorrow. Note the total megabytes moved in this test, including the phone's own download on every `probe speed` run that does not use `--skip-selftest` or `--phone-mbps` (the probe prints it).

## T4. NAT64 and IPv4 literals

In the app, turn on Lab mode (Details > Lab). Without it the probe can only test the current strategy.

```bash
"$GC" probe nat64
```

It connects through the proxy to the literal addresses `1.1.1.1:443` and `8.8.8.8:443` once per strategy (`direct`, `pref64`, `gaiSynthesis`, `auto`) and restores your setting afterwards.

| | |
|---|---|
| **Pass** | At least one strategy connects within 3 s to both targets. |
| **`direct` fails but others pass** | The cellular network is IPv6-only with NAT64, as expected. Keep `auto`; it picks synthesis when the path has no IPv4. |
| **Only `auto` or `direct` pass** | Fine. Record which one. |
| **None pass** | Connections to IPv4 literals will fail on this network. Names still go through the phone's resolver, so ordinary browsing should be unaffected, but check it with one real site in T3's hosts. Report the failure; it fixes the default for `ipv4LiteralStrategy`. |

To set a strategy by hand later:

```bash
"$GC" config --ipv4-literal auto
```

## T5. Does the cellular pin hold while the phone is on Wi-Fi

Turn the phone's Wi-Fi **on** and join any network. Leave cellular on. In the app, run the self-test again. Then:

```bash
"$GC" probe pin
```

The probe checks automatically that the egress policy is not `systemDefault`, that the cellular path is satisfied, and that the interface survey shows a cellular interface that is up. It then prints the self-test fields so you can do the part only you can judge: the public IP seen on the default route and the one seen on the pinned path.

| | |
|---|---|
| **Pass** | The automatic checks pass **and** the pinned path's public IP is the cellular IP (not the Wi-Fi network's), with the interface type reported as cellular. |
| **Pinned IP equals the Wi-Fi IP** | The pin leaks. Try the other policy and repeat: |

```bash
"$GC" config --egress wifiProhibited
```

If neither policy keeps traffic off Wi-Fi, the rule becomes "turn the phone's Wi-Fi off", and the app must show that as a warning. Put the original policy back afterwards:

```bash
"$GC" config --egress cellularRequired
```

Turn the phone's Wi-Fi back off before T6.

## T6. Keepalive ladder (does the app survive a locked phone)

This finds the cheapest combination of keepalive layers that keeps the proxy alive with the screen off. You toggle layers in Details > Lab in the app. Run each mode as below; every mode is a pair: set it up, then run the soak from the Mac. Between modes, bring the app to the foreground once.

Optional: confirm the phone really is locked while the soak runs (replace `DEVICE` with the identifier from `xcrun devicectl list devices`):

```bash
xcrun devicectl device info lockState --device DEVICE
```

Modes (tick the layers in the app, lock the phone with the side button, then run the command):

- **K0, everything off, lock.** Expect the app to be suspended within about a minute. This proves the test can fail; if it never fails, something is keeping the app alive that you did not know about.

```bash
"$GC" soak 3m --interval 2 --out soak-K0.jsonl --min-ok 0
```

- **K1, silent audio and location on, lock.** Start a 1 Mbit/s-ish transfer for 10 minutes if you like, then idle. 20 minutes:

```bash
"$GC" soak 20m --interval 2 --out soak-K1.jsonl --min-ok 99
```

- **K2, from K1 turn location off, lock.** 30 minutes:

```bash
"$GC" soak 30m --interval 2 --out soak-K2.jsonl --min-ok 99
```

- **K3, location on, audio off, lock.** 30 minutes:

```bash
"$GC" soak 30m --interval 2 --out soak-K3.jsonl --min-ok 99
```

- **K4, foreground hold only (screen kept on, dimmed), phone face down.** 20 minutes:

```bash
"$GC" soak 20m --interval 2 --out soak-K4.jsonl --min-ok 99
```

After each mode, ask the phone what it saw:

```bash
"$GC" status
```

Read `suspensions` and the last gap.

| | |
|---|---|
| **Pass (per mode)** | The soak says `PASS` (at least 99% of probes ok) and the phone reports no heartbeat gap over 5 s (`suspensions 0`, or a last gap under 5 s). |
| **K0 passes** | The test cannot fail; something else keeps the app alive (a debugger, the screen did not lock, charging with an auto-lock exemption). Fix the setup and redo. |
| **K1 fails, K4 passes** | Background keepalive is not enough on this iOS version. Climb the ladder (location with its background activity session, audio, both, Always authorization) and keep the lowest rung that passes. If none does, the foreground hold is the only reliable mode. |
| **Phone reports no gap but the Mac's probes fail** | The USB link is the problem, not the app. Check the accessory setting from section 0. |
| **`phoneSuspended` right when the screen locks** | Expected for K0 and for any mode that does not work. |
| **"The iPhone is not answering" but the phone reports no gap** | The USB link is silent while the phone is locked, not the app. With Hotspot fallback on, Hotspot access on (the default; Details > Security) and the Mac on the phone's hotspot, the Mac keeps using the hotspot and says so in a note; the USB cable is probed again every 15 s, or at once on a plug, unplug or wake. |

## T7. Load

You need two URLs on a plain HTTP host: a file of at least 1 MiB (`SMALL`) and a large file (`BIG`) for the bulk run.

```bash
"$GC" probe load --url http://HOST1/smallfile --bulk-url http://HOST1/bigfile --connections 300 --bytes 1048576 --bulk-seconds 60 --min-mbps 50
```

This opens 300 transfers of 1 MiB each, 100 at a time, then runs one 60 second bulk transfer. Watch the phone for heat during the run; the thermal state and CPU are not in the control API, so read them off the phone.

Why 100 at a time: the phone refuses new handshakes beyond 128 in progress at once (the design's handshake cap). A burst of 300 simultaneous connects therefore produces refusals by design, which shows up as SOCKS reply `0x01` and a rising `refused` count.

The `refused` count includes every reason, not only the handshake cap. To see why, run `"$GC" status` (the `refused by` line), open Details > Diagnostics on the phone (Refused), or open the ··· menu > Diagnostics on the Mac. The reasons are `too many at once` (this cap), `went quiet before asking for anything` (a connection that opened and said nothing), `blocked destination` (with what kind of address), `Hotspot access is off`, `on the same Wi-Fi, not the hotspot` and a few more. The counts are totals since the phone app started and start again at zero when it restarts. A phone app built before this feature reports only the total, and `status` says so. A real browser opens far fewer at once. If you want to see the cap, run with `--concurrency 300`, and expect failures.

| | |
|---|---|
| **Pass** | At least 99% of the 300 short transfers succeed, bulk is at least 50 Mbit/s or 0.7 of the phone-direct rate, and the phone's thermal state stays below serious. |
| **Many failures with `0x01`** | The phone is over its caps; the refused counter in the output shows it. Lower the session cap in the app and plan stream multiplexing for the next build. |
| **Bulk slow but the short transfers pass** | Compare with T3's rate for the same host. If it matches T3, the link is not the limit. |
| **The phone gets hot or the app is killed** | Record the time (`"$GC" mark`) and the iOS crash log, see T9. |

## T8. Hotspot on (run this last, so T3 stays clean)

First record the survey with the hotspot still **off**:

```bash
"$GC" get survey > survey-hotspot-off.json
```

Now turn Personal Hotspot **on** in iOS settings. Nothing needs to connect to it. Record the survey again:

```bash
"$GC" get survey > survey-hotspot-on.json
```

Compare the two files by eye or with `diff`. The app should now warn about the hotspot, and `status` shows it:

```bash
"$GC" status
```

Repeat the speed test with the hotspot on:

```bash
"$GC" probe speed --url http://HOST1/bigfile --seconds 60 --warmup 15
```

Then turn the hotspot off and repeat it once more.

| | |
|---|---|
| **Pass** | The egress interface and address prefix are unchanged by the hotspot, and the speed with the hotspot on is at least half of T3's. |
| **Egress interface or speed changes** | With the hotspot on, the pinned connection moved to another cellular context. Try the other egress policies (`config --egress cellularInterface`, then `systemDefault`) and repeat. If none holds, the rule becomes "the hotspot must be off", with a warning when it is on. |

This test covers the hotspot's effect on the cellular pin over USB. Joining the Mac to the phone's hotspot network, the hotspot link and the bypass counter are T14.

## T9. Overnight soak

Winning keepalive configuration from T6, phone locked, charging, Greed in the background. Keep the Mac plugged in: the tool asks macOS not to idle-sleep, but a closed lid still sleeps it. Start it in the evening:

```bash
"$GC" soak 8h --interval 2 --out soak-night.jsonl --min-ok 99.5
```

In the morning read the summary it printed. Then the phone side:

```bash
"$GC" status
```

| | |
|---|---|
| **Pass** | At least 99.5% of probes ok over 8 h, and no failure run you cannot explain. |
| **Fail** | Find out whether the app was killed or suspended. Pull the phone's crash logs (replace `DEVICE`; this only reads): |

```bash
xcrun devicectl device copy from --device DEVICE --domain-type systemCrashLogs --source / --destination ./phone-crash-logs
```

A `JetsamEvent` file means iOS killed the app for memory, not a suspension. If it is suspension, go back down the T6 ladder one rung. Each line of `soak-night.jsonl` is one probe with its time and outcome (`ok`, `refused`, `acceptedSilent`, `muxError`, `noDevice`), so the failure times are in the file.

## T10. Billing check (next day)

This is the carrier's verdict on T3, and it is the real test of whether the traffic counts as hotspot data.

1. Open your carrier's account page or app and read the **hotspot/tethering** usage counter and the total data counter for the day of the test.
2. On the phone, open Settings > Cellular and read the usage next to **Greed** and next to **Personal Hotspot**.
3. Add up the megabytes you moved through the proxy in T3, T7 and the soaks (the `bytesUp`/`bytesDown` numbers from `"$GC" status` give the app's own total).

```bash
"$GC" status
```

| | |
|---|---|
| **Pass** | The carrier's hotspot counter rose by less than 5% of the proxied bytes, and Greed's own entry under Settings > Cellular grew by roughly the proxied amount. |
| **Hotspot counter rose by about the proxied amount** | The carrier counts this as tethering. Treat it as a T3 failure even if the speed passed. |
| **Carrier counters lag** | Some carriers update usage only after a day or two. Check again before concluding. |

## Part 2: helper, system proxy, full tunnel, LAN

Nothing in this part has run on a real Mac with the helper installed. The helper, the tunnel engine and the LAN leg were built and tested without root: every privileged step ran only against recording fakes, and a `greedd --dry-run` on a scratch socket. So the expected output below is what the code is written to print, and the failure notes are hypotheses. The first run of T11 to T13 is also the first time the privileged code runs at all, so read what each step changes before you paste it.

Terms: **the helper** is `greedd`, the root LaunchDaemon (label `app.greed.helper`). **greed-tun** is the tunnel engine it starts. The helper restores your network by itself when the app or `greedctl` that asked for a mode goes away, which is what the `kill -9` rows below check. Every `greedctl` verb here takes `--helper-socket PATH` (or env `GREED_HELPER_SOCKET`) to talk to a dry-run helper instead of the installed one.

Run T11 to T13 with the phone on USB, the app serving, and `"$GC" status` healthy. Before anything else, take a baseline of the Mac's network state. It is read only and it is what `verify-clean` compares against:

```bash
"$GC" verify-clean --save ~/greed-baseline.json
```

Expect `saved the network state ... (mode 600)` and `0 Greed key(s)`. With a VPN or Tailscale running, write down which one; T13 has a row for it.

### T11. Install the helper and check it

Build the app (`make mac`), or unpack the zip it produces, and point `APP` at the resulting `Greed.app`:

```bash
export APP="/full/path/to/Greed.app"
```

Installing is the one step that needs your password. Read what it will do first with the dry run, which changes nothing and needs no password:

```bash
sh scripts/install-helper.sh --dry-run "$APP/Contents/Helpers" "$(id -u)"
```

When the printed actions look right, run the real install from Terminal:

```bash
sudo sh scripts/install-helper.sh "$APP/Contents/Helpers" "$(id -u)"
```

The in-app "Install…" (the ··· menu > Helper…) does the same but passes the SHA-256 of `greedd` and `greed-tun` that `make mac` compiled into the app, and the script text itself, so root never runs anything from the bundle that the build did not vouch for. From Terminal you can pin them yourself (`--sha256 greedd=<hex> --sha256 greed-tun=<hex>`, both or neither); without pins the script says so and continues.

Before and after the install, record the mode of the shared tools directory. It must not change (it is normally `drwxr-xr-t`):

```bash
ls -ld /Library/PrivilegedHelperTools
```

Then, with no sudo:

```bash
"$GC" helper status
```

| | |
|---|---|
| **Pass** | `installed      yes, version 1.0.0`, `connection     reachable, helper 1.0.0`, `mode           off`, `journal        none`, `conflicts      none`. Exit status 0. |
| **`NOT REACHABLE: no socket`** | launchd did not create the socket. Check `sudo launchctl print system/app.greed.helper` and `/var/log/app.greed.helper.log`. Whether an ad-hoc signed legacy LaunchDaemon bootstraps without extra approval on macOS 26 is not verified. System Settings > General > Login Items & Extensions may show a prompt to allow it. |
| **`REFUSED: ... unauthorized`** | The uid you installed for is not the user running `greedctl`. Reinstall with `$(id -u)` as the second argument. |
| **`installed      partly`** | Some files are missing. `sh scripts/uninstall-helper.sh --dry-run`, then run it without `--dry-run` under sudo to clean up, then install again. |

### T12. System proxy mode

This writes your Network preferences (HTTP, HTTPS and SOCKS proxy on every enabled non-VPN service) through the helper and puts them back. It needs the forwarder to be listening, which `greedctl proxy on` starts itself. Keep this Terminal open; Ctrl-C ends it and restores:

```bash
"$GC" proxy on --bypass '*.corp.example'
```

The command stays in the foreground. In a second Terminal:

```bash
scutil --proxy
```

```bash
curl -sS --max-time 20 https://example.com/ -o /dev/null -w '%{http_code}\n'
```

System proxy mode is written once, to the services that are enabled when you turn it on. A service that appears later (a USB Ethernet adapter you plug in, a new Wi-Fi service, the phone's own hotspot service) is not given the proxy, and its traffic goes out direct. To see this, plug in a second interface while the proxy is on and run `scutil --proxy`: the new service is not listed. Turn the mode off and on again to cover it.

A `"$GC" helper status` from the second Terminal is expected to say `REFUSED: ... busy`, because the first Terminal holds the helper. That is by design (one client at a time). `scutil --proxy` should show `HTTPProxy : 127.0.0.1`, `HTTPPort : 47080` (or the next free port, which `proxy on` prints), the same for HTTPS and SOCKS, and `ExceptionsList` including `*.corp.example`. `curl` should return 200 and show up in the phone's session count (`"$GC" status`).

Now press Ctrl-C in the first Terminal. It prints `proxy is down: proxy restored on <your services>`. Check:

```bash
"$GC" verify-clean --check ~/greed-baseline.json
```

| | |
|---|---|
| **Pass** | `CLEAN: proxy, DNS, routes and Greed keys match ...`, exit 0. Every service's proxy settings are what they were. |
| **`proxy: left alone because you changed them`** | You edited a proxy in System Settings while Greed's were on. Greed does not overwrite your edit; it says so. Expected. |
| **`system proxy settings changed` after Ctrl-C** | The restore did not put the original back. Run `"$GC" helper restore` and look at its `restore` line. If the proxy is still on, `sudo sh scripts/greed-restore.sh` switches Greed's proxies off with plain `networksetup`. Record `scutil --proxy` before and after. |
| **`proxy did not start: no-primary-service`** | The Mac has no network service at all (no Wi-Fi, no Ethernet). Expected: the app then offers Full tunnel instead. |
| **`bad-params: bypass entry`** | A bypass entry was `*`, `*.*`, a `/0` prefix, or anything made only of `*` and `.`. Expected. |

### T13. Full tunnel mode

This creates a `utun` interface, adds routes and a fabricated primary network service with DNS `198.18.0.2`, and starts `greed-tun`. Everything it adds vanishes when it is torn down. Note what else is running first: Tailscale or any VPN on this Mac can win the default route, and the helper refuses to start rather than pretend:

```bash
"$GC" tunnel up
```

In a second Terminal, while it runs:

```bash
curl -sS --max-time 20 https://example.com/ -o /dev/null -w '%{http_code}\n'
```

```bash
scutil --dns | head -20
```

```bash
netstat -rn -f inet | head -12
```

```bash
dscacheutil -q host -a name example.com
```

| | |
|---|---|
| **Pass** | `tunnel is up` with `verification   primary service ours, first resolver ours, public route uses the tunnel`. `curl` returns 200 with no proxy settings anywhere, `scutil --dns` lists `198.18.0.2` first, `netstat` shows `0/1` and `128.0/1` via a `utun`, and `dscacheutil` answers with a `198.19.x.y` address (the tunnel's fake-IP pool; the real name is resolved on the phone). |
| **`conflict: foreign-default-route ... (Tailscale)`** | Another `utun` owns the default route. The helper refused and changed nothing. Turn that VPN off, or use System proxy mode. Expected on this Mac if Tailscale is running. |
| **`verification: ... NOT ours` or `does NOT use the tunnel`** | The tunnel came up but the system did not follow it. The helper tore it down. Record the three verification lines and `scutil --dns`. This is the check that the fabricated service really becomes primary, which is the least certain assumption in the design. |
| **Apps hang with the phone locked** | Expected: the tunnel fails closed while the app is alive (kill switch). Ctrl-C restores. |
| **UDP, QUIC or a non-mapped DNS resolver fail** | Expected. Only TCP and DNS to `198.18.0.2` are carried. Browsers fall back from QUIC to TCP after a delay. |

Ctrl-C the first Terminal. It prints `tunnel is down: tunnel torn down`. Then:

```bash
"$GC" verify-clean --check ~/greed-baseline.json
```

Expect `CLEAN`. If it lists `route added`, `DNS resolver configuration changed` or `Greed dynamic-store key present`, run `"$GC" helper restore` (it sweeps stale Greed keys) and check again; keep the first output.

To run the whole up, down, compare cycle in one command, which is also a fast regression check after any change:

```bash
"$GC" verify-clean --cycle tunnel --settle 3
```

```bash
"$GC" verify-clean --cycle proxy --settle 3
```

### The `kill -9` matrix (the dead-man switch)

Helper log: a failed request writes one line, `request <verb> failed: <detail>`, and every `tunnel down` line ends with its cause in parentheses, for example `tunnel down (requested)`. When a step of tunnel start fails, the detail and the cause are both `step failed: <step name>: <code>`, for example `request tunnel.up failed: step failed: DNS readiness: backend-failure` and `tunnel down (step failed: DNS readiness: backend-failure)`. The step names are `stale-state sweep`, `open utun`, `configure interface`, `start engine`, `send engine config`, `add routes`, `DNS readiness` and `publish service key`. A failed verification logs `tunnel down (verification failed)` and `request tunnel.up failed: verify-failed`. A conflict logs `request tunnel.up failed: conflict (utun29)`, with the interface name only when it is a utun. Error text is never logged, because it can name network services. The DNS readiness step asks up to three times, 2 s each, before it fails. The log file is cut back to its newest 256 KiB when it passes 1 MiB. This needs the updated helper (Update… in the Helper window, from the ··· menu > Helper…). The Mac app also logs failed starts and helper install failures to the unified log (subsystem `id.shen.greed.mac`, category `mode`): the notice id and severity are public and the text is private, so `log show` prints it as `<private>`. The full text of the last 20 problems is in memory only: the Recent problems list in the Diagnostics window (newest first, with the time) and the `failures` list of the state dump.

The claim is that however the app or the helper dies, the Mac's network comes back. Run each row, then run `verify-clean --check` and `helper status`. Keep the output of every row.

For rows 1 to 4, start the mode in one Terminal (`"$GC" tunnel up` or `"$GC" proxy on`), and in a second Terminal find the process:

```bash
pgrep -fl 'greedctl (tunnel|proxy)'
```

| # | What you do | Expected | What to record if not |
|---|---|---|---|
| 1 | Tunnel up. `kill -9 <pid of greedctl>` | Within about a second: tunnel gone. `"$GC" helper status` shows `last restore   client-disconnected ... (the helper did this on its own)  tunnel torn down`. `verify-clean --check` is `CLEAN`. | `netstat -rn`, `scutil --dns`, `sudo tail -50 /var/log/app.greed.helper.log` |
| 2 | Proxy on. `kill -9 <pid>` | Proxy settings back. `last restore   client-disconnected ... proxy restored on ...`. | `scutil --proxy`; `sudo sh scripts/greed-restore.sh` brings it back by hand |
| 3 | Tunnel up. `kill -STOP <pid>` and wait 70 seconds, then `kill -CONT <pid>` | The helper restores on its own after 60 seconds without a ping (`last restore   ping-timeout`). The app, once resumed, shows that reason. | How long it took; whether App Nap or sleep was involved |
| 4 | Tunnel up. Close the lid for 30 seconds, open it | The tunnel stays up across sleep and the link is re-checked on wake. A `curl` to `https://example.com/` works within a few seconds of waking. | How long the first `curl` after wake took, and whether the phone showed a suspension in `"$GC" status` |
| 5 | Tunnel up. `sudo kill -9 $(pgrep -f app.greed.greedd)` | The engine stops when the helper dies (its stdin closes). The interface, routes and DNS entries go with it. Traffic uses the normal network. launchd restarts the helper at the next connection and sweeps stale state. | `ifconfig -l`, `netstat -rn`, `scutil --dns` |
| 6 | Proxy on. `sudo kill -9 $(pgrep -f app.greed.greedd)` | Settings stay, because the helper is gone and cannot write. This is the documented fail-closed case: the proxy points at a forwarder that may be gone. Run `"$GC" helper restore` (it starts the helper again, which replays its journal), or `sudo sh scripts/greed-restore.sh`. | Whether the journal replay restored the original settings |
| 7 | Tunnel up. `sudo kill -TERM $(pgrep -f app.greed.greedd)` | Restores, then exits. | `last restore   sigterm` if it is still alive |

After every row:

```bash
"$GC" verify-clean --check ~/greed-baseline.json
```

### T14. LAN and hotspot (Mac side)

A USB cable that is attached but silent no longer blocks a working hotspot link: if the USB probe fails and the phone answers over the hotspot, the Mac uses the hotspot (`link` stays `lan` in the JSON, `usbSilent` is true in the snapshot, and `usbSilentDetail` says what the cable did). `forward` prints a `USB attached but not answering` line when that changes (and `USB is no longer silent` when it clears), and Diagnostics shows a `USB cable` row. One missed probe does not move the route to the silent cable; the hotspot keeps it until it has failed twice in a row. It uses USB again as soon as USB answers.

This is the fallback link: when the USB cable is out, the Mac reaches the phone over the phone's own hotspot. There is no pairing, token or password. With Hotspot access on, any device on the hotspot can use the phone's data, and nothing on this leg is encrypted, so anyone on the hotspot can read the traffic. The Mac does not check what answers as the phone: with Hotspot fallback on (the default) and no cable, it asks the default router's port on whatever network it is on, as a paired 1.0 Mac did, and trusts anything that answers `status` there. That router is already on the path of all the Mac's traffic, so a device pretending to be the phone gains nothing it does not have. The status it gives away to any device on the hotspot includes the app version, the bundle ID and the signing expiry dates. It is on by default and only the phone's own Details > Security screen can change it. The phone is meant to refuse a device on a Wi-Fi network the phone has joined, when it can tell: the device's link-local scope is the Wi-Fi interface, or its address is in the Wi-Fi's subnet, or the connection's path names only the Wi-Fi. A device that is on-link on another interface (the hotspot) is never refused by the path guess, and when the phone cannot tell it lets the device in. See the check at the end of this test; nothing here has run that on a real phone.

Hotspot access is on by default; check Details > Security > Hotspot access, where you can also turn it off. Over the hotspot the phone answers `ping`, `status` and `time` and nothing else; everything else (`survey`, `config`, `log`, `export`, `mark`, `selftest`) answers only over the cable. Both apps must be 1.1 for this link: a 1.0 phone or Mac cannot use the hotspot with a 1.1 one, while the cable works between any two versions.

The first time, macOS may ask whether Greed may find devices on your local network. Allow it for the app you are running (Terminal for `greedctl`).

With the cable in and the Mac on the phone's hotspot (so the phone's addresses are read over USB), run:

```bash
"$GC" lan probe
```

| | |
|---|---|
| **Pass** | The list of candidates is in this order: default routers the Mac already uses, then addresses the phone listed for itself over USB that share a subnet with a Mac interface, then manual entries. At least one line says `USABLE ... answered, instance ...`, and the last line says which the app would use. |
| **`rejected: the phone closed the connection without answering (Hotspot access is off ...)`** | The phone dropped the connection. Turn Details > Security > Hotspot access back on, on the phone (it is on by default), or the Mac is not on the phone's hotspot. |
| **`no candidates`** | The Mac has no interface on the phone's network. Try `--manual 192.168.x.y%en0`. |
| **`unreachable`** | The Mac cannot reach the address. Check that the Mac is on the phone's hotspot. |

The hotspot case is the one this leg is for. Turn Personal Hotspot on, join the Mac to the phone's network (System Settings > Wi-Fi), and unplug USB. Then:

```bash
"$GC" lan probe
```

On a hotspot the phone is the Mac's default router, so candidate 1 should be it, with `(default router)`. No address is built in, on either side; if the carrier or iOS changes the hotspot subnet, or the Mac reaches the phone only at its IPv6 link-local address, discovery follows. Addresses the phone lists on its own Wi-Fi (`en0`) are not dialled.

| | |
|---|---|
| **Pass** | The phone's hotspot router is listed first and is `USABLE`. |
| **Unusable on the hotspot** | The phone is not listening on the hotspot's bridge interface. The bind strategy (`wildcardNoCellular`) is meant to cover it; record the phone's `get survey` and `get status` output with the hotspot on. |

Then the bypass counter. Join the Mac to the hotspot while USB stays plugged in, which is what Instant Hotspot can do on its own, and run a download that does not use Greed:

```bash
curl -sS -o /dev/null --max-time 60 https://speed.cloudflare.com/__down?bytes=50000000
```

The link snapshot carries the warning and the counter: `warnings` and `lan.bypassedBytes`. `greedctl forward` prints it as JSON with `--json` when you ask it to watch for bypass (`--monitor-bypass`; add `--lan` to also use the hotspot as a fallback):

```bash
"$GC" forward --json --monitor-bypass --duration 90
```

Run the `curl` in another Terminal while that runs.

| | |
|---|---|
| **Pass** | `warnings` contains `hotspotActive`, and about 50 MB shows up as `bypassed` (within 15 to 20 percent; the counter measures the interface, not the process). |
| **Counter stays at 0** | Either the Mac's default router on that interface is not an address the phone lists for itself (the counter only watches interfaces it can tie to the phone), or the numbers are below the 8 KiB per-sample noise floor. Record `lan.hotspotInterfaces` and the phone's `get survey`. |
| **Counter counts Greed's own traffic** | Only possible on the hotspot link, where the subtraction uses a 1.15 overhead factor for headers. Record the ratio of `bypassedBytes` to the megabytes you moved. |

The last check is the refusal of a Wi-Fi network the phone has joined. Nothing in this repository could run it, so this is the first time it runs anywhere. Put the phone and the Mac on the same ordinary Wi-Fi network (not the phone's hotspot), check Hotspot access is on (Details > Security), and pull the cable. Then:

```bash
"$GC" lan probe --manual PHONE_WIFI_ADDRESS
```

Use the phone's address on that Wi-Fi (Settings > Wi-Fi > the network's info button).

| | |
|---|---|
| **Pass** | The probe says `rejected: the phone closed the connection without answering ...` and the Mac app gets no link (it stays on "USB silent" or "iPhone not answering", never "On · Hotspot"). On the phone, Details > Diagnostics > Refused counts `on the same Wi-Fi, not the hotspot`. |
| **Fail: the line is `USABLE`** | The phone let a device on a joined Wi-Fi network use it. The check lets a device in when it cannot tell, so the phone could not tell here. Record the phone's `get survey`, the iOS version and whether the Mac reached the phone by IPv4 or IPv6 link-local, and turn Hotspot access off on any network you do not trust. |
| **Fail the other way: refused on the hotspot** | The owner's own hotspot link was refused as the same Wi-Fi. Record the phone's `get survey` with the hotspot on; the rule must never block the hotspot. |

### Fresh rollback

If anything leaves the Mac in a state you do not like, in this order:

```bash
"$GC" helper restore
```

```bash
sudo sh scripts/greed-restore.sh --check
```

```bash
sudo sh scripts/uninstall-helper.sh
```

`uninstall-helper.sh` restores first, then removes the helper's files. `--check` only lists, it changes nothing. If the restore reports that it left a service alone (you or another tool changed that service's proxy settings after Greed set them), the script says so in a WARNING line and still removes the helper: check System Settings, Network, Proxies by hand.

If the helper's saved journal is damaged, the first restore that meets it sets it aside (as `journal.plist.unreadable` under `/Library/Application Support/Greed`) and reports an error, because the journal was the only record of your original proxy settings. Greed remembers that it did this. It then refuses to switch a mode on, or to finish a restore or an uninstall, while any service still has a proxy on 127.0.0.1 at one of Greed's ports (47080 to 47095); the message names the service and the port. Switch that proxy off by hand, or with `sudo sh scripts/greed-restore.sh PORT`, and run the command again: a plain `uninstall-helper.sh` then works. `sudo sh scripts/uninstall-helper.sh --force` skips the failed restore and removes the helper anyway. Either way the uninstall deletes the set-aside copies along with the helper's other files, so look at Network, Proxies afterwards. A journal written by a different version of Greed is left where it is, and the helper says so: the version that wrote it can still use it, and otherwise only `--force` gets past it.


## What to keep

Write each test's result in [docs/DECISIONS.md](DECISIONS.md), the decision table (one row per test, T0 to T14, then the kill -9 matrix and the fresh rollback, and the risks R1 to R5 the plan named). The files below are the evidence behind those rows.

Keep these files together and attach them to any bug report: `greed-baseline.json`, the output of every `kill -9` row, `selftest-T1.json`, `greed-log-T1.jsonl`, every `soak-*.jsonl`, `survey-hotspot-*.json`, the Terminal output of each probe (add `--json` to any probe to get it machine-readable), and a one-line note for each test saying pass or fail with the carrier, iOS version, signal and the phone's location. A log export from the phone at the end:

```bash
"$GC" get export > greed-log-final.jsonl
```

Serial numbers are shortened in every `greedctl` output unless you pass `--full-udid`, so the files are safe to share. Public IP addresses in the self-test output are not.
