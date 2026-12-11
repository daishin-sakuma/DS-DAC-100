# KORG DS-DAC-100 用 macOS ドライバ

DS-DAC-100 を「DS-DAC-100」というステレオ出力として Core Audio に登録する非公式ドライバ。システム音や音楽アプリから 24-bit PCM を再生できる。対応するサンプルレートは 44.1、48、88.2、96、176.4、192 kHz。

## 対象 macOS

KORG は DS-DAC-100 の純正ドライバを [Catalina 以降はサポート対象外](https://www.korg.com/jp/support/download/software/0/528/4476/) としている。0.1.4 のインストーラは次の macOS を対象とする。各 OS で利用できる CPU に対応する共通パッケージ。

| macOS | 対象 CPU | 実機での確認 |
| --- | --- | --- |
| Catalina 10.15 | Intel | 未実施 |
| Big Sur 11、Monterey 12、Ventura 13、Sonoma 14、Sequoia 15、Tahoe 26 | Intel / Apple シリコン | 未実施 |
| Golden Gate 27 | Apple シリコン | 27.2.1 で確認 |

バイナリの最小 OS は Intel が 10.15、Apple シリコンが 11.0。上表の未確認環境では、HAL ドライバの読み込みから USB 再生までの実機試験が残っている。

## インストールと再生

1. 対象の Mac で `dist/DS-DAC-100.pkg` を開き、インストーラの指示に従う。Apple シリコン用と Intel 用を両方含む。パッケージはローカル作成の未署名版。ドライバ本体にはアドホック署名がある。
2. USB で本体をつなぐ。サウンド出力の一覧に表示されるまで数秒待つ。初回のインストール後に表示されない場合は、開いている作業を保存して Mac を再起動する。
3. Golden Gate は「システム設定」、Big Sur・Monterey は「システム環境設定」から「サウンド」→「出力」→「DS-DAC-100」を選ぶ。音量は本体前面のつまみで調節する。アプリ側に出力先設定がある場合はアプリ内でも選択できる。
4. PCM のレートを指定するには「Audio MIDI 設定」で「DS-DAC-100」のフォーマットを変更する。

## ステレオ DSF の直接再生

ドライバをインストールした Mac に `dist/DSF` フォルダを丸ごとコピーする。他のアプリでの DAC 再生を停止してから、フォルダ内の `DSFを再生.command` をダブルクリックし、DSF ファイルを選ぶ。終了はターミナルで Control-C。専用プレーヤーが 2.8224 MHz または 5.6448 MHz の DSD を USB に直接転送する。システムの出力デバイスが扱うフォーマットは PCM。AudioGate 固有の DSD API、DoP および DFF は未対応。

## 検証結果

| 環境 | 確認内容 |
| --- | --- |
| Apple シリコン・Golden Gate 27.2.1 | 実機を初期化し、システムのサウンド出力一覧に登録。インストール済みドライバで PCM の全 6 レートについて再生開始・I/O・停止を確認。48 kHz の左右同相信号で、直接再生と通常の Core Audio 再生の両方をヘッドホンでユーザーが聴取。 |
| Golden Gate・DSF | DSD64 と DSD128 のステレオ無音 DSF 各 1 秒で、USB 転送と機器からのフィードバックを確認。音楽データの聴取・ビット精度は未検証。 |
| Intel・Big Sur 11 / Monterey 12 | x86_64 スライスの最小 OS は 0.1.4 で 10.15。Rosetta 上の x86_64 診断ツールが実機を検出。対象 OS を搭載した Intel Mac でのインストール・聴取は未検証。 |

0.1.1 では、USB 転送が期限に遅れた際に送信が終了する問題を修正。旧版は 44.1 kHz の実機試験で約 9.7 秒後に停止した。修正版で直接 USB 転送を 60 秒間、インストール済み Core Audio 経由の再生を 90 秒間確認した。再試験は `build/test-system --seconds 90`。

0.1.2 では、再生中に USB 接続が一時的に途切れた場合に再接続を待ち、復帰時に古い音声を破棄する。USB 音声転送の完了待ちに 1 秒の上限を設け、期限を過ぎた場合は入出力の転送を中止する。PCM 入力の NaN と正負の無限大は、そのサンプルだけ無音に変換する。これらの条件は `make check` で模擬試験できる。Golden Gate 27.2.1 でインストール済みの 0.1.2 から実機へ 192 kHz の無音 PCM を 90 秒間送信し、送信完了 17,282,764 ステレオフレーム、欠落マイクロフレーム 0 を記録した。

0.1.3 では、PCM 再生を開始するときに DAC のミュートを解除し、120 ミリ秒間無音を送ってから Core Audio の再生を開始する。短い通知音の先頭が欠ける症状への対策。

数時間にわたる連続再生、スリープ復帰、左右の分離、アナログ出力の測定は未検証。

## 取り外し

ほかのサウンド出力に切り替える。Finder の「移動」→「フォルダへ移動」で `/Library/Audio/Plug-Ins/HAL/` を開き、`DSDAC.driver` だけをゴミ箱に移動して Mac を再起動する。

## ビルドと診断

プロジェクト直下に元の `AudioGate4_and_USBAudioDevice_Setup_r4.dmg` を置く。Xcode Command Line Tools と Git がある環境で、`make package` により診断・直接再生ツール、HAL バンドル、インストーラをビルドできる。初回は libASPL の固定リビジョンを取得する。公式インストーラをマウントして KORGUA の SHA-256 を照合し、内蔵ファームウェアを読み出す。デバイスの識別子は `0944:0207`、USB 製品文字列は `DS-DAC-10`。段階 1 で FX2 の RAM にローダーを転送し、段階 2 で FPGA とランタイムを設定し、段階 3 で FPGA 状態を照合する。旧カーネル拡張のインストールは不要。

`build/probe` は USB 記述子と起動段階を表示する。`make build/test-system` の後、`build/test-system` は既定の出力を変えずにインストール済みドライバを無音で試験する。`build/test-system --tone` は約 6 秒間、低い音と高い音を交互に送る。

[公式ダウンロード](https://www.korg.com/jp/support/download/product/0/276/) · [libASPL](https://github.com/gavv/libASPL) · [Sony DSF 仕様](https://dsd-guide.com/sonys-dsf-file-format-spec)

## 0.2.0 の USB 転送設定

通常の `make package` は現行値を維持する。設定を変更する場合は `config/Transfer.plist` をコピーし、`Profile` を選ぶ。変更した設定を含めてビルドすると、ドライバと同じ署名済みバンドルに設定が入る。

| Profile | バッチ長 | キュー深さ | 先行予約 | PCM 開始待ち |
| --- | ---: | ---: | ---: | ---: |
| Standard | 8 ms | 6 | 8 ms | 120 ms |
| LowLatency | 4 ms | 5 | 4 ms | 120 ms |
| Stable | 8 ms | 10 | 12 ms | 120 ms |
| Custom | 4–8 ms | 4–12 | 4–24 ms | 0–1000 ms |

`Custom` では `BatchMs`、`QueueDepth`、`ScheduleLeadMs`、`PCMWarmupMs` を整数で指定する。範囲外や欠落した値は、その項目の標準値を使う。通知音の頭が欠ける場合は PCM 開始待ちを標準の 120 ms に戻す。バッチ長とキュー深さの積は転送予約量の目安で、出力遅延の実測値とは異なる。

```sh
cp config/Transfer.plist ./Transfer.local.plist
# Transfer.local.plist の Profile または Custom の値を編集
DSDAC_TRANSFER_SETTINGS="$PWD/Transfer.local.plist" make package
```

生成された `dist/DS-DAC-100.pkg` をインストールして Mac を再起動すると反映される。同じ版の別設定へ切り替える場合もパッケージを入れ直す。診断ログには USB 期限超過、予約やり直し、使用設定と、リングバッファから破棄・無音補完したフレーム数が出る。無音補完にはストリーム開始時にアプリから音声がまだ届いていない区間も含まれる。

```sh
log show --last 10m --style compact --predicate 'sender == "DSDAC" AND eventMessage BEGINSWITH "DS-DAC"'
```
