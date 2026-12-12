# sashimono-player

[指物 (Sashimono)](https://github.com/Coltsvanilla/sashimono) の動画・音楽プレーヤー。[Goose](https://github.com/aardappel/goose) で書いた。
A video and music player for the Sashimono Linux distribution, written in the Goose language.

- 映像・音楽の再生(H.264 / HEVC / VP9 / AV1、AAC / MP3 / Opus / Vorbis / FLAC ほか。FFmpeg のデコーダー)
- 字幕(srt / ass / ssa / vtt。埋め込みと、同じ名前の外部ファイル。libass で描く。mkv の添付フォントにも対応)
- 再生・一時停止・シーク・音量・全画面、音声と字幕のトラックの切り替え
- 再生リスト(同じフォルダーの動画・音楽)、フォルダーをたどってファイルを選ぶ画面
- 音楽は、表紙の画像とタイトル・アーティストを出す
- 日本語の画面(Noto Sans CJK JP)。窓と描画は Goose の gfx(SDL3 の GPU。Linux では Vulkan)、操作は ui(Nuklear)

## 使い方

```
sashimono-player [ファイル ...]
```

ファイルが 1 つなら、同じフォルダーの動画・音楽を再生リストにして、そのファイルから始める。2 つ以上ならその順番。なければ、ファイルを選ぶ画面が出る。

| キー | 動き |
|---|---|
| Space / クリック | 再生・一時停止 |
| ← → | 5 秒戻る・進む(Shift で 30 秒) |
| ↑ ↓ / ホイール | 音量 |
| M | 消音 |
| F / F11 / ダブルクリック | 全画面 |
| Esc | 全画面をやめる(そうでなければ終わる) |
| N / P | 次・前 |
| L / O | 再生リスト・ファイルを選ぶ |
| S / A | 字幕・音声を切り替える |
| Q | 終わる |

試験用の引数: `--frames N`、`--shot 出力.png`、`--nobar`、`--seek 秒`、`--sub 番号`、`--panel 0|1|2`、`--cwd フォルダー`。

## 作り方

必要なもの: Goose(`-DGOOSE_BUILTIN_LIBS=gfx` で作ったもの。gfx、audio、ui が入っている)、FFmpeg(libavformat・libavcodec・libswscale・libswresample・libavutil)、libass、Vulkan のドライバ(Mesa など)、Noto Sans CJK JP(`/usr/share/fonts/noto-cjk/NotoSansCJKjp-Regular.otf`。なければ Nuklear の内蔵フォントになり、日本語は出ない)。

```
goose build player.goose -o sashimono-player
```

`player.build` が、`media.c` と FFmpeg・libass のリンクを指定する。SDL3 は gfx の静的ライブラリから入る。
指物では `scripts/blfs/23-1-player.sh` がこれを作って入れ、`sashimono-player.desktop` とアイコンを置く。

## 構成

- `media.c` … FFmpeg(読み込み・復号・色の変換・音の変換)、libass(字幕)、SDL3 の audio stream(音)を、Goose から呼べる形(整数、浮動小数、先頭バイトへの参照と長さ)にした C の層。読み込みと復号は 1 本の作業スレッド、呼び出しはすべてメインスレッドから。時計は音が基準(音が止まったら壁時計に移る)
- `player.goose` … 窓、操作、再生リスト、ファイルを選ぶ画面
- `test/` … `media.c` の、画面なしの試験。`test/make-media.sh 出力先` で試験用のメディアを作り(ホストの ffmpeg)、`test/run-test.sh 出力先` で流す(`SDL_AUDIODRIVER=dummy`)

## ライセンス

このリポジトリのコードは MIT(`LICENSE`)。リンクするもの: FFmpeg(LGPL 2.1 以降の設定で。GPL や nonfree のものをつながない)、libass(ISC)、SDL3(zlib)、Nuklear(MIT / パブリックドメイン)、Goose の gfx(それぞれのライセンス)。
H.264・HEVC・AAC などは、特許のある形式。この中の FFmpeg は、再生(デコード)だけをする。

## 状態

0.1.0: 初版。画面なし(lavapipe)と、仮想マシンでの確認まで。実機での音、マウス操作、実機の GPU、重い動画の速さは、これから確かめる。
