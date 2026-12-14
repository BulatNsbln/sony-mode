# Sony Mode: listening mode switcher for Sony WH-1000XM6 on macOS

**For Sony WH-1000XM6 only.** It has not been tested with any other Sony
headphones (XM5, XM4, the WF series and so on) and most likely won't work with them.

<p align="center">
  <img src="docs/screenshot.png" width="352" alt="Sony Mode menu in the macOS menu bar: battery, listening mode and noise control">
</p>

## Download

1. Download `SonyMode.zip` from the latest release on the
   [Releases page](https://github.com/BulatNsbln/sony-mode/releases/latest).
2. Unzip it and move `SonyMode.app` to Applications.
3. Open it once. The app isn't signed with an Apple developer account, so macOS
   blocks the first launch:
   - macOS 15 and later: after the warning, go to System Settings → Privacy &
     Security, scroll down and click **Open Anyway** next to Sony Mode.
   - macOS 13 and 14: right-click the app, choose **Open**, then **Open** again.
4. The first time you switch something, allow Bluetooth access.

Prefer to build it yourself? See [Build from source](#build-from-source).

If the downloaded app doesn't work right for you (for example, a mode doesn't
switch), download the source code and build the app yourself as described in
[Build from source](#build-from-source). The ready-made build hasn't been
tested on every macOS version.

## What it is

The WH-1000XM6 have listening modes (Cinema, Background Music) and noise
cancelling settings, but Sony only lets you change them from the Sound Connect
app on your phone. There is no official app for the Mac.

Sony Mode is a small macOS menu bar app that switches these settings over
Bluetooth straight from your Mac, without picking up your phone.

The menu bar icon shows the current listening mode (note, cup, film) and the
battery level. The menu has:

- battery level and connection status (the values are read when you open the
  menu and update live while it stays open);
- listening mode: Standard ⌘1, Cinema ⌘2, Background Music ⌘3;
- noise control: Noise Cancelling ⌘4, Off ⌘5, Ambient Sound ⌘6;
- Ambient Sound settings: Focus on Voice (on or off) and Ambient Sound Level
  from 1 to 20, greyed out unless Ambient Sound is on;
- Quit ⌘Q.

Picking a mode or a setting doesn't close the menu: the tick moves to the new
choice, so you can switch several things in a row.

The app is in English and Russian. It follows the macOS system language:
Russian when Russian is first in System Settings → General → Language & Region,
English otherwise. The language is picked at launch, so restart the app after
changing it.

This is an unofficial project and is not affiliated with Sony.

## Living with the phone app

The app talks to the headphones over the same control channel as Sony Sound
Connect on your phone. The headphones give that channel to one app at a time,
even when they are connected to both the Mac and the phone via multipoint. So
when you switch something from the Mac, Sound Connect on the phone loses its
connection. To get it back, reopen Sound Connect or tap reconnect in it. Audio
keeps playing on both devices.

The app holds the channel only while its menu is open. When you click the menu
bar icon, the menu opens at once with the last known values and an "Updating…"
line, and within a couple of seconds the current mode, noise control and battery
fill in. While the menu stays open, the app keeps the channel and shows changes
made on the headphones or the phone right away. When the menu closes, the app
lets go of the channel. Picking an item opens the channel for that change only,
and the app reads everything back afterwards.

So Sound Connect on the phone is cut off only while the menu is open (and for
a second or two during a change). The app never talks to the headphones in the
background: not on launch and not when they connect.

## Requirements

- macOS 13 or later.
- To build from source: Command Line Tools (full Xcode is not needed). Check with `xcrun swiftc --version`.
  If the command is missing, run `xcode-select --install`.
- Headphones connected to the Mac over Bluetooth (with multipoint they can be
  connected to your iPhone at the same time).

## Build from source

```bash
git clone https://github.com/BulatNsbln/sony-mode.git
cd sony-mode
bash build.sh install
```

The script builds `build/SonyMode.app`, copies it to Applications and launches it.
Without `install` it only builds the app.

On the first switch macOS asks for Bluetooth access: allow it. If no prompt
appears, go to System Settings → Privacy & Security → Bluetooth and turn on
Sony Mode. macOS may ask again after a rebuild.

To start the app at login: System Settings → General → Login Items → "+" → SonyMode.

## Troubleshooting

- "WH-1000XM6 not found" or "paired with this Mac but not connected": the
  headphones aren't connected to the Mac. Connect them from the Bluetooth menu.
- "Couldn't open the Bluetooth channel" or "The headphones didn't respond": close
  Sound Connect on your phone and try again.
- "The headphones won't turn on … right now": listening modes are not available
  during a call, over LE Audio, and sometimes with the voice assistant on.
- No battery or noise control items: the headphones didn't report support for
  them. Check the log (see below).
- Detailed log: open Console and search for `SonyMode`. Lines with `[SonyMode]`
  show what was sent and what the headphones answered.

## Where the commands come from

Sony doesn't publish the protocol. The commands come from open source projects
that list the WH-1000XM6 as supported:

- SonyHeadphonesClient (mos9527, MIT License): https://github.com/mos9527/SonyHeadphonesClient
- BudsLink (maniacx): https://github.com/maniacx/BudsLink
- Open Sound Connect (rolottr, MIT License): https://github.com/rolottr/open-sound-connect

No code was copied from them, only the message formats:

- frame `3E | type, sequence, length, payload, checksum | 3C`, Bluetooth service `956c7b26-d49a-4ba8-b03f-b17d393cb6e2`;
- Cinema on: `E8 04 00`, off: `E8 04 01`;
- Background Music on: `E8 03 00 <room>`, off: `E8 03 01 <room>`;
- Standard = both modes off;
- before turning a mode on, the app asks the headphones whether it's available
  (`E2 <type>`), because turning on an unavailable mode can reboot them;
- battery: `22 00` or `22 08`, reply `23 <type> <percent> <charging>`;
- noise control on the XM6: `66 19` reads, `68 19 01 <on> <mode> <voice> <level> <auto> <sensitivity>`
  writes. The app reads the current values first and changes only what's needed.

## Releases

`.github/workflows/release.yml` builds the app on GitHub's macOS machines and
attaches `SonyMode.zip` to a release. It runs when a tag like `v1.0.1` is pushed,
or by hand from the Actions tab (Release → Run workflow, with the tag name).

## Files

- `Sources/Protocol.swift`: frames, checksum, commands (no macOS dependencies).
- `Sources/Headphones.swift`: Bluetooth connection (IOBluetooth, RFCOMM).
- `Sources/AppDelegate.swift`, `Sources/main.swift`: the menu bar menu.
- `Sources/MenuRowView.swift`: menu rows that switch a setting without closing the menu.
- `Sources/L10n.swift`: English or Russian text depending on the system language.
- `Resources/*.lproj`: the Bluetooth permission prompt in both languages.
- `Info.plist`, `build.sh`: building the .app without Xcode.

## License

MIT, see [LICENSE](LICENSE).
