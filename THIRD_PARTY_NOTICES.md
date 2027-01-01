# Third-party notices / 同梱物のライセンス

このプロジェクトのソースコードと資料は [MIT License](LICENSE) です（Copyright (c) 2026-2027 Daishin Sakuma）。設定パネルのアイコン（`assets/SettingsIcon.icns`）と紹介ページの画像も、このプロジェクトのものです。

次のものは第三者の著作物で、それぞれのライセンスに従います。

The project's own source code and documentation are under the [MIT License](LICENSE). The components below belong to third parties and keep their own licences.

| もの / Component | 使っている所 / Used in | 著作権 / Copyright | ライセンス / Licence | 全文 / Full text |
| --- | --- | --- | --- | --- |
| [libASPL](https://github.com/gavv/libASPL)（固定リビジョン `633e0f7`） | ドライバに静的リンク / linked into the driver | Victor Gaydov and contributors。一部は Apple Inc. のサンプルコードに由来 / parts derive from Apple sample code | MIT、Apple のサンプルコードのライセンス（2012 年版・2020 年版） | ビルド時に取得する `build/libASPL/LICENSE`、`LICENSE.apple2012`、`LICENSE.apple2020` |
| [Noto Sans JP](https://fonts.google.com/noto/specimen/Noto+Sans+JP) | 設定パネルの文字 / the settings panel's text | Adobe (Reserved Font Name 'Source') | SIL Open Font License 1.1 | [`assets/NotoSansJP/OFL.txt`](assets/NotoSansJP/OFL.txt) |
| [Heroicons](https://heroicons.com) | 設定パネルのアイコン 6 点 / six icons in the settings panel | Tailwind Labs, Inc. | MIT | [`assets/Heroicons/LICENSE.txt`](assets/Heroicons/LICENSE.txt) |

## できあがるものに入るライセンス文 / What the built products carry

| できあがるもの / Product | 入っているライセンス文 / Licence texts inside |
| --- | --- |
| `DSDAC.driver`（`dist/DS-DAC-100.pkg` がインストールするドライバ） | `Contents/Resources/Licenses/`：このプロジェクト（`DS-DAC-100.txt`）と libASPL（`libASPL-LICENSE*.txt`） |
| `DS-DAC-100 Settings.app` | `Contents/Resources/Licenses.txt`（このプロジェクト、Noto Sans JP、Heroicons）。メニューの「DS-DAC-100設定パネルについて」で表示。フォントとアイコンのフォルダにも、それぞれのライセンス文が入る |
| `DS-DAC-100 Installer.app` | `Contents/Resources/Licenses.txt`（このプロジェクト、libASPL）。メニューの「このアプリについて」で表示。中のドライバにも、上と同じ `Licenses/` が入る。KORG のファームウェアは入らない |
| `dsdac-diag` と開発用のツール | このプロジェクトのコードだけでできている。第三者のコードは入らない |

## このライセンスの対象でないもの / Not covered

- **KORG のファームウェア**：このリポジトリには入っていません。ビルドのときに、利用者が KORG から入手した公式インストーラから取り出します。株式会社コルグの著作物で、MIT License の対象ではありません。ファームウェアが入ったインストーラ（`dist/DS-DAC-100.pkg`）やドライバを再配布しないでください。
  **KORG's firmware** is not in this repository. The build extracts it from the official installer that each user obtains from KORG. It belongs to KORG Inc. and is not covered by the MIT License. Do not redistribute an installer or driver that contains it.
- **商標**：KORG、DS-DAC、AudioGate は株式会社コルグの商標または登録商標です。MIT License は商標の使用を許諾しません。このプロジェクトは株式会社コルグとは関係がなく、同社の承認や支援を受けていません。
  **Trademarks**: KORG, DS-DAC and AudioGate are trademarks or registered trademarks of KORG Inc. The MIT License grants no trademark rights. This project is not affiliated with, endorsed by or supported by KORG Inc.
- **紹介ページの画像の文字**：`site/og-ja.png` と `site/og-en.png` の文字は [Zen Kaku Gothic New](https://fonts.google.com/specimen/Zen+Kaku+Gothic+New)（SIL Open Font License 1.1）で描いています。フォントのファイルは、このリポジトリに入っていません。
  The lettering in `site/og-ja.png` and `site/og-en.png` is set in Zen Kaku Gothic New (SIL Open Font License 1.1). The font files are not in this repository.
