# 再生診断の設計と使い方

ドライバ 0.3.9 以降は、再生の途切れやエラーの原因を後から特定できるように、ドライバ内部の動きを常に記録する。この資料では、記録する内容、取り出し方、読み方を説明する。

## 何が起きたときに何が残るか

音が出るまでの経路は次の 3 段階で、記録もこの区切りに合わせている。

```
アプリ → Core Audio (HAL) ──書き込み──▶ リングバッファ ──読み出し──▶ USB 送信スレッド → DS-DAC-100
          IO スレッド                  (driver-ring.h)                  (playback.m)
```

| 症状 | 主な原因 | 記録されるもの |
| --- | --- | --- |
| 通知音やほかのアプリの再生開始・終了でプチッ | IO バッファの小さいクライアントが加わり、Core Audio の書き込みが 1 周期分遅れた（0.3.9 初版で確認） | 毎秒統計の `MinWrite`/`MaxWrite` の変化（4096 → 512 など）、`MinWriteLeadMs` の低下、直前の `client-add` |
| プチッと一瞬途切れる | リングが空になった | `underrun` → `recovered`、`FloorMs` の上昇、毎秒統計の `MinLevelMs` |
| 同上 | Core Audio が IO 周期を飛ばした | `hal-gap`（足りない分を無音で補う）、`hal-overlap`、`hal-resync` |
| 同上 | USB 送信スレッドが動けなかった | `worker-stall`、`transport-late`、毎秒統計の `MaxLoopGapMs`。0.3.13 以降は `worker-stall` の直後に `floor-changed`（b=3）で安全余裕を止まった時間まで広げる |
| 数秒おきに一瞬音が飛ぶ（0.3.11〜0.3.13） | クロック補正が上限（+2000 ppm）に張り付き、たまった分を `align` で捨て続けた。0.3.14 で修正 | 数秒おきの `align`（a が 2,300 前後）、`ClockPPM` が +1000 ppm 以上のまま |
| 一時的に何度も途切れる（CPU 負荷が高いとき） | USB 送信スレッドの処理が時間枠を超え、実行が遅れた（0.3.10 で確認：Audio Meter の DS-DAC-100 出力解析が 8 ms あたり 1.4〜3 ms） | `worker-stall`、`transport-late`、毎秒統計の `MaxRenderMs`（1 ms を超えたら要注意）と `MaxLoopGapMs`、その後の `align` |
| 0.2〜0.5 秒止まる | USB 転送が失敗し、DAC を初期化し直した | `frame-error` / `enqueue-error` → `errors-persisted` → `transport-stop (FAILED)` → `reconnect` → `stream-restart` |
| 1 秒前後止まる | USB の応答が返らない | `timeout`、`clock-lost` |
| 歪む・割れる | フルスケールを超えた | `ClipCandidates`、`Peak`（途切れとは別） |
| ほかのアプリの再生開始で途切れる | クライアントの追加で IO の状況が変わった | `client-add` / `io-start` と、その前後の障害イベント |
| 動画の音と映像がずれる | Core Audio に知らせたレイテンシと実際の遅れの差（0.3.15 以降は安全余裕が再生中に広がった分は、その再生の終了後に反映） | `latency`（a=報告したフレーム数、b=サンプリングレート、c=安全余裕 µs）、`FloorMs` |
| Core Audio の再起動直後に再生を始めると鳴らない | 終了中の古いプロセスが USB 機器をつかんだまま（Exclusive open failed）。0.3.16 以降は最大 3 秒やり直す | `start-retry`（a=回数、b=play() の戻り値）、だめなら `io-start-failed` |
| 再生を始めたアプリが鳴らない | IO の開始に失敗した（DAC が応答しない、USB の取り合いなど）。そのクライアントは再生中に数えない | `io-start-failed`（クライアント ID、OSStatus、PID）、多くは `start-timeout` や `worker-stuck` と一緒 |

## 集め方

### 1. 途切れたらマークを付ける（任意）

```sh
dist/dsdac-diag mark "通知音でプチッ"
```

