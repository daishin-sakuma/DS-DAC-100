# Unofficial macOS driver for the KORG DS-DAC-100

[日本語](README.md) | **English**

[![Latest release](https://img.shields.io/github/v/release/daishin-sakuma/DS-DAC-100?label=release)](https://github.com/daishin-sakuma/DS-DAC-100/releases/latest)
![macOS 10.15 or later](https://img.shields.io/badge/macOS-10.15%20Catalina%20or%20later-blue)
![Apple silicon and Intel](https://img.shields.io/badge/CPU-Apple%20silicon%20%2F%20Intel-lightgrey)

**A free, open-source Core Audio driver that makes the KORG DS-DAC-100 USB DAC work again on macOS Catalina and later, including Apple silicon Macs.** It registers the DAC as an ordinary stereo sound output called "DS-DAC-100". System sounds and any music app can then play 24-bit PCM through it at 44.1, 48, 88.2, 96, 176.4 or 192 kHz.

![Equalizer page of the DS-DAC-100 settings panel](docs/images/settings-panel-equalizer.png)

> **New to the Terminal?** The [step-by-step install guide](docs/install-guide.en.md) walks through everything from the first download to the first sound. [Releases](https://github.com/daishin-sakuma/DS-DAC-100/releases) from 0.3.29 on come with an installer app (`DS-DAC-100-Installer.zip`) that needs no Terminal.

## Who this is for

- You upgraded macOS or bought a new Mac, and your DS-DAC-100 stopped working.
- The DS-DAC-100 is plugged in but does not appear in the list of sound outputs.
- You want to use a DS-DAC-100 with an Apple silicon Mac.
- You are looking for a replacement for KORG's driver, which ended at macOS Mojave.

KORG's release notes say that the DS-DAC driver is [no longer supported on macOS 10.15 or later](https://www.korg.com/us/support/download/software/0/528/4477/). The DS-DAC-100 is not a USB Audio Class device, so macOS does not recognise it without a driver. This project fills that gap.

## What you get

- **A normal sound output.** Choose "DS-DAC-100" under System Settings > Sound > Output, and audio from browsers and music apps plays through the DAC. No dedicated player is needed.
- **24-bit PCM at 44.1 to 192 kHz.** Change the rate in Audio MIDI Setup.
- **One universal binary for Apple silicon and Intel.** No kernel extension.
- **A settings panel**: headroom, 5-band EQ, per-channel level, polarity and delay, crossfeed, correction FIR, sample-rate conversion, dither and USB transfer tuning. The panel's interface is in Japanese.
- **A diagnostics tool** that records dropouts so their cause can be found afterwards.

## Supported macOS versions

The current installer (0.3.29) is a universal package built for the following systems.

| macOS | CPU | Tested on real hardware |
| --- | --- | --- |
| Catalina 10.15 | Intel | Not yet |
| Big Sur 11, Monterey 12, Ventura 13, Sonoma 14, Sequoia 15, Tahoe 26 | Intel / Apple silicon | Not yet |
| Golden Gate 27 | Apple silicon | Yes, on 27.2.1 |

The minimum system is 10.15 for the Intel slice and 11.0 for the Apple silicon slice. Only macOS 27.2.1 on Apple silicon has been tested with a real DS-DAC-100. Reports from other systems are very welcome: please open a [compatibility report](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose), whether it worked or not.

## Build

You do not have to build anything: [releases](https://github.com/daishin-sakuma/DS-DAC-100/releases) from 0.3.29 on come with an installer app (see the [install guide](docs/install-guide.en.md#the-easy-way-the-installer-app)). This section is about making the installer from the source code.

The installer (`dist/DS-DAC-100.pkg`) is not in the repository. The DS-DAC-100 needs KORG's firmware, which cannot be redistributed, so you build the installer on your own Mac from KORG's official installer. The Mac you build on and the Mac you use may be different machines.

### Requirements

| Item | How to get it |
| --- | --- |
| Xcode Command Line Tools | Run `xcode-select --install` in Terminal. The full Xcode app is not needed. |
| Git | Included in the Command Line Tools. |
| KORG's official installer | From [KORG's DS-DAC-100 download page](https://www.korg.com/us/support/download/product/0/276/), get the macOS installer for AudioGate 4 and the USB audio device setup, `AudioGate4_and_USBAudioDevice_Setup_r4.dmg`. Do not rename it: the build checks the file name and the SHA-256 of the firmware inside. |
| Internet connection | The first build fetches a pinned revision of [libASPL](https://github.com/gavv/libASPL). |

### Steps

1. Get the source.

   ```sh
   git clone https://github.com/daishin-sakuma/DS-DAC-100.git
   cd DS-DAC-100
   ```

   "Code" > "Download ZIP" on GitHub works too.

2. Put `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` in the project folder, next to `Makefile`. You do not need to open it or run the installer inside.

3. Build.

   ```sh
   make package
   ```

   This takes a few minutes. The build mounts the DMG read-only, checks the firmware's SHA-256 and extracts it. KORG's old kernel extension is not installed. On success you get:

   | File | Contents |
   | --- | --- |
   | `dist/DS-DAC-100.pkg` | The driver installer (Apple silicon and Intel) |
   | `dist/DS-DAC-100 Settings.app`, `dist/DS-DAC-100-Settings.zip` | The settings panel |
   | `dist/dsdac-diag` | The diagnostics tool |

4. Optionally run the tests. They need no hardware.

   ```sh
   make check
   ```

### Common build problems

| Symptom | Fix |
| --- | --- |
| `xcrun: error: invalid active developer path` | The Command Line Tools are missing. Run `xcode-select --install`. |
| `hdiutil: attach failed` or `Required firmware image missing in DMG` | The DMG is not in the project folder, or its name or contents differ. Use `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` from KORG as it is. |
| Fetching libASPL fails | Check the internet connection and run the build again. If it says "not at libASPL …" or "has local changes", delete `build/libASPL` and retry. |
| Starting over after a failed build | Run `rm -rf build dist/DS-DAC-100.pkg`, then `make package`. |

## Install and play

1. Open `dist/DS-DAC-100.pkg` on the Mac you will use and follow the installer. The package is locally built and unsigned; the driver inside is ad-hoc signed.
2. Connect the DS-DAC-100 by USB and wait a few seconds for it to appear in the list of sound outputs. If it does not appear after the first install, save your work and restart the Mac.
3. Choose "DS-DAC-100" under System Settings > Sound > Output (System Preferences on Monterey and earlier). Set the volume with the knob on the front of the DAC.
4. To choose the PCM sample rate, change the format of "DS-DAC-100" in Audio MIDI Setup.

After updating the driver, restart the Mac or run `sudo killall coreaudiod` so that Core Audio loads the new version. `dist/dsdac-diag` shows the version in use.

## Uninstall

Switch to another sound output. In Finder choose Go > Go to Folder, open `/Library/Audio/Plug-Ins/HAL/`, move `DSDAC.driver` (and only that) to the Trash, and restart the Mac.

## FAQ

### Does the DS-DAC-100 work on macOS Catalina or later?

Not with KORG's driver. With this driver it works as a Mac sound output. The driver is built for Catalina 10.15 and later.

### Does it work on Apple silicon Macs?

Yes. Playback has been confirmed with a real DS-DAC-100 on an Apple silicon Mac running macOS 27.2.1.

### Does it work on Sonoma, Sequoia or Tahoe?

It is built for them but has not been tested on them with real hardware. See [Supported macOS versions](#supported-macos-versions). Please report your result either way.

### Does it work with the DS-DAC-100m or the DS-DAC-10?

Unknown. The driver only attaches to the USB device `0944:0207`, and only the DS-DAC-100 has been tested. If you own a DS-DAC-100m or DS-DAC-10, please open an [issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose) with the Vendor ID and Product ID shown under System Information > USB. The DS-DAC-10R and Nu I are covered by [KORG's current driver](https://www.korg.com/us/support/download/software/0/528/4477/).

### Can it play DSD?

The driver sends PCM to the DAC. Let your player convert DSD files to PCM. Native DSD playback is not supported.

### Do I need AudioGate?

No. Any app that plays through the Mac's sound output works. You do not need to install KORG's old driver either.

### Why do I have to download KORG's file myself?

The DS-DAC-100 receives its firmware from the computer every time it is connected. That firmware belongs to KORG and cannot be redistributed, so you obtain KORG's official installer yourself and the firmware is taken out of it on your Mac. With the installer app that comes with releases from 0.3.29 on, that is one drag of KORG's file. You can also build everything from the source code. The [install guide](docs/install-guide.en.md) covers both.

### Is it free? What does it install?

It is free. It installs a single item, `/Library/Audio/Plug-Ins/HAL/DSDAC.driver`. There is no kernel extension. To remove it, delete that item and restart.

### Is this official KORG software?

No. It is an unofficial driver written by an individual with no connection to KORG. KORG does not support it; please do not contact KORG about it.

### The sound drops out. What should I do?

Run the diagnostics below and open an [issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose). For questions about installing or using the driver, ask in [Discussions](https://github.com/daishin-sakuma/DS-DAC-100/discussions) under Q&A, in English or Japanese.

```sh
dist/dsdac-diag mark "click on a notification sound"   # optional: mark the moment you heard it
dist/dsdac-diag collect --minutes 30                   # writes a report and a ZIP to ~/Library/Logs/DS-DAC-100/
dist/dsdac-diag watch                                  # live events and per-second statistics
```

The ZIP contains your Mac model, settings, the names of running apps and logs. Look through it before posting it in public.

## Documentation

| Document | Language | Contents |
| --- | --- | --- |
| [Install guide](docs/install-guide.en.md) | English | Every step from preparation to the first sound, for people new to the Terminal |
| [Change log](CHANGELOG.md) | Japanese | Changes in each version |
| [Settings panel](docs/settings-panel.md) | Japanese | How to use `DS-DAC-100 Settings.app` |
| [USB transfer settings](docs/usb-transfer.md) | Japanese | The transfer settings shipped in the package |
| [Playback diagnostics](docs/diagnostics.md) | Japanese | What `dsdac-diag` records and how to read it |
| [Verification notes](docs/driver-verification.md) | Japanese | What has been tested on which system |
| [Developer notes](docs/development.md) | Japanese | Make targets, tools, source layout, distribution |

Issues and pull requests are welcome in English or Japanese.

## License

The source code and documentation in this repository are under the [MIT License](LICENSE). libASPL (MIT), which is linked into the driver, and the settings panel's font Noto Sans JP (SIL Open Font License) and icons from Heroicons (MIT) keep their own licences. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists the copyright holders, where each licence text is, and which texts the built products carry.

KORG's firmware is not in this repository and is not covered by the MIT License. The installer you build (`dist/DS-DAC-100.pkg`) contains KORG's firmware, so do not redistribute it.

---

KORG, DS-DAC and AudioGate are trademarks or registered trademarks of KORG Inc. This project is not affiliated with, endorsed by or supported by KORG Inc.
