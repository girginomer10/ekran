<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Ekran app icon">
</p>

<h1 align="center">Ekran</h1>

<p align="center">
  <strong>A native macOS menu bar app for managing displays.</strong><br>
  HiDPI on any monitor · hardware brightness over DDC/CI · virtual screens · Picture in Picture · presets, rules and a command line
</p>

<p align="center">
  <a href="https://github.com/girginomer10/ekran/releases/latest"><img src="https://img.shields.io/github/v/release/girginomer10/ekran?label=download&color=2ea043" alt="Download the latest release"></a>
  <a href="https://github.com/girginomer10/ekran/actions/workflows/build.yml"><img src="https://github.com/girginomer10/ekran/actions/workflows/build.yml/badge.svg" alt="Build status"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-111111?logo=apple&logoColor=white" alt="macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-F05138?logo=swift&logoColor=white" alt="Written in Swift">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-2f80ed" alt="MIT License"></a>
</p>

<table align="center">
  <tr>
    <td valign="top"><img src="docs/screenshots/menu-dark.png" width="300" alt="The Ekran menu: a display card with brightness, resolution, refresh rate and quick toggles"></td>
    <td valign="top">
      <img src="docs/screenshots/settings-displays-dark.png" width="470" alt="Settings: display overview and arrangement"><br>
      <img src="docs/screenshots/settings-brightness-dark.png" width="470" alt="Settings: combined brightness, software dimming and transitions">
    </td>
  </tr>
</table>

Ekran lives in the menu bar and gives every display the controls macOS leaves out: sharp HiDPI scaling on monitors that macOS renders at 1×, real hardware brightness for external monitors, extra virtual screens, hidden resolutions with a safety net, live Picture in Picture windows, and presets and rules that keep your setup the way you like it. Almost everything can also be scripted.

## Highlights

- **HiDPI on any display.** Pick a sharp "looks like" size on a monitor that macOS only renders at 1×. Ekran renders at 2× on a hidden helper screen that the monitor mirrors.
- **One brightness slider for everything.** DDC/CI hardware brightness for external monitors, native brightness for Apple displays, software dimming below the hardware minimum and XDR/HDR boost above it. The brightness keys work on external monitors too.
- **Contrast, volume, input and more** over DDC/CI, including any VCP code.
- **Resolutions, refresh rates and hidden modes,** with a "Keep this resolution?" countdown that reverts a mode you can't see.
- **Virtual screens** with custom sizes, aspect ratios and refresh rates.
- **Picture in Picture** windows of any display or of a single app window, and full-screen streaming of one display onto another.
- **Presets, rules and protection.** Save and restore a whole setup, react when a display connects or the Mac wakes, and undo changes macOS makes behind your back.
- **Scriptable** through the `ekran` command and `ekran://` URLs.

## Features

