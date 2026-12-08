# DroidLink

Native macOS app to mirror and control an Android phone — USB or Wi-Fi. Built on the
[scrcpy](https://github.com/Genymobile/scrcpy) server protocol; the Mac side is Swift/AppKit
(VideoToolbox decode via `AVSampleBufferDisplayLayer`, AVAudioEngine audio).

## Features

- H.265/H.264 mirroring up to 120 fps, window follows rotation
- Mouse/trackpad → touch, keyboard → text and keys, two-way clipboard sync
- Phone audio on the Mac (Android 11+)
- Wi-Fi: QR pairing (Android 11+), auto-reconnect when the cable is pulled
- Stealth Dim: phone screen off while mirroring continues
- Drag & drop: APK → install, other files → `/sdcard/Download`
- Copy text from the phone screen (Live Text)
- Unlock with the saved PIN, gated by Touch ID
- Menu bar item, Settings (⌘,)

## Requirements

- macOS 14+, Apple Silicon
- Android 11+ (audio, Wi-Fi pairing); USB debugging enabled

## Install

Download the `.dmg` from [Releases](https://github.com/alfianriv/droidlink/releases), drag DroidLink to
Applications, then right-click → Open the first time (the build is ad-hoc signed).

## Run from source

```bash
brew install scrcpy
brew install --cask android-platform-tools
swift run
```

## Build the app

```bash
scripts/build-app.sh              # dist/DroidLink.app + .dmg, ad-hoc signed
```

Signed + notarized (Developer ID):

```bash
xcrun notarytool store-credentials droidlink   # once
SIGN_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=droidlink scripts/build-app.sh
```

Pushing a `v*` tag builds and publishes a release via GitHub Actions (`.github/workflows/release.yml`).

The app bundles `scrcpy-server` and `adb`. Set `BUNDLE_ADB=0` to use the system adb instead.
An ad-hoc signed app downloaded from the internet must be opened once with right-click → Open.

## Shortcuts

| Mac | Phone |
|---|---|
| Click / drag, right-click | Tap / swipe, Back |
| ⌘H ⌘B ⌘R ⌘L | Home, Back, Recents, Lock |
| ⌘A ⌘Z | Select all, Undo |
| ⌘C ⌘X ⌘V | Copy/cut on phone, paste Mac clipboard |
| ⌘D, ⌘⇧M | Phone screen off, Mute |
| ⌘U, ⌘⇧C | Unlock, Copy text from screen |

## Debugging

```bash
LOG_LEVEL=verbose swift run      # scrcpy-server logs in the terminal
ANDROID_SERIAL=<serial> swift run
```

## Third-party

- scrcpy-server — Apache-2.0, © Genymobile / Romain Vimont
- adb — Android Open Source Project

## License

MIT — see [LICENSE](LICENSE).