統合ログに `DS-DAC marker:` が時刻付きで残る。報告書では、この前後のイベントを見る。

### 2. レポートを作る

```sh
dist/dsdac-diag collect --minutes 30
```

`~/Library/Logs/DS-DAC-100/DS-DAC-diagnostics-日時/` とその ZIP を作る。数十秒かかる。`--out フォルダ` で出力先を変えられる。知らないオプションや、数でない `--minutes` は使い方を表示して終わる（終了コード 2）。

フォルダと ZIP の場所を表示して終了コード 0 で終わるのは、レポートができたことを確かめた後だけ。ZIP を読み戻し、`summary.md`、`diagnostics.json`、`audio-system.json` が入っていること、本人だけが読める権限になっていることを確かめる。フォルダを作れない、この 3 つのどれかを書けない、ZIP を作れない場合は、理由と対処を表示して終了コード 1 で終わる（場所は表示しない）。ログなど、なくてもレポートになるファイルを書けなかった場合は、レポートを作ったうえで、欠けたファイルを表示し、レポートの `missing.txt` にも書く。同じ秒に 2 つ実行しても、フォルダは別々になる（2 つめは名前の末尾に `-2` が付く）。

内容は次のとおり。

| ファイル | 内容 |
| --- | --- |
| `summary.md` | 要約。カウンタ、各障害の前後 3 秒のイベントと前後 2 秒の毎秒統計、余裕が最も少なかった 10 秒間、出力機器と再生中のプロセス |
| `diagnostics.json` | ドライバの診断値。直近 1,000 件のイベントと、直近 15 分の毎秒統計 |
| `settings.json` | ドライバに保存されている設定 |
| `audio-system.json` | すべての Core Audio 機器（レート、IO バッファ、セーフティオフセット、レイテンシ、既定の出力・通知音の出力）と、音を出しているプロセス |
| `log-dsdac.txt` | ドライバと USB 転送の統合ログ（`subsystem == "local.dsdac100"` などに一致する行） |
| `log-coreaudio.txt` | coreaudiod とドライバサービスのエラー、過負荷（overload）、グリッチ |
| `log-context.txt` | 通知音サーバとウィンドウの表示状態の変化（アプリ切り替えの目安） |
| `system.txt` | macOS、機種、負荷、温度、電源設定、CPU 使用率の高いプロセス、全プロセスの一覧（実行ファイルの名前だけ。引数は含めない） |
| `usb.txt` | DS-DAC-100 の USB レジストリと USB ツリー |
| `driver-install.txt` | インストール済みドライバの Info.plist、署名、同梱の転送設定 |

レポートには、Mac の機種と設定、動いているプログラムの名前、オーディオ機器と USB 機器、ドライバと Core Audio のログが入る。フォルダと ZIP は本人だけが読める権限（700 と 600）で作る。0.3.27 までは全プロセスの引数（コマンドライン）も入っていた。引数にはパスワードやトークン、ファイル名が含まれることがあるので、0.3.28 で外した。公開の場所に載せる前に、中身を確認する。

統合ログは macOS が数日で消すため、途切れたら早めに集める。

### 3. その場で見る

```sh
dist/dsdac-diag            # 現在の状態、カウンタ、直近の障害、直近 5 秒
dist/dsdac-diag watch      # イベントと毎秒統計を流し続ける（Control-C で終了）
```

ログを直接見る場合は次のとおり。

```sh
/usr/bin/log show --last 10m --info --style compact --predicate 'subsystem == "local.dsdac100"'
/usr/bin/log stream --style compact --predicate 'subsystem == "local.dsdac100"'
```

zsh では `log` が組み込みコマンドと重なるので、`/usr/bin/log` と書く。

## 記録の仕組み

- **イベント**: Core Audio の IO スレッドと USB 送信スレッドは、ブロックもログ出力もできない。そこで固定長の記録（種類、mach 時刻、整数 3 個）を、ロックを使わないリング（2,048 件）に書く。ドライバ内の背景スレッドが毎秒これを取り出す。
  - 障害は `os_log_error`、それ以外は `os_log` で `local.dsdac100` / `playback` に書く。
  - 取り出したイベントはメモリに 1,000 件まで保持する。
  - 取り出す前にリングが一周した場合は `LostEvents` に数える。
