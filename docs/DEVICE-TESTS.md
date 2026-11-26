# Device tests

One attended session of about 90 minutes, one overnight soak, and a next-day billing check. Everything below runs from a Terminal on the Mac with the iPhone on USB. Every command sits in its own code block so you can paste it as is.

What this settles, in order of importance:

1. **T3**: does your carrier treat traffic the phone originates for the Mac as ordinary on-device data, or does it throttle or count it as tethering? If the answer is bad, the project does not work on your plan, and nothing else matters.
2. **T2**: does a USB link from the Mac to a port inside the app work on your iOS version.
3. Everything else: NAT64, the cellular pin, keeping the app alive with the screen locked, load, the hotspot case.

Nothing here has been run on a real phone yet. Treat the thresholds as the plan's first guess and the failure notes as hypotheses to check, not as verdicts.

Terms used below: **the app** is Greed on the iPhone, **the forwarder** is the Mac side listening on `127.0.0.1:47080`, and **`greedctl`** is the command line tool in this repository.

## 0. Setup checklist

Do these once, in this order.

**Phone**

- [ ] Developer Mode is on (Settings > Privacy & Security > Developer Mode), needed for any re-signed app on iOS 16 and later.
- [ ] Low Power Mode is off.
- [ ] Wi-Fi is off (you turn it on for T5 only).
- [ ] Personal Hotspot is off (you turn it on for T8 only).
- [ ] Settings > Cellular > Greed: Cellular Data is on for the app.
- [ ] USB accessories are allowed while unlocked (Settings > Face ID & Passcode, Allow Access When Locked, Accessories). Locked-phone tests need this on or off as the test says; leave it as you found it and write down the setting.
- [ ] You launch Greed from the Home Screen, never from Xcode or a debugger. An attached debugger stops iOS from suspending the app, which makes every keepalive result meaningless.
- [ ] Greed has location permission set to While Using the App, and you have tapped Start in the app.

**Mac**

- [ ] You are in the repository and the tool is built:

```bash
cd Packages/GreedKit && swift build -c release --product greedctl
```

- [ ] Give the binary a short name for this Terminal window. Every later command uses it:

```bash
export GC="$PWD/.build/release/greedctl"
```

- [ ] The phone is plugged in, unlocked, and you tapped Trust. This lists it without printing the serial number:

```bash
"$GC" devices
```

Expect `devices: 1`. With `none attached`, fix the cable and the Trust prompt before anything else.

- [ ] Start the forwarder in a **second** Terminal window and leave it running. It prints the phone state every time it changes:

```bash
cd Packages/GreedKit && .build/release/greedctl forward
```

Wait for `ready`. The words you may see, and what to do:

| State | Meaning | Do this |
|---|---|---|
| `noDevice` | usbmuxd shows no usable device | cable, unlock, Trust |
| `lockedOrUntrusted` | a device is attached but will not talk | unlock it, tap Trust, wait a few seconds |
| `appNotListening` | the device is there, nothing listens on port 41080 | open Greed and tap Start |
| `phoneSuspended` | the connection is accepted and nobody answers: the app is suspended | bring Greed to the foreground. If this happens while it should be running, that is a T6 failure |
| `noCellular` | the app is serving but has no cellular path | check Cellular Data for Greed, airplane mode, signal |
| `hotspotActive` | works, but Personal Hotspot is on | expected only in T8 |
| `apiMismatch` | app and Mac tool speak different API versions | rebuild both from the same commit |
| `ready` | all good | continue |

Tip: from here on, put a label in the phone's log before each test, so the Mac and phone logs can be lined up later:

```bash
"$GC" mark "T0 start"
```

## T0. Signer check (before installing anything)

Run this on the IPA your re-signer gave back, before you install it. The second argument is optional; without it the newest `build/out/*-unsigned.ipa` is used as the reference.

```bash
scripts/inspect-signed-ipa.sh path/to/signed.ipa
```

| | |
|---|---|
| **Pass** | Exit code 0. `UIBackgroundModes` still lists `audio` and `location`, and every usage string survived. Note the profile expiry date it prints. |
| **If background modes are gone** | Do not install. Without `audio` and `location` only the foreground hold works, and the app turns those layers off by itself. Use another signer. |
| **If the bundle ID changed** | Expected; the app does not depend on it. |
| **If the profile expires within days** | The whole test plan has to fit before that date. |

