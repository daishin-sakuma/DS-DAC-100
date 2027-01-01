# 開発者向けの資料

ビルドの手順とインストールは [README](../README.md)、版ごとの変更は [変更履歴](../CHANGELOG.md) を参照。

## make のターゲット

| コマンド | 作るもの |
| --- | --- |
| `make package` | インストーラ、設定パネル、診断ツール一式 |
| `make check` | `make package` に加えてドライバの試験 |
| `make driver-panel` | 設定パネルと配布用 ZIP |
| `make site` | 紹介ページ（`build/site`） |

`make check` は、両アーキテクチャ向けに作る試験（再生、再接続、DSP、変換フィルター、メーター、設定）について、Apple シリコンの Mac に Rosetta があれば Intel 側も実行する。

インストーラの版番号は `src/Info.plist` の `CFBundleShortVersionString` から取る。`scripts/package.sh` は、パッケージに入れるドライバの拡張属性を消してから `pkgbuild` に渡し、できたパッケージに `._` で始まるファイルが 1 つでもあれば失敗する（`dist/DS-DAC-100.pkg` は置き換えない）。macOS はビルドで作ったファイルに `com.apple.provenance` を付け、`pkgbuild` はそれを `._` ファイルとして同梱する。拡張属性を復元しない環境に入れると、署名の対象でないファイルがバンドルに残る。`ditto --noextattr` や `COPYFILE_DISABLE=1` では消えない（macOS 27.3 で確認）。

libASPL は `build/libASPL.partial` に取得し、固定リビジョンをチェックアウトしてから `build/libASPL` へ移す。ビルドのたびに、リビジョンが固定のものであることと、ソースに変更がないことを確かめる。

## 紹介ページ

`site/build.py` が、日本語と英語の紹介ページ、`sitemap.xml`、検索エンジン向けの構造化データ（ソフトウェアの情報とよくある質問）を作る。文章はすべて `site/build.py` の `PAGES` にある。版番号は `src/Info.plist` から取る。`make site` で `build/site` に作り、`build/site/index.html` をブラウザで開いて確かめる。

`main` に push すると、`.github/workflows/pages.yml` が GitHub Pages（https://daishin-sakuma.github.io/DS-DAC-100/）へ公開する。Google Search Console の所有権の確認は、「HTML タグ」の方法で出る値を `site/build.py` の `GOOGLE_SITE_VERIFICATION` に入れる。

リンクを共有したときに出る画像は `site/og-ja.png` と `site/og-en.png`（1280×640）。README と紹介ページの画面写真は `docs/images/settings-panel-equalizer.png`。

## 開発用のツール

`build/probe` は USB 記述子と起動段階を表示する。デバイスの識別子は `0944:0207`、USB 製品文字列は `DS-DAC-10`。起動は 3 段階で、段階 1 で FX2 の RAM にローダーを転送し、段階 2 で FPGA とランタイムを設定し、段階 3 で FPGA 状態を照合する。

`make build/test-system` の後、`build/test-system` は既定の出力を変えずにインストール済みドライバを無音で試験する。`build/test-system --tone` は約 6 秒間、低い音と高い音を交互に送る。

[公式ダウンロード](https://www.korg.com/jp/support/download/product/0/276/) · [libASPL](https://github.com/gavv/libASPL)

## ソースの構成

| ファイル | 役割 |
| --- | --- |
| `src/driver.mm` | HAL プラグインの入口。以下のヘッダを1つの翻訳単位にまとめる |
| `src/driver-output.h` | 出力デバイスの処理。スレッド（HAL の IO・制御、USB 送信、メーター、診断、保存）の持ち主 |
| `src/driver-ring.h`、`driver-resampler.h`、`driver-timeline.h` | リングバッファ、サンプリングレート変換、Core Audio の時刻 |
| `src/driver-stream-config.h`、`driver-store.h` | 設定からストリームの構成を作る処理、設定と学習値の保存 |
| `src/driver-transport.h`、`driver-presence.h` | USB 送信スレッドの開始・再接続、DAC の接続監視 |
| `src/driver-meter.h`、`driver-publisher.h` | 外部メーター向けの計測値、診断の記録と公開 |
| `src/playback.m`、`src/usb.m` | USB の isochronous 転送、DAC の起動と制御 |
| `src/driver-dsp.c`、`src/pcm-dsp.c`、`src/monitor-meter.c`、`src/vu-meter.c` | DSP、変換フィルター、メーターの計算 |
| `src/driver-panel.m` と `src/panel-*.m`、`src/diag.m`、`src/driver-client.m` | 設定パネル、`dsdac-diag`、ドライバのプロパティを読む共通処理 |

ドライバのソース一覧は `scripts/driver-sources.mk` にあり、`Makefile` と `scripts/build-driver.sh` が共有する。

## ほかの Mac で使う・配布する

`make driver-panel` は設定パネルのユニバーサルアプリと `dist/DS-DAC-100-Settings.zip` を作る。受け取った Mac で ZIP を解凍し、取り出した `.app` を「アプリケーション」フォルダへ移動して開く。使う Mac には DS-DAC-100 のドライバを入れておく。

ローカルビルドはアドホック署名で作成する。信頼できる相手から受け取った試用版を Gatekeeper が保留した場合は、[Apple の「Mac でアプリを安全に開く」](https://support.apple.com/ja-jp/102445)を参照。不特定多数への配布用は Developer ID Application で署名し、Apple の公証を行う。ドライバのインストーラを配布する場合は、Developer ID Installer と、同梱する KORG ファームウェアの再配布条件も別途確認する。[Apple の配布と公証の手順](https://developer.apple.com/jp/documentation/security/notarizing-macos-software-before-distribution)