- **毎秒統計**: 両スレッドは計測値を原子的に加算するか、最大値・最小値で更新するだけ。背景スレッドが毎秒読み出してゼロに戻し、15 分（900 秒）分を保持する。ログには、障害のあった秒と 10 秒に 1 回だけ `DS-DAC stats` 行を書く。
- **クライアント**: Core Audio のクライアントの追加・削除と、クライアントごとの IO 開始・停止を、PID とバンドル ID 付きで記録する。どのアプリが鳴らし始めた直後に途切れたかを突き合わせられる。
- **libASPL のトレース**: 0.3.8 までは、プロパティの呼び出しを毎秒数百行ログに出していた。負荷になるので無効にした。

## 診断プロパティ

| セレクタ | 用途 |
| --- | --- |
| `'dcdg'`（`DSDACDiagnosticsProperty`） | カウンタと現在の状態。設定パネルが、ウィンドウが見えている間だけ毎秒読む |
| `'dcdx'`（`DSDACDiagnosticsDetailProperty`） | 上記に加えて `Events`、`History`、`Clients`。`dsdac-diag` が読む |

`'dcdx'` を読むと、その時点までのイベントが `Events` に入る。`History` に 1 秒分を足すのは、背景スレッド（毎秒）とストリームの停止だけ。0.3.27 までは `'dcdx'` を読むたびに計測中の 1 秒を締めていたので、`dsdac-diag watch` のように続けて読むと、1 秒に満たない記録で 15 分の履歴が早く押し出され、ログの行も増えていた。

これらのプロパティと設定（`'dcst'`）は、Core Audio のプロパティとして公開している。この Mac にログインしているユーザーのプロセスなら、どれでも読める。設定は書き込める（書けるのはスキーマにある項目と範囲だけ）。診断値には、再生中のアプリの PID とバンドル ID が入る。呼び出し元を確かめる仕組みは Core Audio のプラグインにはなく、ドライバは coreaudiod のサンドボックス内で動くので、利用者を限る処理は入れていない。複数人で使う Mac では、他のユーザーのプロセスからも読み書きできる点に注意する。

主なキーは次のとおり。

| キー | 意味 |
| --- | --- |
| `DriverVersion`, `DiagnosticsVersion` | ドライバの版と診断形式の版（現在 2） |
| `SessionStart`, `Now` | ストリームの開始時刻と現在時刻（UNIX 秒） |
| `InputRate`, `OutputRate` | Core Audio 側のレートと DAC へ送るレート |
| `LagMs` | 読み出し位置が Core Audio の現在時刻からどれだけ遅れているか。制御の対象 |
| `LevelMs` | 現在のリング残量。Core Audio の書き込みの先行分を含むため、IO バッファの大きさで変わる。読む間に書き込み位置と読み出し位置が動いて、同じ瞬間の値が取れなかったときは `-1`（欠測） |
| `SettingsLoaded` | ドライバが、保存済みの設定を Core Audio の保存領域から読み込んだか |
| `SettingsGeneration` | 設定の世代。設定を受け取るたびに 1 増える（0 は、一度も受け取っていない） |
| `SettingsSaved`, `SettingsSaveFailed` | 保存領域への書き込みが成功した最後の世代と、失敗した最後の世代。`SettingsSaved` が `SettingsGeneration` に達していれば、今の設定は保存済み。`SettingsSaveFailed` のほうが先に達していれば、今の設定は使われているが保存されておらず、Core Audio の再起動で元に戻る（もう一度設定すれば、書き込みをやり直す） |
| `StorageWriteFailures` | 保存領域への書き込みの失敗の累計。学習した値（クロックのずれ、安全余裕）の書き込みも含む |
| `FloorMs` | 安全余裕。残量の最小値をこの値以上に保つ |
| `RefillTargetMs` | 途切れから再開するまでに蓄える量 |
| `MaxWriteFrames` | このストリームで Core Audio が一度に書いた最大のフレーム数 |
| `ClockPPM` | Core Audio に報告している時計の補正量。DAC と Mac の時計のずれを吸収する |
| `BufferRecoveries` | リングが空になった回数 |
| `SilenceFrames` | 空になった瞬間に足りなかったフレーム数 |
| `RefillFrames` | 空になってから再開するまでに無音を出したフレーム数。実際に途切れた長さはこちら |
| `DiscardedFrames` | リングが満杯で捨てたフレーム数 |
| `RestartDiscardedFrames` | USB の再接続時に捨てた古い音声 |
| `HALGapFrames`, `HALOverlapFrames`, `HALResyncs` | Core Audio が飛ばしたフレーム数、重複したフレーム数、時刻の大きな飛び（100 ms 以上）の回数 |
| `TransportLate` | USB 送信が予定に間に合わず、予約し直した回数 |
| `TransportErrors` | isochronous 転送・予約・制御コマンドのエラー件数 |
| `WorkerStalls` | USB 送信スレッドが 3 バッチ分以上動けなかった回数 |
| `Reconnects` | USB ストリームを張り直した回数 |
| `ClipCandidates`, `Peak` | フルスケールを超えたサンプル数と最大値 |
| `LostEvents` | 取り出す前に上書きされたイベントの数 |
| `Settings` | このストリームで使っている設定 |

