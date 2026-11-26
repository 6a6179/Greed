# Decisions

The result of each device test, filled in by hand after running [DEVICE-TESTS.md](DEVICE-TESTS.md). A first short session ran on 2026-11-26 (T2 and a cut-down T3, on app build `b5c556d`); the rows it did not touch are empty on purpose. Carrier, iOS version, signal and location were not recorded for that session. Write pass or fail, what you measured, and the carrier, iOS version, signal and location. The evidence files go with it (see "What to keep" in DEVICE-TESTS.md).

## Risks

| Risk | Question | Settled by | Result |
|---|---|---|---|
| R1 | Does the carrier count proxied traffic as ordinary on-device data? | T3, T10 | Speed: yes, with one exception. Through the proxy with the hotspot off, plain HTTP ran at 92 to 97 Mbit/s and HTTPS at about 82 Mbit/s, against a 0.6 Mbit/s hotspot throttle. The exception: a plain HTTP request that carries a desktop Safari `User-Agent` is held to 0.57 Mbit/s. Billing (T10) is not checked. |
| R2 | Can usbmux reach a port inside a sideloaded app on this iOS version? | T2 | Yes. |
| R3 | Which cellular context does a pinned connection use with the hotspot on? | T5, T8 | |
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
| T6 | Keepalive ladder | | | |
| T7 | Load | | | |
| T8 | Hotspot on | | | |
| T9 | Overnight soak | | | |
| T10 | Billing check | | | |
| T11 | Install the helper | | | |
| T12 | System proxy mode | | | |
| T13 | Full tunnel mode | | | |
| T14 | LAN and hotspot (Mac side) | | | |
| Kill -9 matrix | The helper puts the network back when the app is killed in each mode | | | |
| Fresh rollback | The recovery commands, in order, bring the network back after a bad state | | | |

## Go or no-go

R1 decides whether the project works on your plan. Record the decision and the date here.

**2026-11-26: go on speed.** Traffic the phone re-originates is not held to the hotspot throttle, except plain HTTP that names a desktop browser in its `User-Agent`. HTTPS hides that header and ran at full speed. Still open: the billing check (T10), the full-length T3, and everything from T4 on.
