# Decisions

The result of each device test, filled in by hand after running [DEVICE-TESTS.md](DEVICE-TESTS.md). A first short session ran on 2026-11-26 (T2 and cut-down runs of T3, T8 and the hotspot case of T14, on app build `1292e43`); the rows it did not touch are empty on purpose. Carrier, iOS version, signal and location were not recorded for that session. Write pass or fail, what you measured, and the carrier, iOS version, signal and location. The evidence files go with it (see "What to keep" in DEVICE-TESTS.md). Build hashes on this page name commits in this repository. The builds that were tested had the same source and showed different hashes, because the history was rewritten once before it was published.

## Risks

| Risk | Question | Settled by | Result |
|---|---|---|---|
| R1 | Does the carrier count proxied traffic as ordinary on-device data? | T3, T10 | Speed: yes, with one exception. Through the proxy with the hotspot off, plain HTTP ran at 92 to 97 Mbit/s and HTTPS at about 82 Mbit/s, against a 0.6 Mbit/s hotspot throttle. The exception: a plain HTTP request that carries a desktop Safari `User-Agent` is held to 0.57 Mbit/s. Billing (T10) is not checked. |
| R2 | Can usbmux reach a port inside a sideloaded app on this iOS version? | T2 | Yes. |
| R3 | Which cellular context does a pinned connection use with the hotspot on? | T5, T8 | With the hotspot on, pinned connections stayed on `pdp_ip0` and at full speed (T8). The phone-on-Wi-Fi case (T5) is not run. |
| R4 | Which keepalive layer survives a locked phone? | T6, T9 | |
| R5 | How does NAT64 treat IPv4 literals? | T4 | |

## Tests

| Test | What it checks | Pass or fail | Measured | Notes |
|---|---|---|---|---|
| T0 | Signer kept `UIBackgroundModes` and the usage strings | Not run as written | The running app reports background modes `audio,location` and a signing date | The inspect script's result was not recorded. The usage strings were not checked. |
| T1 | Phone-only self-test | | | The self-test answered when the speed probe called it, but it reports no download speed, so there is no phone-direct number. |
| T2 | USB link to a port inside the app | Pass | 20 of 20 status requests. usbmux connect median 3 ms, slowest 9 ms. Status request slowest 6 ms. | |
| T3 | Carrier speed, hotspot off | Pass, with one exception | Neutral agent, plain HTTP: host 1 96.8 Mbit/s (15 s window after 5 s warm-up), host 2 92.4 Mbit/s (25 s after 5 s). Desktop Safari agent, plain HTTP: 0.56 Mbit/s on host 1 and 0.57 Mbit/s on host 2. Neutral agent straight after a slow run: 48.2 Mbit/s (6 s after 3 s). HTTPS with the desktop agent: 81.8 Mbit/s averaged over 15 s from the first byte, 97 Mbit/s on the forwarder's meter at 10 s. | Cut down to save data: shorter windows than the procedure asks for, one run per host, no phone-direct leg, no iPhone-agent run. The same file with the desktop agent over the Mac's own Wi-Fi ran at 4.3 Mbit/s, so the slow runs are not the mirror's doing. About 715 MiB of phone data in all. |
| T4 | NAT64 and IPv4 literals | | | |
| T5 | Cellular pin holds while on Wi-Fi | | | |
| T6 | Keepalive ladder | | | Not run. Seen in passing: the app kept serving from the background for at least 16 minutes on USB power with the audio and location layers running. Whether the phone was locked was not recorded. |
| T7 | Load | | | |
| T8 | Hotspot on | Pass | Hotspot on, USB link: plain HTTP 77.2 Mbit/s (10 s window after 5 s warm-up), HTTPS 69.7 Mbit/s averaged over 8 s. Status still shows cellular on `pdp_ip0`. A download straight over the hotspot at the same time got 3.8 KB in 8 s. | Cut down: no surveys recorded, no repeat with the hotspot off afterwards, short windows. |
| T9 | Overnight soak | | | |
| T10 | Billing check | | | |
| T11 | Install the helper | Partly | Installed from the Mac app. The helper, the engine and both plists are root-owned in their three places, the socket belongs to the user, and the helper reports version 1.0.0. | The procedure's own checks were not run. |
| T12 | System proxy mode | | | |
| T13 | Full tunnel mode | Partly: it comes up and carries traffic | Over the LAN link on the phone's hotspot. The unscoped IPv4 default route is the tunnel interface, the first resolver is Greed's, names resolve into the fake range, and there is no unscoped IPv6 default. Plain `curl` with no proxy setting: 44.9 Mbit/s averaged over 10 s. Upload: 4.5 Mbit/s through the tunnel, 5.6 Mbit/s straight into the proxy port. A browser speed test: 78 down, 1.8 up. The Mac app's bypass figure stayed flat while about 1.5 GiB went through. | The first attempt to switch it on failed and the second, seconds later, worked; the reason was not captured, and the helper log does not record one. Not run: switching it off, the `kill -9` matrix, sleep and wake, and the USB-only case with the Mac's Wi-Fi off. |
| T14 | LAN and hotspot (Mac side) | Hotspot case: pass. The rest: not run. | Mac joined to the phone's hotspot, cable out: the Mac app switched to the LAN link by itself and showed ready. Plain HTTP 97.0 Mbit/s (12 s window after 5 s warm-up), HTTPS 88.9 Mbit/s averaged over 10 s. A download straight over the hotspot at the same time got 54 KB in 10 s. | The `lan probe` commands were not run; the Mac app paired by itself over USB. The Mac app showed the hotspot warning and a bypass count (6.1 MB), which was not checked against a known amount. The shared Wi-Fi case was not run. |
| Kill -9 matrix | The helper puts the network back when the app is killed in each mode | | | |
| Fresh rollback | The recovery commands, in order, bring the network back after a bad state | | | |

