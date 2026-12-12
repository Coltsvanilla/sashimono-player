#!/bin/bash
# media.goose の試験を、ビルドして試験用のファイルに対して流す (Goose と FFmpeg が入った環境で)。
#   test/run-test.sh [試験用メディアのあるディレクトリ]
# 音の出力(PulseAudio)が無い環境では、音は出さずに、壁時計で映像だけを進める。
set -e
HERE=$(cd "$(dirname "$0")/.." && pwd)
MEDIA=${1:-/tmp/media}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
cp "$HERE"/*.goose "$HERE/test/media_test.goose" "$W/"
cd "$W"
goose build media_test.goose -o media_test
rc=0
run() { echo "=== $*"; timeout 60 ./media_test "$@" || rc=1; }
for f in h264-aac.mp4 hevc-mp3.mkv vp9-opus.webm av1-vorbis.mkv sub-embedded.mkv audio2.mkv \
         music.flac music.mp3 music.m4a music-cover.mp3; do run "$MEDIA/$f"; done
echo "TOTAL rc=$rc"
exit $rc
