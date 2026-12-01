# BoomboxBar

A small native macOS menu bar app for controlling a JBL Bluetooth speaker. I wrote it because the official JBL app is painful to use.

It talks to the speaker over JBL's private Bluetooth LE control channel, and to macOS for audio routing. There's no cloud, no account and no telemetry.

Made by [Crash0v3rr1d3](https://crash0v3rr1d3.com). Write-up: [I replaced the JBL app with a menu bar icon](https://crash0v3rr1d3.com/blog/boombox-bar/).

> Verified on a **JBL Boombox 3** (product ID `206D`). It will probably work on other JBL speakers that use the same legacy "AA" protocol with a 3-band EQ (Charge 5, Flip 6, Pulse 5, Xtreme 3, Boombox 2), but those are untested. Reports are welcome.

## Features

- **Battery in the menu bar:** live percentage, with ⚡ while charging.
- **Audio:** one-click connect/disconnect of the Bluetooth audio link. On connect the speaker becomes the Mac's sound output automatically. Includes a volume slider.
- **Equalizer:** switch between JBL Signature and Custom, with Bass / Mid / Treble sliders from −6 to +6.
- **Profiles:** one-click EQ presets (Flat, Bass Boost, Voice, Late Night, Outdoor, Bright). Save your own, and right-click to update or delete one.
- **Global shortcuts:**

  | Keys | Action |
  |---|---|
  | ⌃⌥B | Next profile |
  | ⌃⌥⇧B | Previous profile |
  | ⌃⌥S | JBL Signature ↔ Custom |
  | ⌃⌥C | Connect / disconnect audio |

- **Battery alerts:** a notification at 20% and when fully charged.
- **Restore previous output:** when the speaker disconnects, audio goes back to the output you used before (AirPods, headset and so on).
- **Open at login.**
- **Liquid Glass UI.**

## Requirements

- macOS 26 or later, Apple Silicon
- Xcode command line tools (`xcode-select --install`), which provide `swiftc`
- The speaker paired with the Mac in System Settings → Bluetooth

## Build and install

```sh
git clone https://github.com/Crash0verr1d3/boombox-bar.git
cd boombox-bar
./build.sh --install     # builds, ad-hoc signs, copies to ~/Applications and launches
```

On first launch, allow Bluetooth access (needed to talk to the speaker) and notifications (for battery alerts).

`./build.sh` without `--install` only builds, into `build/BoomboxBar.app`.

## Notes

- JBL reports battery in **10% steps**, so the percentage changes in jumps.
- The speaker seems to accept **one BLE control connection at a time**. While BoomboxBar is running, the JBL phone app may not be able to connect. Quit BoomboxBar if you need it.
- Not supported yet: auto-off, feedback tones and PartyBoost/Auracast. Their commands haven't been mapped for this model.

## Protocol

Control runs over a GATT service whose UUID decodes to the ASCII text "excelpoint.com":

| | UUID |
|---|---|
| Service | `65786365-6C70-6F69-6E74-2E636F6D0000` |
| Notify (speaker → app) | `65786365-6C70-6F69-6E74-2E636F6D0001` |
| Write (app → speaker) | `65786365-6C70-6F69-6E74-2E636F6D0002` |

A frame is `AA <cmd> <len> <payload>`. Commands `92 96 97 98 99` use a 2-byte big-endian length. Notifications can split a frame across packets, so reassemble them before parsing.

| Purpose | Send | Reply |
|---|---|---|
| Device info | `AA 11 00` | Several `AA 12` frames, each `00 <token> <value>`: `C1` name, `42` product ID, `43` colour, `44` battery (bit 7 = charging, low 7 bits = %), `48` MAC |
| Firmware | `AA 41 00` | `AA 42 04 <a> <b> <c> <d>` |
| Read EQ | `AA 6C 01 00` | `AA 6D <len> <count> <active> { <id> 03 01 <bass> 02 <mid> 03 <treble> }…` |
| Set custom EQ | `AA 6E 08 C1 03 01 <bass> 02 <mid> 03 <treble>` | `AA 00 02 6E 00` (also makes Custom active) |
| Select JBL Signature | `AA 6E 08 01 03 01 00 02 00 03 00` | Ack. The custom values are kept. |

Band values are signed bytes from −6 to +6. When notifications are enabled, the speaker replies with ATT error 10 but delivers them anyway.

## Credits

The protocol groundwork comes from [JBLControl](https://github.com/ffrafat/JBLControl) by ffrafat (MIT), which supports more JBL models. Check it out if yours isn't a Boombox.

## Disclaimer

This is an unofficial project, not affiliated with or endorsed by JBL or Harman International. JBL and Boombox are trademarks of Harman International Industries. Use it at your own risk.

## License

[MIT](LICENSE)
