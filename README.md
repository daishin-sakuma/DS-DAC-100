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

## DSDAC Studio

`make studio` または `make package` で、ドライバとは別に `dist/DSDAC Studio.app` をビルドする。使用中の Mac に DS-DAC-100 ドライバをインストールし、ほかのアプリで DS-DAC-100 の再生を止めてから、Studio でファイルを開く。音声は DS-DAC-100 へ直接送る。既定のシステム出力やシステム全体の DSP 設定は変更しない。

- **PCM 出力**。音源に合わせる、最大の整数倍、最大レート、6 種類の固定レートから選択する。音源に合う対応レートがなく、別の規則も適用できない場合は 48 kHz を使う。同じ入出力レートでは SRC を省略する。
- **フィルター**。ウィンドウ付き sinc のカットオフ、阻止帯域の設計値、タップ数、線形・中間・最小位相を A/B ごとに設定できる。阻止帯域の実効値はタップ数や変換比にも依存する。応答グラフは固定の 44.1 kHz 入力を使ったデジタル処理のプレビュー。外部 IR や DAC のアナログ出力は含まない。
- **音作り**。ピーキング EQ 1 バンド、ヘッドルーム、バランス、クロスフィード、モノラル、左右入替、極性反転、24 ビット TPDF ディザー。出力レート換算で 16,384 フレーム以下のモノラルまたはステレオの補正 IR を読み込める。畳み込みは左右独立で、末尾は音源の長さで切りそろえる。
- **A/B**。再生前に両プロファイルを処理し、同じ再生位置で 10 ms のクロスフェードで切り替える。音量合わせを選ぶと全曲 RMS の大きい方を下げる。クリップ候補件数はこの補正前のサンプル数。プロファイル編集は次回の再生に反映される。再生時と終了時に設定を保存する。
- **USB 転送**。PCM 再生ではドライバ設定、標準、低遅延、安定優先を選べる。ドライバ設定を選ぶとバンドル内のカスタム値も引き継ぐ。
- **DSF**。ステレオ DSD64/128 をネイティブで再生する。PCM のフィルター・EQ・A/B を適用せず、ドライババンドルの USB 設定を使う。
- **処理サイズ**。PCM の A/B はメモリ上に生成する。入力 1,600 万フレーム、変換後は各プロファイル 3,200 万フレームまで。マルチチャンネル PCM、ストリーミングサービス連携、曲間ギャップレス切替は未対応。

`make check-studio` は SRC の帯域外抑制、各位相でのレベル、EQ ゲイン、IR の畳み込みを試験する。

### フロントパネル

Studio はタイトルバーのない独立したフロントパネルとして表示する。0.4.3 は銀色の筐体、ガラス窓、音量ノブを一枚の正面素材に収め、メーターの針と再生表示を重ねる。筐体の空いている部分をドラッグして移動できる。フロントパネルには、音源名、再生状態、PCM 出力レート、再生位置、左右の VU メーターを表示する。メーターは A/B 比較後、音量ノブより上流の PCM 信号から計算する。0.4.4 の既定値は 1 kHz・−18 dBFS の正弦波ピークで 0 VU。詳細設定で表示専用の入力ゲインを変更できる。規格、実装、検証は [VU メーターの技術資料](docs/vu-meter.md) を参照。ヘッドホン端子の実測レベルは、DS-DAC-100 本体のつまみや接続先にも依存する。

PCM LEVEL ノブは上下にドラッグ、スクロール、矢印キーで操作できる。初期値は −24 dB、範囲は −60〜0 dB。設定は次回起動時に復元する。PCM の一時停止中は無音を送信し、再開時に同じストリームを使う。ネイティブ DSD の再生中は、音量ノブ・PCM メーター・一時停止を無効にする。DSD のヘッドホン音量は本体側で調整する。

「設定」ボタンまたは `⌘,` で別ウィンドウを開くと、フィルター、EQ、補正 IR、USB 転送設定、応答グラフを利用できる。終了は `⌘Q`。A/B の切り替えはプレーヤー面から行える。


## Audio Meter

`make monitor` は、DSDAC Studio とは別の `dist/Audio Meter.app` を作成する。macOS 11.0 以降の Apple シリコン／Intel Mac をビルド対象とする。14.2 以降は Core Audio タップが既定で、11.0〜14.1 は BlackHole 2ch の入力を使用する。ビルドと使用に DS-DAC-100、KORG の配布ファイル、ドライバのインストールは不要。