### 毎秒統計（`History` の各要素）

| キー | 意味 | 目安 |
| --- | --- | --- |
| `MinLagMs` / `MaxLagMs` | 読み出し位置の遅れの最小値と最大値 | 安全余裕（`FloorMs`）付近が正常。0 に近いと危険 |
| `MinWriteLeadMs` | Core Audio が書いたサンプルが、その再生時刻より最小で何 ms 早く届いたか | IO バッファの長さに近い値。負なら Core Audio が遅れている |
| `TimelineValid` | Core Audio の時刻で制御できたか | 偽なら残量の最小値で制御している（予備の方式） |
| `MinLevelMs` / `MaxLevelMs` | 読み出し後のリング残量の最小値と、書き込み後の最大値 | 参考値 |
| `Writes`, `WriteFrames`, `MinWrite`, `MaxWrite` | Core Audio の書き込み回数、フレーム数、1 回あたりの最小・最大 | 192 kHz・512 フレームなら毎秒約 375 回 |
| `MaxWriteGapMs` | 書き込みの最大間隔 | IO 周期（512 / 192 kHz = 2.7 ms）を大きく超えたら、Core Audio 側の遅れ |
| `Reads`, `ReadFrames`, `MaxReadGapMs` | USB 側の読み出し回数、フレーム数、最大間隔 | |
| `MaxLoopGapMs` | USB 送信ループの最大間隔 | バッチ長（標準 8 ms）の 3 倍を超えると `worker-stall` |
| `MaxRenderMs` | 1 バッチ分の音声を作る最大時間 | 1 ms 未満が正常 |
| `FloorMs`, `ClockPPM`, `Recoveries`, `Faults` | その時点の安全余裕、補正量、累計の復帰回数、その秒の障害件数 | |

### イベント

番号と引数は `src/diagnostic-events.h` で定義しており、レポートとの互換のため番号は変えない。`dsdac-diag` は、引数を名前付きの文に直して表示する。障害には `!` を付ける。

## 途切れへの対策（0.3.9）

0. **Core Audio の時刻に合わせて読み出す**（0.3.9 の再修正）: 0.3.9 初版を実機に入れて通知音を鳴らすと、次のことが記録された。
   - Amazon Music 再生中、Core Audio は 4,096 フレーム（192 kHz で 21 ms）ずつ書いていた。通知音のクライアントが加わると 512 フレームずつに変わった。
   - Core Audio は 1 IO 周期先の音を書くので、周期が短くなると同じサンプルが約 18 ms 遅れて届く。サンプルの欠落はないが、リング残量はその分だけ急に減り、8 ms の安全余裕を超えて空になった。
   - クライアントが去ると逆に残量が 18 ms 増え、補正が −1,300 ppm まで振れた。
   - Core Audio はバッファの大きさに関係なく、時刻 T のサンプルを T より前に書く。そこでドライバは、零時刻印から求めた Core Audio の現在時刻と、読み出すサンプルの時刻との差（遅れ）を制御する。この遅れは IO 周期が変わっても動かない。
   - 時刻が得られない間は、残量の最小値で制御する。
   - `tests/reconnect.mm` では、補正に追従する模擬 Core Audio を 40 秒安定させてから、4,096 ↔ 512 フレームを 3 秒ごとに切り替える。残量で制御すると 1 回途切れ、時刻で制御すると 0 回になることを確かめた。
