#!/bin/bash
# media.c の試験を、ビルドして試験用のファイルに対して流す (指物の中で動かす)。
#   test/run-test.sh [試験用メディアのあるディレクトリ]
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
MEDIA=${1:-/tmp/media}
OUT=${TMPDIR:-/tmp}/sm-media-test
mkdir -p "$OUT"
# SDL3 は goose の gfx 一式に静的に入っている
SDL=/usr/lib/goose/pkg/gfx/lib/libSDL3.a
gcc -O2 -Wall -Wextra -Wno-unused-parameter -o "$OUT/media_test" "$HERE/../media.c" "$HERE/media_test.c" \
    $SDL -lavformat -lavcodec -lswscale -lswresample -lavutil -lass -lpthread -lm -ldl
export SDL_AUDIODRIVER=dummy SDL_VIDEODRIVER=dummy
rc=0
run() { echo "=== $*"; "$OUT/media_test" "$@" || rc=1; }
for f in h264-aac.mp4 hevc-mp3.mkv vp9-opus.webm av1-vorbis.mkv; do run "$MEDIA/$f"; done
run "$MEDIA/h264-aac.mp4" "$MEDIA/sub-ja.srt"
run "$MEDIA/sub-embedded.mkv"
run "$MEDIA/audio2.mkv"
for f in music.flac music.mp3 music.m4a music-cover.mp3; do run "$MEDIA/$f"; done
echo "TOTAL rc=$rc"
exit $rc