## Go or no-go

R1 decides whether the project works on your plan. Record the decision and the date here.

**2026-11-26: go on speed.** Traffic the phone re-originates is not held to the hotspot throttle, except plain HTTP that names a desktop browser in its `User-Agent`. HTTPS hides that header and ran at full speed. The same day it also worked with the cable out, over the phone's own hotspot (T8 and the hotspot case of T14). Still open: the billing check (T10), the full-length T3, T4 to T7, T9, and most of the root helper tests (a first Full tunnel run is in T13).

## Found while in use

**2026-11-26, Full tunnel over the phone's hotspot, app build `1292e43`.** Several times in half an hour the Mac lost the link and reported the phone as asleep, with the kill switch blocking traffic for a few seconds each time. The phone's own journal showed no suspension in almost three hours, most of it locked. The cause was a limit of 64 simultaneous connections for any client that is not on USB: the Mac had 59 to 67 connections open just before most of the drops, and the phone had refused about half of all connections it ever received. At the limit it also refused the Mac's health check, and the Mac took one refused check as a lost route and two as a phone that was gone.

Changed since, and not yet run on a phone: the paired Mac gets the full limit once it has answered the token challenge, a health check is answered even when the phone is full, one missed check over the LAN no longer drops the route, a LAN link takes three misses to count as lost, and a phone that answers that it is full is treated as serving. Check on the next session that the Mac holds past 64 connections with no drop, and read the refusal reasons the phone now reports.

**2026-11-26, later, phone build `c6a3955` with the same Mac build, Full tunnel over the hotspot.** Run on the real phone:

- The connection limit is gone for the paired Mac: with 120 slow downloads opened on top of normal use the phone carried 133 sessions, the link did not drop, and the status request was answered throughout.
- The phone's refusal reasons: almost all refusals are "not a valid proxy request". That is UDP: the tunnel engine hands each UDP flow to the phone as a request the phone does not support, and the phone turns it down so the application falls back to TCP. It works as designed and costs one refused connection per flow, several a second. The earlier note blamed the refusal count on the connection limit; that was wrong. The limit explains the dropped links, not the count.
- A second limit showed up: of the 120 connections opened in the same instant, 52 were refused as too many at once, because at most 64 connections from the LAN may be answering the token challenge at the same moment. The Mac forwarder now keeps at most 32 dials in flight (commit `3de8405`). Run against the phone afterwards: all 120 connections opened at once were served, the phone carried up to 179 sessions, and it refused none for capacity.
- Seen in the helper log during the swap, for the first time as root: System proxy went on for 8 services and all 8 were restored, and the tunnel was taken down on request and the network came back.
- A phone-side change that would have dropped the 64 allowance for the paired Mac was written and then dropped: with it, unrelated tests failed intermittently when the whole suite ran together, and the cause was not found.

**2026-11-26, later still, the helper replaced in place with Full tunnel on.** The installed helper was updated to the one built from `3de8405` while the tunnel was up. The helper log shows the old helper taking the tunnel down and restoring on SIGTERM, the new one serving 28 seconds later, and the tunnel back up 4 seconds after that. The installed files hash the same as the ones in the app, and the Helper window reads Installed. Nothing has failed since, so the new helper's failure logging and its repeated DNS check have not been exercised.
