#!/bin/bash
# Unprotected test streams for clawvt, made here with ffmpeg's test pattern (nothing copied from anyone):
# H.264 SDR, HEVC 8-bit SDR, HEVC 10-bit HDR10 (PQ, BT.2020), each as an mp4 and as fMP4 HLS, plus a two-variant
# master playlist (H.264 720p 1.5 Mbit/s, HEVC 1080p 4 Mbit/s) for a variant switch. Dolby Vision needs tools and
# samples we can't make freely, so it isn't here.
set -euo pipefail
O=${1:?folder}; mkdir -p "$O"; cd "$O"
SRC=(-f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=6")
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx264 -profile:v high -pix_fmt yuv420p -b:v 2500k -g 60 \
  -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart h264_sdr_1080p30.mp4
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -b:v 2500k -x265-params keyint=60:log-level=error \
  -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart hevc_sdr_1080p30.mp4
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p10le -b:v 3M \
  -x265-params "keyint=60:log-level=error:hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
  -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -movflags +faststart hevc_hdr10_1080p30.mp4
for f in h264_sdr_1080p30 hevc_sdr_1080p30 hevc_hdr10_1080p30; do
	mkdir -p "$f"; ffmpeg -hide_banner -loglevel error -y -i "$f.mp4" -c copy -f hls -hls_time 2 -hls_playlist_type vod \
	  -hls_segment_type fmp4 -hls_fmp4_init_filename init.mp4 -hls_segment_filename "$f/seg%d.m4s" "$f/index.m3u8"
	ffmpeg -hide_banner -loglevel error -y -i "$f.mp4" -c copy -t 1.5 -movflags +faststart "$f.short.mp4" && mv "$f.short.mp4" "$f.mp4"   # 45 frames for the straight decode
done
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -map 0:v -map 0:v \
  -c:v:0 libx264 -profile:v:0 high -s:v:0 1280x720 -b:v:0 1500k -pix_fmt yuv420p \
  -c:v:1 libx265 -tag:v:1 hvc1 -b:v:1 3M -pix_fmt yuv420p -x265-params keyint=60:log-level=error -g 60 \
  -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_type fmp4 -master_pl_name master.m3u8 \
  -var_stream_map "v:0,name:h264 v:1,name:hevc" -hls_segment_filename "var_%v/seg%d.m4s" -hls_fmp4_init_filename init.mp4 "var_%v/index.m3u8"
# HEVC tries, one change at a time, to find what AVPlayer refuses in the streams above (-16170 on the Claw and the
# build machine alike, while Apple's own HEVC example plays on both): x265 defaults to open GOPs (segments after the
# first start on a CRA picture with leading pictures) and writes its settings as an SEI into the hvcC box.
try() {  # name, x265 extra params, segment type, extra hls flags
	ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -b:v 2500k \
	  -x265-params "keyint=60:min-keyint=60:scenecut=0:log-level=error$2" -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
	  -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_type "$3" ${4:+-hls_flags $4} -hls_fmp4_init_filename init.mp4 \
	  -hls_segment_filename "$1/seg%d.$([ "$3" = mpegts ] && echo ts || echo m4s)" "$1/index.m3u8"
}
mkdir -p hevc_try1_closedgop hevc_try2_noinfo hevc_try3_closed_noinfo hevc_try4_closed_noinfo_nobframes hevc_try5_ts
try hevc_try1_closedgop ":open-gop=0" fmp4 ""
try hevc_try2_noinfo ":info=0" fmp4 ""
try hevc_try3_closed_noinfo ":open-gop=0:info=0" fmp4 independent_segments
try hevc_try4_closed_noinfo_nobframes ":open-gop=0:info=0:bframes=0" fmp4 independent_segments
try hevc_try5_ts ":open-gop=0:info=0:repeat-headers=1" mpegts independent_segments
cat master.m3u8
find . -type f | sort | xargs ls -l | awk '{s+=$5} END {print s/1e6 " MB"}'
