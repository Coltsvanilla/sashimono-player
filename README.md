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
sashimono-player --help | --version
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

必要なもの: Goose(`-DGOOSE_BUILTIN_LIBS=gfx` で作ったもの。gfx と ui が入っている)、FFmpeg(libavformat.so.63・libavcodec.so.63・libswscale.so.10・libswresample.so.7・libavutil.so.61)、libass(libass.so.9)、PulseAudio か PipeWire の PulseAudio 互換(libpulse-simple.so.0)、Vulkan のドライバ(Mesa など)、Noto Sans CJK JP(`/usr/share/fonts/noto-cjk/NotoSansCJKjp-Regular.otf`。なければ Nuklear の内蔵フォントになり、日本語は出ない)。

```
goose build player.goose -o sashimono-player
```

C のコードはない。FFmpeg、libass、PulseAudio は、`media.goose` が共有ライブラリのまま `extern` で呼ぶ(`libavformat.so.63` などの名前で、起動のときに開く)。
指物では `scripts/blfs/23-1-player.sh` がこれを作って入れ、`sashimono-player.desktop` とアイコンを置く。

## 構成

- `media.goose` … 映像・音・字幕の中身。FFmpeg(読み込み・復号・色の変換・音の変換)、libass(字幕)、PulseAudio の libpulse-simple(音)を呼ぶ。作業は 3 つ: メイン(窓、操作、時計、映像の変換、字幕)、復号(ファイルを読んで復号する)、音(PulseAudio に書く)。Goose の作業スレッドはメモリを共有せず、型ごとの待ち行列で値を渡し合う。シークのたびに「世代」を増やして、古い世代の映像・音・字幕を捨てる。時計は音が基準(いま鳴っている音の時刻。音が止まったら壁時計に移る)
- `cmem.goose` … C のメモリの読み書き(libc の memcpy)。FFmpeg と libass の構造体は、Goose から中が見えないので、位置を足したアドレスを読み書きして使う
- `ffmpeg.goose` … 共有ライブラリの関数の宣言(`extern "libavformat.so.63" { ... }` など)
- `ffconst.goose` … 構造体の中の位置と定数。**手で直さない**。`tools/gen-ffconst.c` が、FFmpeg と libass のヘッダーから作る(`gcc tools/gen-ffconst.c -o gen-ffconst && ./gen-ffconst > ffconst.goose`)。FFmpeg を入れ替えて、so の番号や構造体の並びが変わったら、作り直して、`ffmpeg.goose` の so の名前も合わせる
- `player.goose` … 窓、操作、再生リスト、ファイルを選ぶ画面
- `test/` … `media.goose` の、画面なしの試験。`test/make-media.sh 出力先` で試験用のメディアを作り(ホストの ffmpeg)、`test/run-test.sh 出力先` で流す

## ライセンス

このリポジトリのコードは MIT(`LICENSE`)。呼ぶもの: FFmpeg(LGPL 2.1 以降の設定で。GPL や nonfree のものをつながない)、libass(ISC)、libpulse-simple(LGPL 2.1 以降。共有ライブラリを実行のときに開くだけ)。リンクするもの: SDL3(zlib。gfx に静的に入っている)、Nuklear(MIT / パブリックドメイン)、Goose の gfx(それぞれのライセンス)。
H.264・HEVC・AAC などは、特許のある形式。この中の FFmpeg は、再生(デコード)だけをする。

## 状態

0.2.1: `--help` と `--version` を足した。0.2.0 までは、知らない引数をファイル名とみなして、窓を開いていた。
0.2.0: C の層(media.c)をなくして、Goose だけにした。音は SDL3 から PulseAudio(libpulse-simple)に変えた。画面なし(lavapipe)と、仮想マシン(PipeWire)での確認まで。
0.1.0: 初版(media.c あり)。画面なし(lavapipe)と、仮想マシンでの確認まで。実機での音、マウス操作、実機の GPU、重い動画の速さは、これから確かめる。
