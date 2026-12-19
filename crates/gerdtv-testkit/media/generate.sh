#!/usr/bin/env bash
# Regenerates the synthetic test media (committed, so CI needs no ffmpeg): a 10 s colour-bars clip with a 1 kHz tone,
# H.264 + AAC at a low bitrate, as one MPEG-TS file and as five 2 s HLS segments with a keyframe at each start.
# Generated content only (ffmpeg's testsrc2/sine sources); no real broadcast material.
# Usage: crates/gerdtv-testkit/media/generate.sh   (needs ffmpeg)
set -euo pipefail
cd "$(dirname "$0")"
src=(-f lavfi -i "testsrc2=size=320x180:rate=25:duration=10" -f lavfi -i "sine=frequency=1000:sample_rate=48000:duration=10")
enc=(-c:v libx264 -profile:v baseline -preset veryfast -b:v 150k -g 50 -keyint_min 50 -sc_threshold 0 -c:a aac -b:a 48k -ac 1 -map_metadata -1 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact)
ffmpeg -loglevel error -y "${src[@]}" "${enc[@]}" -f mpegts clip.ts
rm -f seg*.ts
ffmpeg -loglevel error -y "${src[@]}" "${enc[@]}" -f hls -hls_time 2 -hls_list_size 0 -hls_segment_filename 'seg%d.ts' clip.m3u8
rm -f clip.m3u8   # the fault server writes its own (sliding, looping) playlists
# The film (/vod/<name>.mkv and, the same streams, .mp4 with its index first): 25 s, two audio (AAC, AC-3) and three
# subtitle tracks, for switching tracks.
subs=$(mktemp -d)
for lang in eng deu fra; do
  for i in $(seq 0 11); do
    printf '%d\n00:00:%02d,000 --> 00:00:%02d,500\n%s line %d\n\n' $((i + 1)) $((i * 2)) $((i * 2 + 1)) "$lang" "$i"
  done > "$subs/$lang.srt"
done
ffmpeg -loglevel error -y -f lavfi -i "testsrc2=size=320x180:rate=25:duration=25" -f lavfi -i "sine=frequency=440:duration=25" \
  -f lavfi -i "sine=frequency=880:duration=25" -i "$subs/eng.srt" -i "$subs/deu.srt" -i "$subs/fra.srt" \
  -map 0 -map 1 -map 2 -map 3 -map 4 -map 5 -metadata:s:a:0 language=eng -metadata:s:a:1 language=deu \
  -metadata:s:s:0 language=eng -metadata:s:s:1 language=deu -metadata:s:s:2 language=fra \
  -c:v libx264 -preset veryfast -b:v 250k -minrate 250k -maxrate 250k -bufsize 250k -x264-params nal-hrd=cbr -g 50 \
  -c:a:0 aac -b:a:0 48k -c:a:1 ac3 -b:a:1 64k -ac 1 -c:s srt -map_metadata -1 -fflags +bitexact film.mkv
ffmpeg -loglevel error -y -i film.mkv -map 0 -c copy -c:s mov_text -movflags +faststart -map_metadata -1 -fflags +bitexact film.mp4
rm -r "$subs"
ls -l film.mkv film.mp4 clip.ts seg*.ts