1. macOS 14.2 以降では Audio Meter を起動し、初回のシステムオーディオ収録を許可する。macOS 11.0〜14.1 では、下記の BlackHole 手順を行う。
2. いつものアプリで再生する。Core Audio のシステム再生ステレオミックスを測る。音声を加工、保存、送信したり、出力先を変更したりしない。
3. **INPUT TRIM** は −30〜+12 dB。メーターの感度だけを変更し、ダブルクリックで 0 dB に戻す。**TP** でサンプルピークと 4 倍補間による True Peak 推定を切り替え、**0 VU** で −18／−20 dBFS の校正値を選ぶ。メニューから「常に手前に表示」（⌘T）または「オーディオの監視を再接続」（⌘R）を選べる。

左右の VU の針と PEAK／TP、CLIP は独立している。PEAK／TP は −1 dBFS／dBTP 以上で黄、TP は 0 dBTP 超で赤。Audio Meter の **CLIP** は、取り込んだ PCM がフルスケールに達したことを示す。システムミックスより前のクリッピングや、DAC のアナログ出力の飽和は測れない。Core Audio を経由しない Studio の直接 USB 再生も対象外。

`make check-monitor` で左右の校正、ゲイン、ピーク検出、フルスケール表示、True Peak 推定と入力サンプルが書き換わらないことを試験できる。



### Big Sur、Monterey、Ventura、Sonoma 14.0〜14.1

