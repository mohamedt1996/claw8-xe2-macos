#!/bin/bash
# Unprotected test streams for clawvt, made here with ffmpeg's test pattern (nothing copied from anyone):
# H.264 SDR, HEVC 8-bit SDR, HEVC 10-bit HDR10 (PQ, BT.2020), each as an mp4 and as fMP4 HLS, plus a two-variant
# master playlist (H.264 720p 1.5 Mbit/s, HEVC 1080p 4 Mbit/s) for a variant switch. Dolby Vision needs tools and
# samples we can't make freely, so it isn't here.
set -euo pipefail
O=${1:?folder}; mkdir -p "$O"; cd "$O"
# AVPlayer refused our first HEVC HLS streams with CoreMediaErrorDomain -16170 (the Claw and the build machine alike)
# while Apple's own HEVC example played. One change at a time on the build machine: closed GOPs or dropping x265's SEI
# from hvcC didn't help; no B-frames did. So x265 makes no B-frames here, with closed GOPs and no SEI in hvcC as Apple's
# example has. The hevc_diag_ streams below keep checking which part of the B-frame streams it refuses.
HEVC_FIX="open-gop=0:info=0:bframes=0"
SRC=(-f lavfi -i "testsrc2=size=1920x1080:rate=30:duration=6")
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx264 -profile:v high -pix_fmt yuv420p -b:v 2500k -g 60 \
  -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart h264_sdr_1080p30.mp4
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -b:v 2500k -x265-params keyint=60:log-level=error:$HEVC_FIX \
  -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart hevc_sdr_1080p30.mp4
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p10le -b:v 3M \
  -x265-params "keyint=60:log-level=error:$HEVC_FIX:hdr10=1:repeat-headers=0:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
  -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -movflags +faststart hevc_hdr10_1080p30.mp4
for f in h264_sdr_1080p30 hevc_sdr_1080p30 hevc_hdr10_1080p30; do
	# x265's hdr10=1 repeats VPS/SPS/PPS in every keyframe; hvc1 wants them only in the sample description
	bsf=(); case $f in hevc*) bsf=(-bsf:v "filter_units=remove_types=32|33|34");; esac
	mkdir -p "$f"; ffmpeg -hide_banner -loglevel error -y -i "$f.mp4" -c copy "${bsf[@]}" -f hls -hls_time 2 -hls_playlist_type vod \
	  -hls_segment_type fmp4 -hls_fmp4_init_filename init.mp4 -hls_segment_filename "$f/seg%d.m4s" "$f/index.m3u8"
	ffmpeg -hide_banner -loglevel error -y -i "$f.mp4" -c copy -t 1.5 -movflags +faststart "$f.short.mp4" && mv "$f.short.mp4" "$f.mp4"   # 45 frames for the straight decode
done
ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -map 0:v -map 0:v \
  -c:v:0 libx264 -profile:v:0 high -s:v:0 1280x720 -b:v:0 1500k -pix_fmt yuv420p \
  -c:v:1 libx265 -tag:v:1 hvc1 -b:v:1 3M -pix_fmt yuv420p -x265-params keyint=60:log-level=error:$HEVC_FIX -g 60 \
  -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_type fmp4 -master_pl_name master.m3u8 \
  -var_stream_map "v:0,name:h264 v:1,name:hevc" -hls_segment_filename "var_%v/seg%d.m4s" -hls_fmp4_init_filename init.mp4 "var_%v/index.m3u8"
# Diagnosis only (each plays 6 s in clawvt): which part of the B-frame streams AVPlayer refuses.
diag() {  # name, x265 extra params, extra hls segment options
	ffmpeg -hide_banner -loglevel error -y "${SRC[@]}" -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -b:v 2500k \
	  -x265-params "keyint=60:min-keyint=60:scenecut=0:log-level=error$2" -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
	  -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_type fmp4 ${3:+-hls_segment_options $3} -hls_fmp4_init_filename init.mp4 \
	  -hls_segment_filename "$1/seg%d.m4s" "$1/index.m3u8"
}
mkdir -p hevc_diag1_nobframes_only hevc_diag2_bframes_no_editlist hevc_diag3_bframes_no_pyramid
diag hevc_diag1_nobframes_only ":bframes=0" ""                       # x265 defaults otherwise (open GOP, SEI in hvcC)
diag hevc_diag2_bframes_no_editlist ":open-gop=0:info=0" use_editlist=0   # B-frames kept, no edit list in init.mp4
diag hevc_diag3_bframes_no_pyramid ":open-gop=0:info=0:b-pyramid=0:bframes=2" ""   # B-frames that are never references
cat master.m3u8
find . -type f | sort | xargs ls -l | awk '{s+=$5} END {print s/1e6 " MB"}'
