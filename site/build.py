#!/usr/bin/env python3
"""Builds the project's web page (Japanese and English) into a folder.

    python3 site/build.py build/site

The page is published with GitHub Pages by .github/workflows/pages.yml.
Everything a visitor reads is in PAGES below; the FAQ there is also written
into the page's structured data, so the two cannot drift apart.
"""
import html
import json
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASE = "https://daishin-sakuma.github.io/DS-DAC-100/"
REPO = "https://github.com/daishin-sakuma/DS-DAC-100"
ISSUES = REPO + "/issues/new/choose"
# Paste the content of Google Search Console's "HTML tag" verification here.
GOOGLE_SITE_VERIFICATION = ""

PAGES = {
    "ja": {
        "path": "",
        "locale": "ja_JP",
        "title": "KORG DS-DAC-100 macOS ドライバ（非公式）｜Catalina 以降・Apple シリコン",
        "description": "macOS Catalina 以降でサポートが終わった KORG DS-DAC-100 を、Apple シリコンや Intel の Mac のサウンド出力として使えるようにする、無料・オープンソースの非公式ドライバ。24-bit PCM、44.1〜192 kHz。",
        "og": "og-ja.png",
        "name": "DS-DAC-100 macOS ドライバ",
        "nav": [("#features", "できること", ""), ("#install", "使い始めるまで", ""), ("#faq", "よくある質問", "opt"),
                (REPO, "GitHub", ""), ("en/", "English", "")],
        "eyebrow": "非公式・無料・オープンソース",
        "h1": ["KORG DS-DAC-100 用", "macOS ドライバ"],
        "lead": "macOS Catalina 以降でサポートが終わった DS-DAC-100 を、<strong>Mac のサウンド出力としてもう一度使える</strong>ようにします。Apple シリコンと Intel の Mac で、24-bit PCM を 44.1〜192 kHz で再生できます。",
        "cta": [(REPO + "/blob/main/docs/install-guide.md", "インストール手順を見る", "primary"), (REPO, "GitHub でソースを見る", "")],
        "note": "KORG 株式会社とは関係のない、個人が作った非公式のドライバです。",
        "shot_alt": "DS-DAC-100 設定パネルのイコライザー画面。5バンドの周波数特性のグラフと、フィルターの種類・周波数・ゲイン・Q の調整",
        "shot_caption": "付属の設定パネル。5バンドEQ、クロスフィード、補正FIR、USB 転送などを調整できます。",
        "sections": [
            ("why", "こんな症状の方へ", """
<ul class="symptoms">
<li>Mac を買い替えたら、または macOS を更新したら、DS-DAC-100 が使えなくなった。</li>
<li>USB でつないでも Mac が認識せず、サウンド出力の一覧に DS-DAC-100 が出ない。音が出ない。</li>
<li>Apple シリコンの Mac で DS-DAC-100 を使いたい。</li>
<li>KORG の純正ドライバが Catalina 以降に対応していないので、代わりを探している。</li>
</ul>
<p>KORG は「DS-DAC-10、DS-DAC-100、DS-DAC-100m は、macOS 10.15 Catalina以降ではサポートされません」と<a href="https://www.korg.com/jp/support/download/software/0/528/4476/">案内しています</a>。DS-DAC-100 は USB の標準的なオーディオ機器ではないので、ドライバがないと Mac につないでも認識されません。このドライバは、その間を埋めます。</p>
"""),
            ("features", "できること", """
<ul class="cols">
<li class="card"><h3>ふつうのサウンド出力として使える</h3><p>「システム設定」→「サウンド」→「出力」で「DS-DAC-100」を選ぶだけ。ブラウザや音楽アプリの音が、そのまま DAC から出ます。専用の再生アプリは要りません。</p></li>
<li class="card"><h3>24-bit PCM、44.1〜192 kHz</h3><p>44.1、48、88.2、96、176.4、192 kHz に対応。レートは「Audio MIDI 設定」で切り替えます。</p></li>
<li class="card"><h3>Apple シリコンと Intel</h3><p>両方で動く共通バイナリです。カーネル拡張は使いません。</p></li>
<li class="card"><h3>設定パネル</h3><p>ヘッドルーム、5バンドEQ、左右のレベル・極性・遅延、クロスフィード、補正FIR、SRC、ディザ、USB 転送を調整できます。</p></li>
<li class="card"><h3>途切れの診断</h3><p>音が途切れたときの状況を常に記録しています。あとから原因を調べられます。</p></li>
<li class="card"><h3>無料・ソース公開</h3><p>すべてのソースコードを GitHub で公開しています。入れるのはドライバ1つだけで、消せば元に戻ります。</p></li>
</ul>
"""),
            ("install", "使い始めるまで", """
<p>完成品のインストーラは配っていません。DS-DAC-100 のファームウェアは KORG のもので再配布できないため、KORG の公式ファイルを使って、手元の Mac でインストーラを作ります。全体で30分〜1時間ほどで、多くは待ち時間です。</p>
<ol class="steps">
<li><h3>Apple の開発用ツールを入れる</h3><p>ターミナルで <code>xcode-select --install</code> を実行します。無料です。</p></li>
<li><h3>ソースと KORG の公式インストーラを用意する</h3><p>このドライバのソースと、KORG のサイトにある <code>AudioGate4_and_USBAudioDevice_Setup_r4.dmg</code> をダウンロードし、同じフォルダに置きます。</p></li>
<li><h3>インストーラを作る</h3><p>ターミナルで <code>make package</code> を実行します。数分で <code>DS-DAC-100.pkg</code> ができます。</p></li>
<li><h3>インストールして、つなぐ</h3><p>できたインストーラを開いてインストールし、Mac を再起動します。DS-DAC-100 を USB でつなぎ、サウンド出力で「DS-DAC-100」を選びます。</p></li>
</ol>
<p style="margin-top:20px">ターミナルを使ったことがない方向けに、画面の操作をひとつずつ説明した<a href="%(repo)s/blob/main/docs/install-guide.md">インストール手順</a>があります。</p>
"""),
            ("support", "動作を確認した環境", """
<div class="table"><table>
<thead><tr><th>macOS</th><th>CPU</th><th>実機での確認</th></tr></thead>
<tbody>
<tr><td>Catalina 10.15</td><td>Intel</td><td>まだ</td></tr>
<tr><td>Big Sur 11、Monterey 12、Ventura 13、Sonoma 14、Sequoia 15、Tahoe 26</td><td>Intel / Apple シリコン</td><td>まだ</td></tr>
<tr><td>Golden Gate 27</td><td>Apple シリコン</td><td>27.2.1 で確認</td></tr>
</tbody></table></div>
<p style="margin-top:16px">Catalina 10.15 以降を対象に作っていますが、実機で確認できているのは1つの環境だけです。試した方は、動いた場合も動かなかった場合も、<a href="%(issues)s">動作報告</a>で教えてください。</p>
"""),
        ],
        "faq_title": "よくある質問",
        "faq": [
            ("macOS Catalina 以降の Mac で DS-DAC-100 は使えますか", "KORG の純正ドライバは使えません。このドライバを入れると、Mac のサウンド出力として使えます。Catalina 10.15 以降を対象に作っています。"),
            ("Apple シリコンの Mac で動きますか", "動きます。Apple シリコンの Mac（macOS 27.2.1）で、実機の再生を確認しています。"),
            ("Sonoma、Sequoia、Tahoe で動きますか", "対象に含めて作っていますが、実機では確認できていません。確認できているのは macOS 27.2.1 だけです。"),
            ("DS-DAC-100m、DS-DAC-10 でも使えますか", "確認できていません。このドライバがつながるのは、USB の識別子が <code>0944:0207</code> の機器だけで、確認したのは DS-DAC-100 です。お持ちの方は、「システム情報」→「USB」に出る製品 ID と製造元 ID を <a href=\"%(issues)s\">Issue</a> で教えてください。DS-DAC-10R と Nu I は、KORG の現行のドライバの対象です。"),
            ("DSD は再生できますか", "このドライバが DAC へ送るのは PCM です。DSD のファイルは、再生アプリで PCM に変換して再生してください。DSD のネイティブ再生には対応していません。"),
            ("AudioGate は必要ですか", "要りません。Mac のサウンド出力を使うアプリなら、どれでも使えます。KORG の古いドライバをインストールする必要もありません。"),
            ("なぜ完成品のインストーラを配っていないのですか", "DS-DAC-100 は、つなぐたびに Mac からファームウェアを受け取って動きます。このファームウェアは KORG のもので、再配布できません。そのため、KORG の公式インストーラを自分で入手し、手元の Mac でインストーラを作る方式にしています。"),
            ("無料ですか。Mac に何を入れますか", "無料です。入るのは <code>/Library/Audio/Plug-Ins/HAL/DSDAC.driver</code> の1つだけです。カーネル拡張は入れません。元に戻すときは、このファイルを消して再起動します。"),
            ("KORG の公式のソフトウェアですか", "いいえ。KORG とは関係のない個人が作った、非公式のドライバです。KORG のサポート対象ではありません。このドライバについて KORG に問い合わせないでください。"),
        ],
        "footer": [
            "<a href=\"%(repo)s\">GitHub</a> · <a href=\"%(repo)s/blob/main/docs/install-guide.md\">インストール手順</a> · <a href=\"%(repo)s/blob/main/CHANGELOG.md\">変更履歴</a> · <a href=\"%(repo)s/issues\">不具合・動作の報告</a>",
            "音を針とバーで見たい方へ：無料の VU・ラウドネスメーター <a href=\"https://ballistics-audio.vercel.app\">Ballistics</a> は、このドライバの計測値も表示できます。",
            "KORG、DS-DAC、AudioGate は株式会社コルグの商標または登録商標です。このプロジェクトは株式会社コルグとは関係がなく、同社の承認や支援を受けていません。",
        ],
    },
    "en": {
        "path": "en/",
        "locale": "en_US",
        "title": "KORG DS-DAC-100 macOS driver (unofficial) | Catalina and later",
        "description": "Free, open-source driver that makes the KORG DS-DAC-100 USB DAC work again on macOS Catalina and later, on Apple silicon and Intel. 24-bit PCM up to 192 kHz.",
        "og": "og-en.png",
        "name": "DS-DAC-100 macOS driver",
        "nav": [("#features", "Features", ""), ("#install", "Getting started", ""), ("#faq", "FAQ", "opt"),
                (REPO + "/blob/main/README.en.md", "GitHub", ""), ("../", "日本語", "")],
        "eyebrow": "UNOFFICIAL · FREE · OPEN SOURCE",
        "h1": ["macOS driver for the", "KORG DS-DAC-100"],
        "lead": "KORG's driver for the DS-DAC-100 stopped at macOS Mojave. This driver makes the DAC <strong>work again as an ordinary Mac sound output</strong> on Catalina and later, on Apple silicon and Intel, with 24-bit PCM at 44.1 to 192 kHz.",
        "cta": [(REPO + "/blob/main/docs/install-guide.en.md", "Read the install guide", "primary"), (REPO + "/blob/main/README.en.md", "View the source on GitHub", "")],
        "note": "An unofficial driver written by an individual. Not affiliated with or endorsed by KORG Inc.",
        "shot_alt": "Equalizer page of the DS-DAC-100 settings panel, with a 5-band frequency response graph and controls for filter type, frequency, gain and Q",
        "shot_caption": "The settings panel that comes with the driver: 5-band EQ, crossfeed, correction FIR, USB transfer and more. Its interface is in Japanese.",
        "sections": [
            ("why", "Is this your problem?", """
<ul class="symptoms">
<li>You upgraded macOS or bought a new Mac, and your DS-DAC-100 stopped working.</li>
<li>The DS-DAC-100 is plugged in, but the Mac does not recognise it and it is missing from the list of sound outputs.</li>
<li>You want to use a DS-DAC-100 with an Apple silicon Mac.</li>
<li>You are looking for a replacement for KORG's driver, which will not work with Catalina.</li>
</ul>
<p>KORG's release notes say the DS-DAC driver is <a href="https://www.korg.com/us/support/download/software/0/528/4477/">no longer supported on macOS 10.15 or later</a>. The DS-DAC-100 is not a USB Audio Class device, so without a driver the Mac does not see it at all. This project fills that gap.</p>
"""),
            ("features", "Features", """
<ul class="cols">
<li class="card"><h3>A normal sound output</h3><p>Choose "DS-DAC-100" under System Settings &gt; Sound &gt; Output. Audio from browsers and music apps plays through the DAC. No dedicated player is needed.</p></li>
<li class="card"><h3>24-bit PCM, 44.1 to 192 kHz</h3><p>44.1, 48, 88.2, 96, 176.4 and 192 kHz. Change the rate in Audio MIDI Setup.</p></li>
<li class="card"><h3>Apple silicon and Intel</h3><p>One universal binary for both. No kernel extension.</p></li>
<li class="card"><h3>Settings panel</h3><p>Headroom, 5-band EQ, per-channel level, polarity and delay, crossfeed, correction FIR, sample-rate conversion, dither and USB transfer tuning.</p></li>
<li class="card"><h3>Dropout diagnostics</h3><p>The driver keeps a record of what happened around every dropout, so the cause can be found afterwards.</p></li>
<li class="card"><h3>Free and open source</h3><p>All the source code is on GitHub. It installs a single driver; delete it and your Mac is as it was.</p></li>
</ul>
"""),
            ("install", "Getting started", """
<p>There is no ready-made installer. The DS-DAC-100's firmware belongs to KORG and cannot be redistributed, so you build the installer on your own Mac from KORG's official file. Allow 30 minutes to an hour, most of it waiting.</p>
<ol class="steps">
<li><h3>Install Apple's Command Line Tools</h3><p>Run <code>xcode-select --install</code> in Terminal. They are free.</p></li>
<li><h3>Get the source and KORG's official installer</h3><p>Download this driver's source and <code>AudioGate4_and_USBAudioDevice_Setup_r4.dmg</code> from KORG's site, and put them in the same folder.</p></li>
<li><h3>Build the installer</h3><p>Run <code>make package</code> in Terminal. A few minutes later you have <code>DS-DAC-100.pkg</code>.</p></li>
<li><h3>Install and connect</h3><p>Open the installer, install, and restart the Mac. Connect the DS-DAC-100 by USB and choose "DS-DAC-100" as the sound output.</p></li>
</ol>
<p style="margin-top:20px">Never used Terminal? The <a href="%(repo)s/blob/main/docs/install-guide.en.md">install guide</a> explains every click.</p>
"""),
            ("support", "Tested systems", """
<div class="table"><table>
<thead><tr><th>macOS</th><th>CPU</th><th>Tested on real hardware</th></tr></thead>
<tbody>
<tr><td>Catalina 10.15</td><td>Intel</td><td>Not yet</td></tr>
<tr><td>Big Sur 11, Monterey 12, Ventura 13, Sonoma 14, Sequoia 15, Tahoe 26</td><td>Intel / Apple silicon</td><td>Not yet</td></tr>
<tr><td>Golden Gate 27</td><td>Apple silicon</td><td>Yes, on 27.2.1</td></tr>
</tbody></table></div>
<p style="margin-top:16px">The driver is built for Catalina 10.15 and later, but only one system has been tested with a real DS-DAC-100. If you try it, please send a <a href="%(issues)s">compatibility report</a>, whether it worked or not.</p>
"""),
        ],
        "faq_title": "FAQ",
        "faq": [
            ("Does the DS-DAC-100 work on macOS Catalina or later?", "Not with KORG's driver. With this driver it works as a Mac sound output. The driver is built for Catalina 10.15 and later."),
            ("Does it work on Apple silicon Macs?", "Yes. Playback has been confirmed with a real DS-DAC-100 on an Apple silicon Mac running macOS 27.2.1."),
            ("Does it work on Sonoma, Sequoia or Tahoe?", "It is built for them but has not been tested on them with real hardware. Only macOS 27.2.1 has been tested."),
            ("Does it work with the DS-DAC-100m or the DS-DAC-10?", "Unknown. The driver only attaches to the USB device <code>0944:0207</code>, and only the DS-DAC-100 has been tested. If you own one, please open an <a href=\"%(issues)s\">issue</a> with the Vendor ID and Product ID shown under System Information &gt; USB. The DS-DAC-10R and Nu I are covered by KORG's current driver."),
            ("Can it play DSD?", "The driver sends PCM to the DAC. Let your player convert DSD files to PCM. Native DSD playback is not supported."),
            ("Do I need AudioGate?", "No. Any app that plays through the Mac's sound output works. You do not need to install KORG's old driver either."),
            ("Why is there no ready-made installer?", "The DS-DAC-100 receives its firmware from the computer every time it is connected. That firmware belongs to KORG and cannot be redistributed, so you obtain KORG's official installer yourself and build the driver installer on your Mac."),
            ("Is it free? What does it install?", "It is free. It installs a single item, <code>/Library/Audio/Plug-Ins/HAL/DSDAC.driver</code>. There is no kernel extension. To remove it, delete that item and restart."),
            ("Is this official KORG software?", "No. It is an unofficial driver written by an individual with no connection to KORG. KORG does not support it; please do not contact KORG about it."),
        ],
        "footer": [
            "<a href=\"%(repo)s/blob/main/README.en.md\">GitHub</a> · <a href=\"%(repo)s/blob/main/docs/install-guide.en.md\">Install guide</a> · <a href=\"%(repo)s/blob/main/CHANGELOG.md\">Change log (Japanese)</a> · <a href=\"%(repo)s/issues\">Issues and compatibility reports</a>",
            "Like watching needles and bars? <a href=\"https://ballistics-audio.vercel.app\">Ballistics</a>, a free VU and loudness meter, can show this driver's measurements.",
            "KORG, DS-DAC and AudioGate are trademarks or registered trademarks of KORG Inc. This project is not affiliated with, endorsed by or supported by KORG Inc.",
        ],
    },
}