1. [公式配布ページ](https://existential.audio/blackhole/)から **BlackHole 2ch** を入れる。インストーラの指示に従い、必要に応じて再起動する。
2. 「Audio MIDI設定」左下の「＋」から「複数出力装置を作成」を選ぶ。普段聞いているスピーカーまたは DAC を主装置にし、**BlackHole 2ch** も有効にする。両方のレートを揃え、BlackHole 側のドリフト補正を有効にする。
3. 再生アプリの出力先、または Mac の「サウンド」→「出力」を作成した複数出力装置にする。BlackHole 単体を出力先にすると、スピーカーに音が出ない。
4. Audio Meter を起動する。macOS にマイク入力の許可を求められたら許可する。この経路で開く入力は BlackHole 2ch のみ。起動後に BlackHole を追加した場合は、⌘R で再接続する。

Audio Meter は再生先の変更や複数出力装置の作成を自動で行わない。複数出力装置を使うと、OS の音量キーが使えない場合がある。その場合は再生アプリ、DAC、または各機器の音量調整を使う。macOS 14.2 以降でもアプリのメニューで BlackHole 経路を選べる。[BlackHole の複数出力設定](https://github.com/ExistentialAudio/BlackHole/wiki/Multi-Output-Device) · [Apple の Audio MIDI 設定ガイド](https://support.apple.com/guide/audio-midi-setup/ams7c093f372/mac)

Intel 版の最小 OS と新 API の弱リンクをビルド成果物で確認済み。Big Sur／Monterey の実機および BlackHole からの実音声取り込みは未検証。

## ほかの Mac で使う・配布する

`make app-zips` はアイコンを含むユニバーサルアプリをビルドし、`dist/DSDAC-Studio.zip` と `dist/Audio-Meter.zip` を作る。受け取った Mac で ZIP を解凍し、取り出した `.app` を「アプリケーション」フォルダへ移動して開く。

| アプリ | 初回の準備 |
| --- | --- |
| DSDAC Studio | Intel は Catalina 10.15 以降、Apple シリコンは Big Sur 11 以降がビルド対象。使用する Mac に DS-DAC-100 用のドライバを入れ、USB で本体を接続する。アプリ ZIP にドライバと KORG のファームウェアは入っていない。 |
| Audio Meter | Intel・Apple シリコンともに macOS 11.0 以降がビルド対象。14.2 以降はシステムオーディオ収録の許可、11.0〜14.1 は BlackHole 2ch と複数出力の設定が必要。 |

ローカルビルドはアドホック署名で作成する。信頼できる相手から受け取った試用版を Gatekeeper が保留した場合は、[Apple の「Mac でアプリを安全に開く」](https://support.apple.com/ja-jp/102445)を参照。不特定多数への配布用は Developer ID Application で署名し、Apple の公証を行う。ドライバのインストーラを配布する場合は、Developer ID Installer と、同梱する KORG ファームウェアの再配布条件も別途確認する。[Apple の配布と公証の手順](https://developer.apple.com/jp/documentation/security/notarizing-macos-software-before-distribution)

### DS-DAC-100設定パネル

ドライバ用の独立したmacOSアプリです。オーディオの再生機能はありません。

1. `dist/DS-DAC-100.pkg`（0.3.0以降）をインストールし、`dist/DS-DAC-100 Settings.app` を開きます。
2. 左の一覧からカテゴリを選ぶか、⌘Fで項目名や説明に含まれる用語を検索します。検索結果から直接編集でき、カテゴリを移っても編集中の値は保持されます。動作や音への影響、設定範囲を各項目に表示します。
   ゲインや遅延などはスライダーと数値欄で調整します。周波数などには対数目盛を使い、少数の整数候補はステッパーで1ずつ変更できます。短い選択肢は横並びで表示し、補正FIRは複数行の係数を貼り付けられます。
3. EQやチャンネル補正を使う場合は「PCM補正バイパス」をオフにします。「次回再生に適用」でドライバに保存され、次に開かれたオーディオストリームから反映されます。再生を停止しても出力を保持するアプリでは、アプリの終了や出力先の切り替えが必要です。

ヘッドルーム、5バンドEQ、左右レベル・極性・遅延・行列、クロスフィード、補正FIR、SRCの位相・通過帯域・減衰・タップ数、16/24ビット量子化とディザ、USBバッファ・転送・再接続を調整できます。診断欄は実際の入力／出力レートと、サンプルピーク、飽和候補、無音補填、破棄フレームの累計を表示します。「設定ファイルと復元」から、比較用の設定をplistに書き出せます。⌘Returnでも次回再生への適用を実行できます。ハードウェア内部のフィルターやDSD経路など、実機で制御方法を確認できていない項目はパネル内で状態を説明します。

`make driver-panel` でUniversalアプリと配布用ZIPを作成します。

「イコライザー」に5バンドを集約しています。グラフで番号をドラッグして周波数とゲインを動かし、バンド選択から種類・チャンネル・周波数・ゲイン・Qを調整できます。ゲインを持たないフィルターは周波数だけが動きます。グラフはEQ単体の合成応答の予測値です。

0.3.1でMid／Side EQ、短い4経路FIR、送信PCMのTrue Peak推定を追加しました。実機結果と追加測定の条件は [拡張機能の検証記録](docs/driver-verification.md) を参照してください。


Audio Meterのメニューで「音源：DS-DAC-100出力」を選ぶと、ドライバ0.3.6がUSBに送信するPCMのVU・瞬時サンプルピーク・PEAK・CLIPを表示します。下段のバーは各チャンネルのサンプルピークをdBFSで表示します。20 msの各区間でPCMサンプル絶対値の最大を求め、次の区間では新しい値に切り替えます。ピーク保持や戻りの平滑化は行わず、表示は毎秒60回更新を試みます。VUトリム、0 VU校正、TP切替は下段の値に作用しません。方式の参照は [Ardourのデジタルピークメーター資料](https://manual.ardour.org/meters/) と [Microsoftのチャンネル別ピークメーター仕様](https://learn.microsoft.com/en-us/windows/win32/api/endpointvolume/nf-endpointvolume-iaudiometerinformation-getchannelspeakvalues) です。設定パネルのDSPと24ビットパック処理を経た、アナログ変換前の値です。Core AudioタップやBlackHoleの入力は開きません。DSFの直接再生や他の出力機器を監視するときは、用途に合う別の音源を選択してください。


Audio Meter 0.3.7 の **METER SELECT** または「表示」メニューで下段を切り替えられます。DS-DAC-100出力のRMS・EBU R128・PPMにはドライバ0.3.7以降が必要です。

- **VU** は上段の針と同じ校正済みの値を表示します。
- **PEAK** は20 msごとのサンプルピークです。
- **RMS** は300 msの短時間RMSです。0 dBFSの基準はAES17と同じフルスケール正弦波です。
- **EBU R128** はステレオ合算の M（400 ms）、S（3秒）、I（積算）をLUFSで表示します。積算はK重み付け、−70 LUFSの絶対ゲートと−10 LUの相対ゲートを使い、ゲート境界を0.1 LU刻みで扱います。「表示」→「積算ラウドネスをリセット」で測定をやり直せます。ステレオ用の表示で、放送用適合認証やLRA測定は含みません。[EBU Tech 3341](https://tech.ebu.ch/publications/tech3341)
- **PPM** はType IIの立ち上がりと減衰を参考にした準ピークです。約10 msで80%へ達し、無音時は2.8秒で24 dB戻ります。目盛り単位はdBFSです。[EBUのメーター比較資料](https://tech.ebu.ch/docs/techreview/trev_297-spikofski_klar.pdf)
