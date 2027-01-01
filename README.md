# KORG DS-DAC-100 用 macOS ドライバ

DS-DAC-100 を「DS-DAC-100」というステレオ出力として Core Audio に登録する非公式ドライバ。システム音や音楽アプリから 24-bit PCM を再生できる。対応するサンプルレートは 44.1、48、88.2、96、176.4、192 kHz。

**English:** Unofficial macOS Core Audio driver for the KORG DS-DAC-100 USB DAC. KORG no longer supports the DS-DAC-100 on macOS Catalina or later. This driver registers the DAC as a stereo output and plays 24-bit PCM at 44.1 to 192 kHz. It comes with a settings panel (EQ, filters, USB transfer) and a diagnostics tool. You build the installer on your own Mac from KORG's official installer, because KORG's firmware cannot be redistributed. Verified on Apple silicon with macOS 27.2.1; other versions are untested. Not affiliated with or endorsed by KORG.

> **はじめての方へ**：Mac の操作に慣れていない方向けに、準備からインストール、音が出るまでの全工程を順番に説明した[インストール手順](docs/install-guide.md)があります。

このリポジトリにあるのは、ドライバ、インストーラのビルド、設定パネル、診断ツール。版ごとの変更は[変更履歴](CHANGELOG.md)にある。0.3.27 の後、DSDAC Studio（直接再生プレーヤー）と DSF の直接再生ツールは別のリポジトリに移し、Audio Meter は削除した。Audio Meter の後継は無料の VU・ラウドネスメーター [Ballistics](https://ballistics-audio.vercel.app) で、ドライバが外部のメーターアプリへ渡す計測値も表示できる。

## 対象 macOS

KORG は DS-DAC-100 の純正ドライバを [Catalina 以降はサポート対象外](https://www.korg.com/jp/support/download/software/0/528/4476/) としている。現行（0.3.28）のインストーラは次の macOS を対象とする。各 OS で利用できる CPU に対応する共通パッケージ。

| macOS | 対象 CPU | 実機での確認 |
| --- | --- | --- |
| Catalina 10.15 | Intel | 未実施 |
| Big Sur 11、Monterey 12、Ventura 13、Sonoma 14、Sequoia 15、Tahoe 26 | Intel / Apple シリコン | 未実施 |
| Golden Gate 27 | Apple シリコン | 27.2.1 で確認 |

バイナリの最小 OS は Intel が 10.15、Apple シリコンが 11.0。上表の未確認環境では、HAL ドライバの読み込みから USB 再生までの実機試験が残っている。

## ビルド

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
   make check          # ドライバのクロック、再生、再接続、DSP、設定、メーターの模擬試験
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

## 資料

| 資料 | 内容 |
| --- | --- |
| [インストール手順](docs/install-guide.md) | はじめての方向けの、準備から音が出るまでの全工程 |
| [設定パネル](docs/settings-panel.md) | `DS-DAC-100 Settings.app` の使い方 |
| [USB 転送設定](docs/usb-transfer.md) | パッケージに同梱する転送設定（`Transfer.plist`） |
| [再生診断](docs/diagnostics.md) | `dsdac-diag` の記録の内容と読み方 |
| [検証記録](docs/driver-verification.md) | 動作環境ごとの確認と、拡張機能の検証 |
| [開発者向けの資料](docs/development.md) | make のターゲット、開発用のツール、ソースの構成、配布 |
| [変更履歴](CHANGELOG.md) | 版ごとの変更 |
