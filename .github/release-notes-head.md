KORG DS-DAC-100 用の非公式 macOS ドライバです（macOS Catalina 10.15 以降、Apple シリコン / Intel）。
An unofficial macOS driver for the KORG DS-DAC-100 (macOS Catalina 10.15 and later, Apple silicon and Intel).

## インストール / Install

1. 下の **`DS-DAC-100-Installer.zip`** をダウンロードして開きます。
2. 出てきた「DS-DAC-100 Installer」を開きます。Apple の署名がないので、初回は macOS が止めます。開き方は[インストール手順](https://github.com/daishin-sakuma/DS-DAC-100/blob/main/docs/install-guide.md)にあります。
3. 画面の案内どおりに、KORG の公式インストーラ（`AudioGate4_and_USBAudioDevice_Setup_r4.dmg`）をダウンロードしてドラッグします。
4. 開いた macOS のインストーラでインストールし、Mac を再起動します。

Download **`DS-DAC-100-Installer.zip`** below, open the app in it (macOS stops an app without Apple's signature the first time: see the [install guide](https://github.com/daishin-sakuma/DS-DAC-100/blob/main/docs/install-guide.en.md)), drag in KORG's official installer image as the app asks, run the installer it opens, and restart your Mac.

`DS-DAC-100-Settings.zip` は設定パネル（任意）です。 / `DS-DAC-100-Settings.zip` is the optional settings panel.

これらのファイルは、このリポジトリのソースから GitHub Actions がビルドしたものです。KORG のファームウェアは入っていません。`gh attestation verify DS-DAC-100-Installer.zip --repo daishin-sakuma/DS-DAC-100` で、ビルド元を確かめられます。
These files were built from this repository's sources by GitHub Actions and contain none of KORG's firmware. `gh attestation verify DS-DAC-100-Installer.zip --repo daishin-sakuma/DS-DAC-100` checks where they were built.