def version():
    with open(ROOT / "src/Info.plist", "rb") as f:
        return plistlib.load(f)["CFBundleShortVersionString"]


def modified():
    done = subprocess.run(["git", "-C", str(ROOT), "log", "-1", "--format=%cs"], capture_output=True, text=True)
    return done.stdout.strip() or "2027-01-01"


def plain(text):
    return html.unescape(re.sub(r"<[^>]+>", "", text))


def render(lang, page):
    fill = {"repo": REPO, "issues": ISSUES}
    url = BASE + page["path"]
    up = "../" if page["path"] else ""
    e = html.escape
    data = [
        {
            "@context": "https://schema.org",
            "@type": "SoftwareApplication",
            "name": page["name"],
            "description": page["description"],
            "url": url,
            "inLanguage": lang,
            "applicationCategory": "DriverApplication",
            "operatingSystem": "macOS 10.15 or later",
            "softwareVersion": version(),
            "isAccessibleForFree": True,
            "offers": {"@type": "Offer", "price": "0", "priceCurrency": "JPY"},
            "codeRepository": REPO,
            "downloadUrl": REPO + "/releases/latest",
            "image": BASE + page["og"],
            "screenshot": BASE + "settings-panel-equalizer.png",
        },
        {
            "@context": "https://schema.org",
            "@type": "FAQPage",
            "inLanguage": lang,
            "mainEntity": [
                {"@type": "Question", "name": q, "acceptedAnswer": {"@type": "Answer", "text": plain(a % fill)}}
                for q, a in page["faq"]
            ],
        },
    ]
    out = ["<!DOCTYPE html>", f'<html lang="{lang}">', "<head>", '<meta charset="utf-8">',
           '<meta name="viewport" content="width=device-width, initial-scale=1">',
           f"<title>{e(page['title'])}</title>",
           f'<meta name="description" content="{e(page["description"])}">',
           f'<link rel="canonical" href="{url}">']
    for other, p in PAGES.items():
        out.append(f'<link rel="alternate" hreflang="{other}" href="{BASE + p["path"]}">')
    out.append(f'<link rel="alternate" hreflang="x-default" href="{BASE + PAGES["en"]["path"]}">')
    if GOOGLE_SITE_VERIFICATION:
        out.append(f'<meta name="google-site-verification" content="{e(GOOGLE_SITE_VERIFICATION)}">')
    out += [
        '<meta property="og:type" content="website">',
        f'<meta property="og:site_name" content="{e(page["name"])}">',
        f'<meta property="og:title" content="{e(page["title"])}">',
        f'<meta property="og:description" content="{e(page["description"])}">',
        f'<meta property="og:url" content="{url}">',
        f'<meta property="og:locale" content="{page["locale"]}">',
        f'<meta property="og:image" content="{BASE + page["og"]}">',
        '<meta property="og:image:width" content="1280">',
        '<meta property="og:image:height" content="640">',
        '<meta name="twitter:card" content="summary_large_image">',
        f'<link rel="icon" type="image/png" href="{up}icon.png">',
        f'<link rel="apple-touch-icon" href="{up}icon.png">',
        f'<link rel="stylesheet" href="{up}style.css">',
    ]
    for block in data:
        out.append('<script type="application/ld+json">' + json.dumps(block, ensure_ascii=False).replace("</", "<\\/") + "</script>")
    out += ["</head>", "<body>", '<div class="wrap">', '<header class="top">',
            f'<a class="name" href="{url}">{e(page["name"])}</a>', "<nav>"]
    for href, label, cls in page["nav"]:
        out.append(f'<a href="{href}"' + (f' class="{cls}"' if cls else "") + f">{e(label)}</a>")
    out += ["</nav>", "</header>", "<main>", '<div class="hero">',
            f'<p class="eyebrow">{e(page["eyebrow"])}</p>',
            "<h1>" + "".join(f"<span>{e(line)}</span> " for line in page["h1"]).strip() + "</h1>",
            f'<p class="lead">{page["lead"]}</p>', '<div class="cta">']
    for href, label, cls in page["cta"]:
        out.append(f'<a class="{("btn " + cls).strip()}" href="{href}">{e(label)}</a>')
    out += ["</div>", f'<p class="note">{e(page["note"])}</p>',
            '<figure class="shot">',
            f'<img src="{up}settings-panel-equalizer.png" width="1600" height="1144" alt="{e(page["shot_alt"])}">',
            f'<figcaption>{e(page["shot_caption"])}</figcaption>', "</figure>", "</div>"]
    for ident, title, body in page["sections"]:
        out += [f'<section id="{ident}">', f"<h2>{e(title)}</h2>", (body % fill).strip(), "</section>"]
    out += ['<section id="faq" class="faq">', f"<h2>{e(page['faq_title'])}</h2>"]
    for q, a in page["faq"]:
        out += [f"<h3>{e(q)}</h3>", f"<p>{a % fill}</p>"]
    out += ["</section>", "</main>", "<footer>"]
    out += [f"<p>{line % fill}</p>" for line in page["footer"]]
    out += ["</footer>", "</div>", "</body>", "</html>", ""]
    return "\n".join(out)


def sitemap():
    lines = ['<?xml version="1.0" encoding="UTF-8"?>',
             '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">']
    for page in PAGES.values():
        lines += ["<url>", f"<loc>{BASE + page['path']}</loc>", f"<lastmod>{modified()}</lastmod>"]
        for other, p in PAGES.items():
            lines.append(f'<xhtml:link rel="alternate" hreflang="{other}" href="{BASE + p["path"]}"/>')
        lines.append("</url>")
    return "\n".join(lines + ["</urlset>", ""])


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: build.py <output folder>")
    out = Path(sys.argv[1])
    for lang, page in PAGES.items():
        folder = out / page["path"]
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "index.html").write_text(render(lang, page), encoding="utf-8")
    (out / "sitemap.xml").write_text(sitemap(), encoding="utf-8")
    here = Path(__file__).resolve().parent
    for name in ("style.css", "og-ja.png", "og-en.png", "icon.png"):
        shutil.copyfile(here / name, out / name)
    shutil.copyfile(ROOT / "docs/images/settings-panel-equalizer.png", out / "settings-panel-equalizer.png")
    (out / ".nojekyll").write_text("", encoding="utf-8")


if __name__ == "__main__":
    main()