1. **残量の最小値で時計を補正する**: 0.3.8 は残量の平均を 24 ms に保っていた。Core Audio は IO 周期ごとにまとめて書き、USB 側は 8 ms 分ずつまとめて読むので、残量はのこぎり波になる。書き込みの単位が大きいアプリや、一時的な遅れがあると谷が 0 に届いた。
   - 0.3.9 は谷（読み出し直後の最小値）を安全余裕以上に保つ。
   - 補正の効きを強め、学習した時計のずれを保存して、次のストリームや Core Audio の再起動後に引き継ぐ。
2. **安全余裕を自動で調整する**: 初期値は 8 ms。空になるたびに 4 ms ずつ広げ（最大 64 ms）、5 分間問題がなければ 1 ms ずつ戻す。
   - 再開までに蓄える量は、安全余裕 + USB 1 バッチ分（8 ms）+ Core Audio の最大書き込み量。
   - 設定の「再生開始の先読み」はこの量の下限として働く。
3. **Core Audio の時刻を確認する**: 書き込みには Core Audio のサンプル時刻が付く。飛びがあれば同じ長さの無音を入れ、残量の計算がずれないようにする。重複していれば読み飛ばす。どちらも記録する。
4. **途切れの境目を滑らかにする**: 空になる直前の数十サンプルを絞り、再開時は約 1 ms かけて音量を戻す。波形の途中で切れて出る「プチッ」を和らげる。
5. **USB 送信の優先度と失敗時の扱い**:
   - USB 送信スレッドをリアルタイム優先度にし、完了通知を高い優先度で受け取る。
   - 一時的な転送エラーでは再生を止めない。エラーが `ClockLossMs` を超えて続いた場合だけ再接続する。

## 拡張するとき

- イベントを増やす: `diagnostic-events.h` に番号・名前を追加し、障害なら `DSDACEventIsFault` にも加える。`diag.m` の `describe()` に説明を書く。引数に決まった値があるときは、`DSDACFloor*`・`DSDACTransport*` のように名前付きの定数を `diagnostic-events.h` に置く。
- IO スレッドと USB スレッドの描画の連鎖（リングの読み出し、DSP）からは `journal_.post()` と `atomicMax` / `atomicMin` だけを使う。ログ出力、確保、ロックは背景スレッド（`driver-publisher.h` の `DiagnosticsPublisher::publish`）で行う。
- `realtime` は USB 送信スレッドのリアルタイム優先度の結果。`granted` なら有効、`FAILED 46`（`KERN_NOT_SUPPORTED`）は要求が受け付けられたのに実際には効いていないこと（設定後に読み返して確かめる。0.3.25 以降）を表す。
- 試験: `tests/reconnect.mm` は、ドライバを読み込んで HAL の飛び・重複・時刻の飛び、空になったときの余裕の拡大、診断プロパティを確認する。`tests/driver-clock.cpp` は、44.1 / 48 / 192 kHz、書き込み単位 512 フレームと 50 ms、ずれ ±100 / ±400 ppm、周期的な 6 ms の停止で、2 時間分を模擬する。`tests/playback.m` は偽の USB バスで転送ループを動かし、エラーの許容と持続、`clock-lost`、転送の拒否、タイムアウト（そのあと DAC へ命令を送らないこと）、停止時の検査、リアルタイム優先度の確認を試す。`tests/driver-settings.m` は、同梱のスキーマで設定の検査（選択肢、範囲、FIR 係数）を試す。
