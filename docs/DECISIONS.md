# Decisions

The result of each device test, filled in by hand after running [DEVICE-TESTS.md](DEVICE-TESTS.md). Nothing has been run on a real phone yet, so every row is empty on purpose. Write pass or fail, what you measured, and the carrier, iOS version, signal and location. The evidence files go with it (see "What to keep" in DEVICE-TESTS.md).

## Risks

| Risk | Question | Settled by | Result |
|---|---|---|---|
| R1 | Does the carrier count proxied traffic as ordinary on-device data? | T3, T10 | |
| R2 | Can usbmux reach a port inside a sideloaded app on this iOS version? | T2 | |
| R3 | Which cellular context does a pinned connection use with the hotspot on? | T5, T8 | |
| R4 | Which keepalive layer survives a locked phone? | T6, T9 | |
| R5 | How does NAT64 treat IPv4 literals? | T4 | |

## Tests

| Test | What it checks | Pass or fail | Measured | Notes |
|---|---|---|---|---|
| T0 | Signer kept `UIBackgroundModes` and the usage strings | | | |
| T1 | Phone-only self-test | | | |
| T2 | USB link to a port inside the app | | | |
| T3 | Carrier speed, hotspot off | | | |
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