## T1. Phone-only self-test

Fix problems here before any Mac test, because a phone-side bug makes every later number meaningless.

In the app, open Diagnostics and run the self-test. It checks the pinned egress path, the NAT64 result and the interface survey. Then pull the result from the Mac:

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
| **`phoneSuspended` / no bytes** | The app was suspended. Bring it to the foreground and retest. Repeats while it is in the foreground are a phone bug. |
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

If `iproxy` works and `greedctl` does not, the bug is in this repository's usbmux client. If both fail while `"$GC" devices` lists the phone, the USB link itself is the problem on this iOS version, and the plan's fallbacks (USB-Ethernet link-local, the shared Wi-Fi LAN listener) are the next things to try. Stop `iproxy` with Control-C when done.

## T3. Carrier speed with the hotspot off (the make-or-break test)

Preconditions: phone Wi-Fi off, Personal Hotspot off, the Mac is not connected to the phone in any other way, the phone is unlocked with Greed in the foreground, signal is decent (note the bars).

You need two large static files on **plain HTTP** from two unrelated hosts, each at least 150 MB. Use ordinary file hosts such as a Linux mirror or a vendor download server, not speed-test sites: speed-test hosts are exactly what a carrier may treat differently. Write `HOST1` and `HOST2` URLs down. The probe measures plain HTTP only.

Leg A is the phone downloading by itself over its pinned cellular path, which the app's self-test reports (if your build's self-test has no speed field, see below). Leg B is the Mac downloading through the proxy. Run them interleaved, A B A B, so a changing signal does not fool you.

Mac through the proxy, host 1, 15 seconds of warm-up and then a 60 second window. If the phone's self-test reports its own download speed, the probe runs leg A for you and compares:

```bash
"$GC" probe speed --url http://HOST1/bigfile --seconds 60 --warmup 15
```

If it says the phone-direct number is not available, read it off the app's self-test screen and pass it in (Mbit/s):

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

Also keep the numbers: they are the evidence for the T10 comparison tomorrow. Note the total megabytes moved in this test.

## T4. NAT64 and IPv4 literals

In the app, turn on Lab mode (Lab screen). Without it the probe can only test the current strategy.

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

This finds the cheapest combination of keepalive layers that keeps the proxy alive with the screen off. You toggle layers on the Lab screen of the app. Run each mode as below; every mode is a pair: set it up, then run the soak from the Mac. Between modes, bring the app to the foreground once.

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

## T7. Load

You need two URLs on a plain HTTP host: a file of at least 1 MiB (`SMALL`) and a large file (`BIG`) for the bulk run.

```bash
"$GC" probe load --url http://HOST1/smallfile --bulk-url http://HOST1/bigfile --connections 300 --bytes 1048576 --bulk-seconds 60 --min-mbps 50
```

This opens 300 transfers of 1 MiB each, 100 at a time, then runs one 60 second bulk transfer. Watch the phone for heat during the run; the thermal state and CPU are not in the control API, so read them off the phone.

Why 100 at a time: the phone refuses new handshakes beyond 128 in progress at once (the design's handshake cap). A burst of 300 simultaneous connects therefore produces refusals by design, which shows up as SOCKS reply `0x01` and a rising `refused` count. A real browser opens far fewer at once. If you want to see the cap, run with `--concurrency 300`, and expect failures.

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

Only the USB half of this test is possible in this build. Joining the Mac to the phone's hotspot network and using a LAN listener is not built yet, so skip that part.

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

## What to keep

Keep these files together and attach them to any bug report: `selftest-T1.json`, `greed-log-T1.jsonl`, every `soak-*.jsonl`, `survey-hotspot-*.json`, the Terminal output of each probe (add `--json` to any probe to get it machine-readable), and a one-line note for each test saying pass or fail with the carrier, iOS version, signal and the phone's location. A log export from the phone at the end:

```bash
"$GC" get export > greed-log-final.jsonl
```

Serial numbers are shortened in every `greedctl` output unless you pass `--full-udid`, so the files are safe to share. Public IP addresses in the self-test output are not.
