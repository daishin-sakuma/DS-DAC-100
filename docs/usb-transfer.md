# USB 転送設定

0.2.0 で加えた、ドライバの USB 転送の設定。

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

生成された `dist/DS-DAC-100.pkg` をインストールして Mac を再起動すると反映される。同じ版の別設定へ切り替える場合もパッケージを入れ直す。ただし、`DS-DAC-100 Settings.app` で一度でも設定を適用すると、その保存値（Core Audio の設定保存領域）が優先され、パッケージに同梱した `Transfer.plist` は使われなくなる。その後は、転送の項目も設定パネルで指定する（「設定ファイルと復元」の「初期値に戻す」は同梱の `Transfer.plist` ではなく標準値に戻す）。診断ログには USB 期限超過、予約やり直し、使用設定と、リングバッファから破棄・無音補完したフレーム数が出る。0.3.8以降の無音補完は、再生開始後にバッファが不足したフレームを数えます。起動時と復帰時の先読み待ちは除きます。

```sh
log show --last 10m --style compact --predicate 'sender == "DSDAC" AND eventMessage BEGINSWITH "DS-DAC"'
```
