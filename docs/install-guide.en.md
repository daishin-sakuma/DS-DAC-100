# Install guide: KORG DS-DAC-100 driver for macOS

[日本語](install-guide.md) | **English**

This guide goes from the first download to the first sound, one step at a time. It assumes no experience with the Terminal.

This is an unofficial driver that makes the KORG DS-DAC-100 work on recent Macs. The program that runs inside the DS-DAC-100 (its firmware) belongs to KORG and cannot be redistributed, so the firmware alone is taken from KORG's official file on your own Mac. There are two ways to do that.

| Way | For whom | Time |
| --- | --- | --- |
| [The easy way](#the-easy-way-the-installer-app): drag KORG's file into the installer app | Most people. No Terminal | About 10 minutes |
| [Building it yourself](#building-it-yourself): make the installer from the source code (steps 1 to 7) | People who want to check and build it themselves | 30 minutes to an hour |

Both ways install the same driver.

## What you need

- A Mac running macOS 10.15 Catalina or later (Apple silicon or Intel)
- A KORG DS-DAC-100 and a USB cable
- An internet connection
- The password you use to log in to the Mac (you will be asked for it a few times)

---

## The easy way: the installer app

The installer app comes with releases of the driver from 0.3.30 on.

1. Open the [releases page](https://github.com/daishin-sakuma/DS-DAC-100/releases/latest) and download **`DS-DAC-100-Installer.zip`** under Assets. If that file is not listed, use [Building it yourself](#building-it-yourself).
2. Double-click the downloaded ZIP. An app named **DS-DAC-100 Installer** comes out.
3. Open DS-DAC-100 Installer. The app has no signature from Apple, so macOS stops it the first time. Open it like this:
   - **macOS 15 (Sequoia) and later**: double-click the app and close the warning with **Done**. Open System Settings > Privacy & Security, scroll down to Security and click **Open Anyway**. Click **Open Anyway** again in the confirmation and type your password.
   - **macOS 14 (Sonoma) and earlier**: Control-click the app, choose **Open** from the menu, then click **Open** in the confirmation.
   - Apple describes this in [Open a Mac app from an unknown developer](https://support.apple.com/102445).
4. In the app, click **Open KORG's download page** and download “AudioGate 4 and USB Audio Device Setup” for macOS. The file is named **`AudioGate4_and_USBAudioDevice_Setup_r4.dmg`**. Leave the file as it is; do not open it.
5. Drag the downloaded file into the box in the app. After about a minute the macOS installer opens.
6. Click **Continue**, then **Install**. When asked, type your Mac login password. When it says the installation was successful, click **Close**.
7. **Restart the Mac** (Apple menu > Restart).

That is the installation. Go on to [step 8](#step-8-connect-the-ds-dac-100-and-play).

> The app takes the firmware out of KORG's file, puts it into the driver inside the app and makes the installer. All of it happens on your Mac; nothing is sent anywhere. The app and the driver are built automatically on GitHub from the source code in this repository.
>
> If something goes wrong, the app says why and what to do next. The details are kept in `~/Library/Logs/DS-DAC-100 Installer.log`: please attach it when you open an [issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose).

### Checking the download (optional)

The app has no signature from Apple, so macOS cannot tell you who made it. You can check in Terminal that the file is this repository's.

- **Checksum**: if `shasum -a 256 ~/Downloads/DS-DAC-100-Installer.zip` prints the value given in the release's `SHA256SUMS.txt`, the download is intact.
- **Build provenance**: with the [GitHub CLI](https://cli.github.com), `gh attestation verify ~/Downloads/DS-DAC-100-Installer.zip --repo daishin-sakuma/DS-DAC-100` checks that the file was built on GitHub from this repository's source code.

---

## Building it yourself

From here to step 7 is the way that makes the installer from the source code. Allow 30 minutes to an hour; most of that is waiting for downloads and automatic steps. It looks harder than it is: you collect three things and paste a few fixed commands. Skip this part if you installed the easy way.

---

## Step 1: Open Terminal

Terminal is an app for giving the Mac instructions as text. In this guide you only copy and paste fixed commands into it; you do not need to understand them.

1. Click **Finder** in the Dock (the blue and white face).
2. Click **Applications** in the sidebar of the Finder window.
3. Find the **Utilities** folder and double-click it.
4. Double-click **Terminal**.
5. A window with only text opens. This is Terminal. Keep it open until you finish this guide.

> If you do not see Applications in the sidebar, choose Go > Applications from the menu bar.

### Using Terminal (three things to remember)

- **Paste and run**: copy the text in a grey box in this guide, click the Terminal window, press **Command-V** to paste, then press **Return**.
- **Typing a password**: when you see `Password:`, type your Mac login password and press Return. **Nothing appears on screen as you type**, not even dots, but the password is being entered. Type it to the end and press Return.
- **Waiting**: a lot of text may scroll past. The command has finished when the text stops and the last line ends with your name and `%` (or `$`).

---

## Step 2: Install the Command Line Tools

Building the installer needs a free set of tools from Apple. You only need to install them once.

1. Paste this into Terminal and press Return.

   ```
   xcode-select --install
   ```

2. When a window says the command requires the command line developer tools, click **Install**.
3. Click **Agree** on the licence window.
4. The download and installation start. This can take 10 to 30 minutes. When it says the software was installed, click **Done**.

> If Terminal answers that the tools are "already installed", go straight to the next step.

---

## Step 3: Download the driver's source code

1. Open the latest release page: https://github.com/daishin-sakuma/DS-DAC-100/releases/latest
2. Under **Assets** near the bottom of the page, click **Source code (zip)**.
3. Unzip the downloaded file.
   - **Safari** unzips it automatically. Your Downloads folder now holds a folder with a name like `DS-DAC-100-0.3.30`.
   - With **Chrome and other browsers**, double-click `DS-DAC-100-0.3.30.zip` in the Downloads folder to get a folder of the same name.

The rest of this guide calls this folder the **driver folder**. It is the right one if it contains files named `Makefile` and `README.md`.

> The number in the folder name (0.3.30 here) depends on the version you downloaded.

---

## Step 4: Download KORG's official installer

1. Open KORG's download page for the DS-DAC-100: https://www.korg.com/us/support/download/product/0/276/
2. Download the macOS entry, **"AudioGate and USB Audio Device Setup for Mojave"**, version 4.5.2 (r4). The file is named **`AudioGate4_and_USBAudioDevice_Setup_r4.dmg`**. KORG shows its licence agreement on that page; read it before downloading.
3. In Finder, **drag `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` into the driver folder**, so that it sits next to `Makefile`.

Three things matter here.

- **Do not rename the file.** The build checks the name and the contents, and fails if the name differs.
- **Do not open the file or run the installer inside it.** It only needs to be there. KORG's old driver does not work on recent macOS, so there is nothing to install from it.
- If a disk icon or window opened by itself after the download, close the window and eject the disk (drag it to the Trash or click the ⏏ button). The file itself is still in your Downloads folder.

---

## Step 5: Go to the driver folder in Terminal

This tells Terminal to work inside the driver folder.

1. Type **`cd `** in Terminal: the letters `cd` followed by **one space**. Do not press Return yet.
2. Drag **the driver folder itself** from Finder onto the Terminal window and drop it. Its location (something like `/Users/yourname/Downloads/DS-DAC-100-0.3.30`) is typed in for you.
3. Press **Return**.

No message means it worked. To check, paste this:

```
ls
```

If the list includes `Makefile`, `README.md` and `AudioGate4_and_USBAudioDevice_Setup_r4.dmg`, you are in the right place.

---

## Step 6: Build the installer

Paste this into Terminal and press Return.

```
make package
```

`make package` tells the Mac to follow the recipe in the driver folder (`Makefile`). It compiles the driver, extracts the firmware from KORG's file and builds the installer, in that order.

- It takes from a few minutes up to about 10. A lot of text scrolls past; that is normal. Leave it alone until it finishes.
- The first build downloads one component from the internet.
- It has finished when the text stops and the last line ends with your name and `%`.

Check the result with:

```
open dist
```

Finder opens a folder named `dist`. If it contains **`DS-DAC-100.pkg`**, the build succeeded. That file is the driver installer.

> If the last lines contain `Error` and there is no `DS-DAC-100.pkg`, see "If something goes wrong" below.

---

## Step 7: Install the driver

1. In the `dist` folder from step 6, **double-click `DS-DAC-100.pkg`**.
2. The installer opens. Click **Continue**, then **Install**.
3. When asked, type your Mac login password and click **Install Software**.
4. When it says the installation was successful, click **Close**.
5. **Restart the Mac** (Apple menu > Restart).

> Instead of restarting you can run `sudo killall coreaudiod` in Terminal (it asks for your password). If in doubt, restart.

---

## Step 8: Connect the DS-DAC-100 and play

1. Connect the DS-DAC-100 to the Mac with the USB cable and wait a few seconds.
2. Choose the DS-DAC-100 as the sound output.
   - macOS 13 Ventura or later: Apple menu > **System Settings** > **Sound** > Output > **DS-DAC-100**.
   - macOS 12 Monterey or earlier: Apple menu > **System Preferences** > **Sound** > Output > **DS-DAC-100**.
3. Play some music. If you hear it from the headphones or speakers connected to the DS-DAC-100, you are done. **Set the volume with the knob on the front of the DS-DAC-100.**

> If DS-DAC-100 is not in the list, unplug the USB cable, plug it in again and wait a few seconds. If it still does not appear, restart the Mac once more.

### Checking the installed version (optional)

In Terminal, while in the driver folder (step 5), paste and run:

```
dist/dsdac-diag
```

If the first line says **Driver 0.3.30** (the version you installed), the new driver is running.

---

## If something goes wrong

| Message or symptom | Cause and fix |
| --- | --- |
| `xcrun: error: invalid active developer path` | The tools from step 2 are not installed. Repeat step 2. |
| `hdiutil: attach failed` or `Required firmware image missing in DMG` | KORG's file is not in the driver folder, or it has a different name. Follow step 4: keep the name and put it next to `Makefile`. |
| `make: *** No rule to make target` or `No such file or directory` | Terminal is not in the driver folder. Repeat step 5. |
| Fetching libASPL fails | Check that you are online, then run `make package` again. |
| You want to start over after a failed build | In the driver folder, run `rm -rf build dist/DS-DAC-100.pkg`, then run `make package` again. |
| The sound drops out | In Terminal, in the driver folder, run `dist/dsdac-diag collect`. It creates a ZIP with diagnostics that you can attach to a bug report. The ZIP contains your Mac model, settings, the names of running apps and logs, so look through it before posting it in public. |

Still stuck? Open an [issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose) and paste the last 20 lines or so from Terminal.

## Uninstall

1. Under Sound, switch the output to something else, such as the Mac's built-in speakers.
2. In Finder choose Go > Go to Folder…, type `/Library/Audio/Plug-Ins/HAL/` and press Return.
3. In the folder that opens, move **`DSDAC.driver` and nothing else** to the Trash (type your password if asked).
4. Restart the Mac.
