# KORG DS-DAC-100 用 macOS ドライバ（非公式）

**日本語** | [English](README.en.md)

[![最新版](https://img.shields.io/github/v/release/daishin-sakuma/DS-DAC-100?label=%E6%9C%80%E6%96%B0%E7%89%88)](https://github.com/daishin-sakuma/DS-DAC-100/releases/latest)
![macOS 10.15 以降](https://img.shields.io/badge/macOS-10.15%20Catalina%20%E4%BB%A5%E9%99%8D-blue)
![Apple シリコン / Intel](https://img.shields.io/badge/CPU-Apple%20%E3%82%B7%E3%83%AA%E3%82%B3%E3%83%B3%20%2F%20Intel-lightgrey)

**macOS Catalina 以降で使えなくなった KORG DS-DAC-100 を、いまの Mac でもう一度使うための非公式ドライバです。** DS-DAC-100 を「DS-DAC-100」というステレオ出力として Core Audio に登録します。システム音や音楽アプリから 24-bit PCM を再生できます。対応するサンプルレートは 44.1、48、88.2、96、176.4、192 kHz です。無料で、ソースコードを公開しています。

**English:** Unofficial macOS Core Audio driver for the KORG DS-DAC-100 USB DAC, which KORG no longer supports on macOS Catalina or later. Works as a normal sound output on Apple silicon and Intel Macs: 24-bit PCM at 44.1 to 192 kHz, with a settings panel (EQ, filters, USB transfer) and a diagnostics tool. See the [English README](README.en.md) and the [English install guide](docs/install-guide.en.md). Not affiliated with or endorsed by KORG.

![DS-DAC-100 設定パネルのイコライザー画面](docs/images/settings-panel-equalizer.png)

> **はじめての方へ**：[インストール手順](docs/install-guide.md)に、準備から音が出るまでの全工程があります。0.3.29 以降の[リリース](https://github.com/daishin-sakuma/DS-DAC-100/releases)には、ターミナルを使わずにインストールできるインストーラアプリ（`DS-DAC-100-Installer.zip`）を付けます。

## こんな方へ

- Mac を買い替えたら、または macOS を更新したら、DS-DAC-100 が使えなくなった。
- USB でつないでも、サウンド出力の一覧に DS-DAC-100 が出ない（認識しない）。
- Apple シリコンの Mac で DS-DAC-100 を使いたい。
- KORG の純正ドライバが Catalina 以降に対応していないので、代わりを探している。

KORG は DS-DAC-100 の純正ドライバを [Catalina 以降はサポート対象外](https://www.korg.com/jp/support/download/software/0/528/4476/) としています。DS-DAC-100 は USB の標準的なオーディオ機器（USB Audio Class）ではないため、つなぐだけでは macOS に認識されません。このドライバは、その間を埋めます。

## できること

- **ふつうのサウンド出力として使える**：「システム設定」→「サウンド」→「出力」で「DS-DAC-100」を選ぶと、ブラウザや音楽アプリの音がそのまま DAC から出ます。専用の再生アプリは要りません。
- **24-bit PCM、44.1〜192 kHz**：レートは「Audio MIDI 設定」で切り替えます。
- **Apple シリコンと Intel の両方に対応した共通バイナリ**：カーネル拡張は使いません。
- **設定パネル**：ヘッドルーム、5バンドEQ、左右のレベル・極性・遅延、クロスフィード、補正FIR、SRC、ディザ、USB 転送の調整。
- **診断ツール**：音が途切れたときに、原因を記録から調べられます。

このリポジトリにあるのは、ドライバ、インストーラのビルド、設定パネル、診断ツールです。版ごとの変更は[変更履歴](CHANGELOG.md)にあります。0.3.27 の後、DSDAC Studio（直接再生プレーヤー）と DSF の直接再生ツールは別のリポジトリに移し、Audio Meter は削除しました。Audio Meter の後継は、無料の VU・ラウドネスメーター [Ballistics](https://ballistics-audio.vercel.app) です。0.3.29 で、外部のメーターアプリへ計測値を渡す機能をドライバから外しました。

## 対象 macOS

現行（0.3.29）のインストーラは次の macOS を対象とする。各 OS で利用できる CPU に対応する共通パッケージ。

| macOS | 対象 CPU | 実機での確認 |
| --- | --- | --- |
| Catalina 10.15 | Intel | 未実施 |
| Big Sur 11、Monterey 12、Ventura 13、Sonoma 14、Sequoia 15、Tahoe 26 | Intel / Apple シリコン | 未実施 |
| Golden Gate 27 | Apple シリコン | 27.2.1 で確認 |

バイナリの最小 OS は Intel が 10.15、Apple シリコンが 11.0。上表の未確認環境では、HAL ドライバの読み込みから USB 再生までの実機試験が残っている。

## ビルド

ビルドしなくても、0.3.29 以降の[リリース](https://github.com/daishin-sakuma/DS-DAC-100/releases)にあるインストーラアプリでインストールできる（[インストール手順](docs/install-guide.md#かんたんな方法)）。ここでは、ソースコードからインストーラを作る方法を説明する。

インストーラ（`dist/DS-DAC-100.pkg`）はリポジトリに含まれていない。KORG のファームウェアを再配布しないため、手元の Mac で KORG の公式配布ファイルからビルドする。ビルドする Mac と使う Mac は別でもよい。

### 必要なもの

| もの | 入手方法 |
| --- | --- |
| Xcode Command Line Tools | ターミナルで `xcode-select --install` を実行する。Xcode 本体は不要。 |
| Git | Command Line Tools に含まれる。 |
| KORG の公式インストーラ | [KORG の DS-DAC-100 ダウンロードページ](https://www.korg.com/jp/support/download/product/0/276/)から、AudioGate 4 と USB オーディオデバイスのセットアップをまとめた macOS 版インストーラ `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` を入手する。ファイル名と中身（ファームウェアの SHA-256）を照合するため、名前は変えない。 |
| インターネット接続 | 初回のビルドで [libASPL](https://github.com/gavv/libASPL) の固定リビジョンを取得する。 |

Command Line Tools は Big Sur 11 以降に入る版（macOS 13.1 SDK 以降）でビルドできる。どの SDK でビルドしても、できあがるドライバは Intel（10.15 以降）と Apple シリコン（11.0 以降）の両方で動く共通バイナリになる。

### 手順

1. ソースを取得する。

   ```sh
   git clone https://github.com/daishin-sakuma/DS-DAC-100.git
   cd DS-DAC-100
   ```

   GitHub の「Code」→「Download ZIP」で取得してもよい。ZIP から展開したファイルには macOS の隔離属性が付くが、ビルド時に署名の直前で取り除くので、そのままビルドしてよい。

2. 入手した `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` を、`Makefile` と同じフォルダ（プロジェクト直下）に置く。DMG を開いたりインストールしたりする必要はない。

3. ビルドする。

   ```sh
   make package
   ```

   数分かかる。ビルド中に DMG を読み取り専用でマウントし、ファームウェアの SHA-256 を照合して取り出す。旧カーネル拡張はインストールしない。成功すると次のファイルができる。

   | ファイル | 内容 |
   | --- | --- |
   | `dist/DS-DAC-100.pkg` | ドライバのインストーラ（Intel・Apple シリコン共通） |
   | `dist/DS-DAC-100 Settings.app`、`dist/DS-DAC-100-Settings.zip` | ドライバの設定パネル |
   | `dist/dsdac-diag` | 再生の診断ツール |

4. 必要なら試験を実行する。

   ```sh
   make check          # ドライバのクロック、再生、再接続、DSP、設定の模擬試験
   ```

   実機をつながなくても実行できる。Intel の Mac では x86_64 版だけを試験する。

5. [インストールと再生](#インストールと再生)の手順で `dist/DS-DAC-100.pkg` をインストールする。

### よくあるつまずき

| 症状 | 対処 |
| --- | --- |
| `xcrun: error: invalid active developer path` | Command Line Tools が入っていない。`xcode-select --install` を実行する。 |
| `hdiutil: attach failed` や `Required firmware image missing in DMG` | DMG がプロジェクト直下にないか、名前や中身が違う。KORG から入手した `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` をそのまま置く。 |
| libASPL の取得に失敗する | インターネット接続を確認して再実行する。途中で止まった取得（`build/libASPL.partial`）は次のビルドでやり直す。「not at libASPL …」「has local changes」と出たら `build/libASPL` を削除してから再実行する。 |
| 途中で失敗した後のやり直し | `rm -rf build dist/DS-DAC-100.pkg` で中間ファイルを消して `make package` を実行する。 |

## インストールと再生

1. [ビルド](#ビルド)で作った `dist/DS-DAC-100.pkg` を対象の Mac で開き、インストーラの指示に従う。Apple シリコン用と Intel 用を両方含む。パッケージはローカル作成の未署名版。ドライバ本体にはアドホック署名がある。
2. USB で本体をつなぐ。サウンド出力の一覧に表示されるまで数秒待つ。初回のインストール後に表示されない場合は、開いている作業を保存して Mac を再起動する。
3. Golden Gate は「システム設定」、Big Sur・Monterey は「システム環境設定」から「サウンド」→「出力」→「DS-DAC-100」を選ぶ。音量は本体前面のつまみで調節する。アプリ側に出力先設定がある場合はアプリ内でも選択できる。
4. PCM のレートを指定するには「Audio MIDI 設定」で「DS-DAC-100」のフォーマットを変更する。

更新後は、Core Audioが古いドライバを読み込んだままにならないよう、インストール後に `sudo killall coreaudiod` を実行するか、Macを再起動してください。`dist/dsdac-diag` の表示でバージョンを確認できます。

## 取り外し

ほかのサウンド出力に切り替える。Finder の「移動」→「フォルダへ移動」で `/Library/Audio/Plug-Ins/HAL/` を開き、`DSDAC.driver` だけをゴミ箱に移動して Mac を再起動する。

## 設定パネル

`DS-DAC-100 Settings.app` で、ヘッドルーム、5バンドEQ、左右のレベル・極性・遅延、クロスフィード、補正FIR、SRC、量子化とディザ、USB の転送と再接続を調整できる。オーディオの再生機能はない。使い方は [設定パネルの資料](docs/settings-panel.md)、パッケージに同梱する USB 転送の設定は [USB 転送設定](docs/usb-transfer.md) を参照。

## 途切れたときの診断

ドライバは、途切れ、Core Audioの書き込みの飛び、USB送信の遅れやエラー、ほかのアプリの再生開始などを常に記録します。途切れたら次を実行し、作成されたZIPを解析に使います。

```sh
dist/dsdac-diag mark "通知音でプチッ"   # 任意。聞こえた時刻に印を付ける
dist/dsdac-diag collect --minutes 30   # ~/Library/Logs/DS-DAC-100/ にレポートとZIPを作る
dist/dsdac-diag watch                  # その場でイベントと毎秒の統計を見る
```

記録の内容と読み方は [再生診断の資料](docs/diagnostics.md) を参照してください。設定パネルの診断欄にも、安全余裕、リング残量、Core Audioの書き込みの欠落・重複、USBの遅延とエラーの件数を表示します。

## よくある質問

### macOS Catalina 以降の Mac で DS-DAC-100 は使えますか

KORG の純正ドライバは使えません。このドライバを入れると、Mac のサウンド出力として使えます。Catalina 10.15 以降を対象に作っています。

### Apple シリコンの Mac で動きますか

動きます。Apple シリコンの Mac（macOS 27.2.1）で、実機の再生を確認しています。

### Sonoma、Sequoia、Tahoe で動きますか

対象に含めて作っていますが、実機では確認できていません（[対象 macOS](#対象-macos) の表）。確認できているのは macOS 27.2.1 だけです。動いた・動かなかった、どちらの報告も [Issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose) で歓迎します。

### DS-DAC-100m、DS-DAC-10 でも使えますか

確認できていません。このドライバがつながるのは、USB の識別子が `0944:0207` の機器だけで、確認したのは DS-DAC-100 です。DS-DAC-100m や DS-DAC-10 をお持ちの方は、「システム情報」→「USB」に出る製品 ID と製造元 ID を [Issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose) で教えてください。DS-DAC-10R と Nu I は、[KORG の現行のドライバ](https://www.korg.com/jp/support/download/software/0/528/4476/)の対象です。

### DSD は再生できますか

このドライバが DAC へ送るのは PCM です。DSD のファイルは、再生アプリで PCM に変換して再生してください。DSD のネイティブ再生には対応していません。

### AudioGate は必要ですか

要りません。Mac のサウンド出力を使うアプリなら、どれでも使えます。KORG の古いドライバをインストールする必要もありません。

### なぜ KORG のファイルを自分でダウンロードする必要があるのですか

DS-DAC-100 は、つなぐたびに Mac からファームウェアを受け取って動きます。このファームウェアは KORG のもので、再配布できません。そのため、KORG の公式インストーラを自分で入手し、手元の Mac でファームウェアを取り出す方式にしています。0.3.29 以降のリリースにあるインストーラアプリを使えば、KORG のファイルをドラッグするだけで済みます。ソースコードから自分でビルドすることもできます。どちらも[インストール手順](docs/install-guide.md)にあります。

### 無料ですか。Mac に何を入れますか

無料です。入るのは `/Library/Audio/Plug-Ins/HAL/DSDAC.driver` の1つだけです。カーネル拡張は入れません。元に戻すときは、このファイルを消して再起動します（[取り外し](#取り外し)）。

### KORG の公式のソフトウェアですか

いいえ。KORG とは関係のない個人が作った、非公式のドライバです。KORG のサポート対象ではありません。このドライバについて KORG に問い合わせないでください。

### 音が途切れます

[途切れたときの診断](#途切れたときの診断)の手順で記録を取り、[Issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose) で知らせてください。

## 動作報告のお願い

確認できている環境は、Apple シリコンと macOS 27.2.1 の1つだけです。ほかの macOS や Intel の Mac で試した方は、結果を [Issue](https://github.com/daishin-sakuma/DS-DAC-100/issues/new/choose) の「動作報告」で教えてください。動かなかった報告も役に立ちます。

インストールや使い方の質問は、[Discussions](https://github.com/daishin-sakuma/DS-DAC-100/discussions) の「Q&A」に書いてください。日本語でも英語でも構いません。

## 資料

| 資料 | 内容 |
| --- | --- |
| [インストール手順](docs/install-guide.md) | はじめての方向けの、準備から音が出るまでの全工程（[English](docs/install-guide.en.md)） |
| [設定パネル](docs/settings-panel.md) | `DS-DAC-100 Settings.app` の使い方 |
| [USB 転送設定](docs/usb-transfer.md) | パッケージに同梱する転送設定（`Transfer.plist`） |
| [再生診断](docs/diagnostics.md) | `dsdac-diag` の記録の内容と読み方 |
| [検証記録](docs/driver-verification.md) | 動作環境ごとの確認と、拡張機能の検証 |
| [開発者向けの資料](docs/development.md) | make のターゲット、開発用のツール、ソースの構成、配布 |
| [変更履歴](CHANGELOG.md) | 版ごとの変更 |
| [紹介ページ](https://daishin-sakuma.github.io/DS-DAC-100/) | このドライバの概要（[English](https://daishin-sakuma.github.io/DS-DAC-100/en/)） |

## ライセンス

このリポジトリのソースコードと資料は [MIT ライセンス](LICENSE)です。ドライバにリンクする libASPL（MIT）、設定パネルのフォント Noto Sans JP（SIL Open Font License）とアイコン Heroicons（MIT）は、それぞれのライセンスに従います。著作権者、ライセンス文の場所、ビルドしたものに入るライセンス文は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) にまとめています。

KORG のファームウェアは、このリポジトリに含まれず、MIT ライセンスの対象でもありません。ビルドしたインストーラ（`dist/DS-DAC-100.pkg`）には KORG のファームウェアが入るので、再配布しないでください。

---

KORG、DS-DAC、AudioGate は株式会社コルグの商標または登録商標です。このプロジェクトは株式会社コルグとは関係がなく、同社の承認や支援を受けていません。
