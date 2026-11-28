# Changelog

What changed in each release. Versions start at 1.0: a small update adds 0.0.1, a medium one 0.1, a major one 1.0. Each release on GitHub carries its section of this file.

## 1.1.1

A small update. Hotspot access starts on, and both apps have new bundle IDs.

### iPhone app

- Hotspot access is on from the first launch. If this updates a Greed already on the phone, a switch you saved is kept.
- The bundle ID is now `id.shen.greed`. It was `app.greed.ios`. If your signer keeps that ID, iOS installs this as a new app beside the old one, with fresh settings. Delete the old Greed first, or the two fight over the port.

### Mac app

- The bundle ID is now `id.shen.greed.mac`. It was `app.greed.mac`. Your settings are carried over on first launch.

## 1.1

The token and the pairing are gone. The phone's hotspot is the only network the fallback is for, and a token was more than that needs. Both apps need to be 1.1 for the hotspot link. The USB cable works between any two versions, so you can update them one at a time.

### iPhone app

- Security has one switch, Hotspot access, in place of Off, Token and Open. It is off until you turn it on, and it stays where you leave it. The one-hour timer on Open is gone.
- "Rotate token" and the "Open LAN access?" question are gone.
- With Hotspot access on, any device on the phone's hotspot can use the phone's data and read unencrypted traffic. There is no token, no password and no encryption on that link.
- The phone refuses a device that reaches it over a Wi-Fi network the phone has joined, and counts it as "on the same Wi-Fi, not the hotspot". When it cannot tell, it lets the device in, so the hotspot is not cut off.
- A device on the hotspot gets the same connection limits as the cable.
- Over the hotspot only the ping, status and time checks answer. Logs, the export, the settings and the self-test need the cable.
- A setting of Token from 1.0 becomes Hotspot access on. The old token is deleted from the phone on first launch, and the phone keeps its identity.

### Mac app

- "LAN fallback" is now "Hotspot fallback", and the headline "On · LAN" is now "On · Hotspot". Your setting is kept.
- There is no pairing and no "Forget pairing". The Mac deletes the old pairing file on launch.
- The Mac does not dial addresses the phone lists on its own Wi-Fi, and Diagnostics now says "Link and hotspot" where it said "Link and LAN".
- Diagnostics shows the phone's Hotspot access as On or Off instead of "Paired". If fallback is on and the phone's switch is off, the note says "Hotspot access is off on the iPhone."

## 1.0.1

A small update to the Mac app. The iPhone app is unchanged apart from its version number.

- The Mac app no longer shows "Starting" or "Looking for iPhone", and nothing in it is yellow. Turning Greed on reads "On" at once.
- Until the iPhone has answered, the icon is hollow and grey, like Off. It fills in and turns green when the iPhone answers, or shows the problem if it does not.
- Switching to System or Tunnel no longer replaces the status with "Starting". The spinner on the mode's button shows that the switch is under way.
- An iPhone that takes the connection and then says nothing is now reported as "iPhone not answering". Before, it could be reported as "Greed not running" instead.

## 1.0

The first release.

Greed is two apps. One runs a proxy on the iPhone. The other sits in the Mac's menu bar and sends the Mac's traffic to it, so the phone opens every connection itself over cellular. Personal Hotspot is not needed.

### iPhone app

- One screen: Start, Stop, On or Off, and a line with the current speed. Tapping Start goes straight to On.
- Speaks SOCKS5, SOCKS4/4a, HTTP CONNECT and plain HTTP on port 41080. UDP is not carried, so apps that try QUIC fall back to TCP.
- Holds every connection it opens to cellular.
- Refuses loopback and private addresses as destinations unless you turn that off.
- Answers over the USB cable as it is. Over Wi-Fi or the phone's hotspot it answers only after you turn LAN access on. Set to Token, it answers only a Mac that got the phone's token over the cable.
- Details, Security, Lab and Diagnostics are behind the menu button.

### Mac app

- A menu bar app with three modes. Direct is a local proxy on `127.0.0.1:47080` and changes nothing on the Mac. System sets the system proxy. Tunnel raises a tunnel interface, so apps need no proxy setting. System and Tunnel need the root helper, which is installed once.
- Uses the USB cable first and falls back to Wi-Fi when the Mac and the phone are on the same network.
- A kill switch, on by default, is meant to stop traffic in System and Tunnel modes while the phone is unavailable.
- When something is wrong, the popover names the fix in a few words.
- Checks the link again at once when the Mac changes network.

### Changed since the builds before 1.0

- The phone's main screen no longer shows "Starting" in orange after Start is tapped, and nothing on it moves when it turns on.
- The app icon is an emerald.
- The phone gives the real reason when its listener cannot start, instead of "listener cancelled by the system", and tries again sooner.
- The Mac says "iPhone not on this network" when it has left the phone's network, instead of "iPhone not answering", and repeats a first missed Wi-Fi check quickly.
- A refused or reset LAN token is reported as refused however the connection ends, instead of "could not reach the phone".

### Known limits

- The IPA is unsigned on purpose. Re-sign it yourself and install it.
- The Mac app is for Apple Silicon and is ad-hoc signed. macOS blocks the first launch of a downloaded copy; the README has the command that allows it.
- It has been tested on one real iPhone and one Mac. Whether a carrier counts this traffic as tethering on a bill has not been measured. The README lists what was checked and what was not.
