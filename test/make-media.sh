#!/bin/bash
# 試験用のメディアを作る (ホストの ffmpeg を使う。指物の ffmpeg はデコーダだけでエンコーダは持たない)。
#   test/make-media.sh 出力ディレクトリ
set -e
M=${1:?出力ディレクトリ}
mkdir -p "$M"; cd "$M"
V="-f lavfi -i testsrc2=size=640x360:rate=30:duration=3"
A="-f lavfi -i sine=frequency=440:duration=3"
ffmpeg -v error -y $V $A -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest h264-aac.mp4
ffmpeg -v error -y $V $A -c:v libx265 -pix_fmt yuv420p -c:a libmp3lame -shortest hevc-mp3.mkv
ffmpeg -v error -y $V $A -c:v libvpx-vp9 -b:v 300k -c:a libopus -shortest vp9-opus.webm
ffmpeg -v error -y $V $A -c:v libsvtav1 -c:a libvorbis -shortest av1-vorbis.mkv || \
  ffmpeg -v error -y $V $A -c:v libaom-av1 -cpu-used 8 -c:a libvorbis -shortest av1-vorbis.mkv
ffmpeg -v error -y $A music.flac
ffmpeg -v error -y $A music.mp3
ffmpeg -v error -y $A music.m4a

cat > sub-ja.srt <<'S'
1
00:00:00,500 --> 00:00:02,500
こんにちは、指物の字幕です

2
00:00:03,000 --> 00:00:04,500
二行目のテスト
S
cat > sub-fx.ass <<'S'
[Script Info]
ScriptType: v4.00+
PlayResX: 640
PlayResY: 360

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Noto Sans CJK JP,32,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,1,2,10,10,20,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,ASS の字幕 {\c&H00FFFF&}色つき
S
# 字幕を 2 本 (srt と ass) 埋めた mkv
ffmpeg -v error -y -i h264-aac.mp4 -i sub-ja.srt -i sub-fx.ass -map 0:v -map 0:a -map 1 -map 2 \
  -c:v copy -c:a copy -c:s:0 srt -c:s:1 ass -metadata:s:s:0 language=jpn -metadata:s:s:1 language=eng sub-embedded.mkv
# 表紙つきの音楽
ffmpeg -v error -y -f lavfi -i color=c=red:s=300x300 -frames:v 1 cover.jpg
ffmpeg -v error -y -i music.mp3 -i cover.jpg -map 0:a -map 1:v -c copy -id3v2_version 3 \
  -metadata title="試験の曲" -metadata artist="試験者" -disposition:v attached_pic music-cover.mp3
# 音声 2 本 (aac と opus)
ffmpeg -v error -y $V -f lavfi -i sine=frequency=440:duration=3 -f lavfi -i sine=frequency=880:duration=3 \
  -map 0:v -map 1:a -map 2:a -c:v libx264 -pix_fmt yuv420p -c:a:0 aac -c:a:1 libopus -shortest \
  -metadata:s:a:0 language=jpn -metadata:s:a:1 language=eng audio2.mkv
ls -l