**Displays**
- Resolution and refresh-rate switching, including hidden and unsafe modes, favorites, an optional list of low-resolution duplicates, a resolution slider, VRR/ProMotion flags and "below the notch" modes on notched MacBook panels
- Risky modes are applied tentatively: a floating "Keep this resolution?" panel counts down 15 seconds and reverts unless you keep the mode, even when the changed display shows no picture (see [Safety](#safety))
- HiDPI on any display: the panel mirrors a helper virtual screen, which gives you selectable "looks like" sizes
- Display overrides (`scale-resolutions` plists) installed with administrator rights
- Rotation, main display, drag-and-drop arrangement, mirroring
- Soft disconnect and reconnect, with crash recovery and automatic reconnect on quit
- HDR toggle, reference presets, underscan
- Sidecar connect and disconnect
- Display identification overlay, detailed display info, and an EDID viewer with a parser (base block, CTA-861 and HDR metadata)

**Virtual screens**
- Any aspect ratio, maximum and default size, HiDPI, refresh rate, physical size, custom resolution lists and generated mode ladders
- Connect on launch; usable as a Picture in Picture or stream source

**Brightness and color**
- Hardware brightness over DDC/CI (IOAVService on Apple silicon, I2C on Intel): brightness, contrast, volume, mute, input source (with custom names), power mode, arbitrary VCP read and write, and the capabilities string
- Native brightness for built-in and Apple displays (DisplayServices)
- Software dimming with gamma tables or an overlay
- Combined brightness: one slider runs from deep software dimming up through the full hardware range
- XDR/HDR brightness boost on EDR-capable displays, as part of the same slider
- Brightness sync: any display (the built-in one by default) can lead, and every other display, or a chosen set, follows it
- An optional "All displays" slider in the menu
- Monitors that never answer DDC reads switch to software dimming automatically, unless you force Hardware for a write-only monitor
- Color adjustments: gamma, contrast, RGB gains, color temperature, black level and invert
- Per-display ICC color profiles

**Picture in Picture and streaming**
- Live PIP windows of any display or of a single app window, built on ScreenCaptureKit, with options for opacity, click-through, always on top, flip, rotate, crop, frame rate, cursor and all spaces. Window PIPs follow the window's size and title and close when it closes.
- Full-screen streaming of one display onto another, for example a virtual screen shown on a TV

**Input and automation**
- Brightness and volume media keys for external displays, with Ekran's own OSD (or the system OSD), fine steps (⌥⇧) and a choice of target display
- Global shortcuts for brightness, contrast, volume, XDR, HDR, PIP, HiDPI, resolution stepping or a fixed resolution, input source, DDC power mode, presets, blackout, rotation, stopping all mirroring or streams, restoring system colors, protection and more
- Presets that save and restore the whole configuration: modes, arrangement, mirroring, HiDPI, brightness, color and virtual screens
- Configuration protection: undoes changes macOS makes to resolution, rotation, HDR, color profile, main display, arrangement or mirroring
- Rules triggered by display connect or disconnect, wake, launch or the display count
- A command line tool and an `ekran://` URL scheme
- Launch at login, menu bar icon styles, per-display aliases, settings import and export

## Requirements

- macOS 14 Sonoma or later, on Apple silicon or Intel
- To build it yourself: Xcode 16.2 or later. Ekran is a Swift package, so there is no Xcode project to open.

## Install

### Download

1. Download **Ekran-x.y.z.zip** from the [latest release](https://github.com/girginomer10/ekran/releases/latest) and unzip it.
2. Move **Ekran.app** to your Applications folder.
3. Open it. Ekran isn't notarized by Apple, so macOS stops the first launch:
   - **macOS 15 or later:** open **System Settings › Privacy & Security**, scroll down to the message about Ekran, click **Open Anyway** and confirm.
   - **macOS 14:** Control-click Ekran in Applications, choose **Open**, then click **Open**.

The download is a universal app for Apple silicon and Intel. It is signed ad hoc rather than with an Apple Developer ID, so after an update macOS may ask again for Accessibility or Screen Recording access. If Ekran's switch is already on but the media keys don't work, remove Ekran from that list in System Settings and add it again.

### Build from source

```bash
git clone https://github.com/girginomer10/ekran.git
cd ekran
scripts/build-app.sh                            # release build → build/Ekran.app
ditto build/Ekran.app /Applications/Ekran.app
open /Applications/Ekran.app
```

`scripts/build-app.sh` signs the app with your Apple Development identity if you have one, and ad hoc otherwise. To use another identity, set it explicitly, for example `SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh`. A stable signature keeps macOS privacy permissions across rebuilds. `scripts/build-app.sh debug` makes a debug build, and `UNIVERSAL=1 scripts/build-app.sh` builds for both Apple silicon and Intel.

To update a source build, quit Ekran (**Quit Ekran** in its menu, or `ekran quit`), then:

```bash
git pull
scripts/build-app.sh
rm -rf /Applications/Ekran.app && ditto build/Ekran.app /Applications/Ekran.app
open /Applications/Ekran.app
```

### First launch

Ekran has no Dock icon and no main window. Look for its icon in the menu bar. **Settings…** (⌘,) is at the bottom of its menu, and **Settings › General › Launch Ekran at login** starts it with your Mac. On the first launch Ekran asks for Accessibility access, which the brightness and volume keys need; everything else asks only when you use it (see [Permissions](#permissions)).

### Updating and uninstalling

To update a downloaded copy, quit Ekran and replace `/Applications/Ekran.app` with the new download.

To uninstall, remove any display overrides in Ekran (**Settings › Advanced**) and turn off **Launch Ekran at login**. Then quit Ekran and delete `/Applications/Ekran.app`. Its settings live in `~/Library/Application Support/Ekran` and in the `app.ekran.Ekran` preferences domain; the command line tool, if you installed it, is `/usr/local/bin/ekran`.

## Permissions

| Permission | Needed for |
| --- | --- |
| Accessibility | Brightness and volume media keys (event tap) |
| Screen & System Audio Recording | Picture in Picture and streaming |
| Administrator password (on demand) | Installing display overrides and the `ekran` command line tool |

Global shortcuts, DDC, virtual screens, HiDPI, dimming and everything else work without extra permissions.

## Command line and URL scheme

To get an `ekran` command in your PATH, install it from **Settings › Advanced › Command Line**, or symlink `Ekran.app/Contents/MacOS/Ekran` yourself. The command talks to the running app and starts it when the command needs it. `ekran help` lists every command, and `ekran help <command>` explains one.

```bash
ekran list                                   # displays, virtual screens, disconnected displays
ekran get brightness --display=main          # also: contrast volume input resolution xdr hdr color profile info
ekran set --display=mouse --brightness=60    # also: --contrast --volume --mute --xdr --input --rotation --hdr --power
ekran set --display="Studio" --resolution=2560x1440h
ekran confirm --display="Studio"             # keep a resolution that is waiting for confirmation (or: revert)
ekran toggle hidpi --display=main
ekran hidpi on --display=main --resolution=1920x1080
ekran disconnect --display=builtin           # a wired display always stays connected
ekran reconnect
ekran mirror --display=2 --of=1
ekran color --display=main --temperature=5000 --gamma=1.1
ekran ddc get --display=main --code=brightness
ekran ddc set --display=main --code=0x60 --value=15 --force   # input switch: needs --force
ekran virtual create --name="iPad Canvas" --width=1366 --height=1024 --hidpi --connect
ekran preset save --name=Desk && ekran preset apply --name=Desk
ekran pip start --display=main --crop=0,0,50%,100% --opacity=0.8
ekran pip start --window=Safari
ekran sidecar connect
ekran protection on
```

`--display` accepts `main`, `builtin`, `mouse`, `all` (get, set, toggle, color, confirm, revert), a display ID, a display UUID, or part of a name or alias. Add `--json` to any command for machine-readable output on stdout.

URLs follow the same grammar: `ekran://set?display=main&brightness=50`, `ekran://toggle/hidpi?display=mouse`, `ekran://preset/apply?name=Desk`, `ekran://settings?tab=displays`. A link that changes something asks for permission first and names the exact display, preset or virtual screen it will act on (`display=mouse` is resolved when the prompt appears, not when you click). **Settings › General › Links** can turn that off.

<details>
<summary>Local validation, JSON output and exit codes</summary>

`ekran help [command]` (`--help`/`-h`) and `ekran version` (`--version`/`-v`) answer locally, and `ekran quit`, `confirm` and `revert` never start Ekran when it is not running. `ekran quit` returns once Ekran has exited, so a script can start it again right away; if Ekran is still running after 20 seconds (for example while it shows a dialog), it exits with 2.

With `--json`, every failure (exit 1, 2 or 64) emits a JSON object with `"ok": false` and `"error": "..."`. Partial failures such as `set`, `toggle`, `color` and `virtual create --connect` also include an `"errors"` array alongside their partial result fields.

Everything that can be checked without app state is rejected locally before anything is sent or Ekran is started (exit 64): unknown commands, subcommands, `get` properties, `toggle` features, `help` topics or options; missing required options; malformed option or argument values (numbers, ranges, switches, resolutions, rotations, VCP codes/values, UUIDs, settings tabs, `--crop` formats and normalized bounds, `--path` syntax); invalid option combinations (`set --keep` without `--resolution`, `pip start --window` with `--display` or `--target`, `pip stop --all` with filters, `profile set` without exactly one of `--name`/`--path`/`--factory`, `ddc set` of hazardous codes without `--force`, conflicting `--id`/`--name`/positional arguments, and `all` where a single display is required); and excess arguments. Checks that depend on live state (whether a display, mode, preset, virtual screen, iPad, color profile, window or DDC channel exists, or whether a point `--crop` fits the source) run in Ekran (exit 1 on failure).

Exit codes: `0` success (including `help`, `version`, and `quit`/`confirm`/`revert` when Ekran is not running); `1` the command failed in Ekran (runtime error or partial failure across displays); `2` Ekran could not be reached, did not answer in time, or quit or restarted before answering, or (`quit`) had not exited after 20 seconds; `64` usage or syntax error (rejected locally without starting Ekran).

</details>

## Safety

- Hidden and unsafe resolutions are applied for the session only. Ekran then shows a "Keep this resolution?" panel on another display when it can, and reverts after 15 seconds, or at quit, unless you keep the mode. Keep needs a click, or ⌘↩ when no confirmed display can show the panel (it takes the keyboard only then — when it had to appear on the changed display, or when every other display is also waiting for confirmation — and Esc reverts). Before switching to a risky mode, Ekran records it on disk and refuses a mode that needs confirmation if it cannot save that record; if Ekran crashes, is force-quit, or quits while the display is offline or could not revert, the next launch (or reconnect) restores the previous resolution permanently if the display is still in the unconfirmed mode, without overriding a mode you later chose elsewhere. Only kept modes are saved, and in the next login session Ekran checks once that a kept hidden mode really was saved. While any resolution change is waiting for confirmation, configuration protection pauses enforcement and layout capture and resumes once the change ends; it never re-applies a hidden or unsafe mode.
- Displays Ekran disconnected are reconnected on quit (optional). After a crash, or a quit that could not reconnect them, they come back at the next launch. Disconnecting a HiDPI display removes its helper first and brings HiDPI back after reconnecting.
- Ekran disconnects a display only while a wired display (built-in or external) stays connected and visible. Virtual screens, Sidecar iPads and AirPlay receivers don't count, because they can disappear at any moment. If no wired display is left anyway (an unplugged monitor, for example), Ekran waits a few seconds — longer after wake, so slow monitors can come back — and reconnects the displays it disconnected, retrying with back-off if macOS is still settling. It refuses to black out the last visible display, or the display that holds the menu bar when "Displays have separate Spaces" is off. A blackout shows how to undo it. Software dimming and color gains have a minimum level.
- Gamma tables are restored on quit (optional), and macOS also restores them when the process exits. If macOS or another app resets the gamma table, Ekran re-applies its own. It backs off instead of fighting another gamma app indefinitely.
- DDC writes that can make a monitor lose this Mac's picture (input source, power, factory resets) need confirmation in Settings and `--force` on the command line.
- `ekran://` links from other apps ask before they change anything.
- The `ekran` command talks to the app over distributed notifications sealed with AES-GCM. The key lives in `~/Library/Application Support/Ekran/cli.key` with mode 0600, so other processes, sandboxed apps included, can neither send commands nor read the replies. The key is replaced at every launch and requests expire after two minutes; within a launch each request runs at most once. A captured request therefore cannot be replayed, not even after a restart.
- Only one Ekran runs at a time (an exclusive lock in Application Support). A second copy hands over to the running one and quits without touching its settings.
- Administrator operations (display overrides, the command line tool) run `osascript` out of process. The app never blocks while the password dialog is open. Override files are written by root into a root-owned temporary directory and validated before they are installed.

## How it works

Ekran runs as a menu bar agent (`LSUIElement`) and is not sandboxed. It uses private CoreGraphics, SkyLight, CoreDisplay, DisplayServices, IOAVService and MonitorPanel APIs. None of them is linked directly: the `EkranPrivate` shim resolves each one at runtime, so a missing API disables a feature instead of crashing the app.

```
Sources/
  EkranPrivate     ObjC shim over private APIs (dlsym / runtime lookups, nil-safe, main-thread aware)
  EkranCore        models, settings (JSON, tolerant decoding), AppState, AppEvents, service protocols, utilities
  EkranDisplays    enumeration, modes, arrangement, mirroring, rotation, soft disconnect, HDR, EDID, identify, Sidecar
  EkranDDC         DDC/CI channel discovery and matching, packet framing, per-display serial queues
  EkranVirtual     CGVirtualDisplay virtual screens and HiDPI-by-mirroring helpers
  EkranColor       gamma composition, dimming/blackout overlays, XDR (EDR) boost, ICC profiles
  EkranBrightness  unified brightness model (native / DDC / software / XDR), sync, persistence
  EkranStream      ScreenCaptureKit PIP windows and display streaming
  EkranInput       media-key event tap, Carbon global shortcuts, OSD
  EkranAutomation  presets, protection, rules, actions, CLI/URL commands, login item, overrides
  EkranMenuUI      menu bar popover (SwiftUI)
  EkranSettingsUI  settings window (SwiftUI)
  Ekran            app entry point, status item, windows, CLI client, command bridge server, instance lock
```

Feature modules depend only on `EkranCore` and `EkranPrivate`. The UI modules depend only on `EkranCore`. Modules talk to each other through the protocols in `EkranCore/Services/ServiceProtocols.swift` and the `Services` registry. `AppState` is the single source of truth for the UI.

Settings live in `~/Library/Application Support/Ekran/settings.json`. The same folder holds the list of soft-disconnected displays, the protection state, `unconfirmed-modes.json` (the record of a risky mode that has not been confirmed yet, used to restore the previous mode at the next launch), the command-line key and the instance lock.

The media-key event tap runs on its own thread with its own run loop. It decides from an immutable routing snapshot that the main thread rebuilds, so a busy main thread never delays typing.

### Developer snapshot mode

`EKRAN_SNAPSHOT_DIR=/tmp/shots build/Ekran.app/Contents/MacOS/Ekran` starts the app with live services. It renders the menu and every settings tab, in light and dark, to PNG files and then quits. No Screen Recording permission is needed. Only one Ekran runs at a time, so quit any other copy first.

## Status

Ekran is a young project. It has been developed on Apple silicon with macOS 27 and a single external monitor. It hasn't been tried on Intel Macs, earlier macOS versions or a wide range of monitors yet. If something doesn't work, please [open an issue](https://github.com/girginomer10/ekran/issues) and include the output of **Settings › About › Copy System Information**.

## Contributing

Issues and pull requests are welcome. A few conventions keep the code base manageable:

- Feature modules depend only on `EkranCore` and `EkranPrivate`, and the UI modules only on `EkranCore`. Modules talk through the protocols in `EkranCore/Services/ServiceProtocols.swift`.
- Every private API goes through `EkranPrivate`, resolved at runtime and safe to call when it is missing.
- `swift build` builds every module, and each module also builds on its own (for example `swift build --target EkranDDC`). `scripts/build-app.sh` assembles the app, and the snapshot mode above renders every settings tab for a quick visual check.
- The app icon is generated by `swift scripts/make-icon.swift Resources/AppIcon.icns`.
- To publish a release, raise `CFBundleShortVersionString` (and `CFBundleVersion`) in `Resources/Info.plist`, commit, and push a matching tag, for example `git tag v1.1.0 && git push origin v1.1.0`. The Release workflow builds a universal, ad hoc signed zip with `scripts/package-release.sh` and opens a draft release to check and publish. The script also runs locally and writes to `dist/`.

## Related projects

Ekran is an independent project. If it doesn't fit your needs, these projects cover similar ground, and thanks go to everyone whose public work on macOS display internals made tools like these possible:

- [BetterDisplay](https://github.com/waydabber/BetterDisplay): a mature display manager with a very broad feature set
- [MonitorControl](https://github.com/MonitorControl/MonitorControl): open-source brightness and volume control for external monitors
- [Lunar](https://lunar.fyi): adaptive brightness and DDC control
- [m1ddc](https://github.com/waydabber/m1ddc): DDC/CI from the command line on Apple silicon

## Disclaimer

Ekran relies on private macOS APIs. Apple can change or remove them in any update, which can break features until Ekran is adapted. DDC/CI commands change settings stored in your monitor. Use Ekran at your own risk. Ekran is not affiliated with or endorsed by Apple or by the projects listed above.

## License

Ekran is released under the [MIT License](LICENSE). Copyright © 2026 Ömer Girgin.
