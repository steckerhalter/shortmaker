#!/usr/bin/env bash
#
# split-video.sh — cut a long video into <= 2:59 parts, each starting with a
# minimal title card ("<Title> N/M" + author), named "<Title> N of M.mp4".
#
# Usage:
#   ./split-video.sh VIDEO --author NAME [options]
#
# The title is taken from the video's filename (without extension) unless
# --title is given.
# The author is mandatory; without it the script refuses to run.
#
set -euo pipefail

PROG=$(basename "$0")

usage() {
  cat <<EOF
Usage: $PROG VIDEO --author NAME [options]

Splits VIDEO into parts of at most 2:59 (3 s title card + up to 2:56 footage),
each named "<Title> N of M.mp4" ("/" cannot appear in a filename) and prefixed
with a title card showing "<Title> N/M" and "- NAME" over a blurred still from
the part (so the first frame works as a cover image).

  -a, --author NAME     author shown on the card (mandatory)
  -o, --outdir DIR      output directory (default: directory of VIDEO)
      --max SECONDS     max length of a part incl. card (default: 179 = 2:59)
      --card SECONDS    title card length (default: 3)
      --skip-start SEC  drop this many seconds from the beginning
                        (e.g. 2.47 for a black/silent lead-in)
      --crf N           x264 quality, lower = better (default: 20)
      --preset NAME     x264 preset (default: fast)
      --title TEXT      title for card and filenames (default: filename)
      --plain-card      plain black title card instead of a blurred still
                        from the part (the still gives a non-black cover)
  -f, --force           overwrite existing output files
  -h, --help            show this help

Example:
  $PROG "Pobeda watch polish.mp4" --author Pompadou --skip-start 2.47
EOF
}

die() { echo "error: $*" >&2; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }

SRC=""
AUTHOR=""
OUTDIR=""
MAX=179
CARD=3
SKIP=0
CRF=20
PRESET=fast
TITLE_OPT=""
FORCE=0
PLAIN_CARD=0

while [ $# -gt 0 ]; do
  case "$1" in
    -a|--author)  [ $# -ge 2 ] || die "--author needs a value"; AUTHOR=$2; shift 2 ;;
    -o|--outdir)  [ $# -ge 2 ] || die "--outdir needs a value"; OUTDIR=$2; shift 2 ;;
    --max)        [ $# -ge 2 ] || die "--max needs a value"; MAX=$2; shift 2 ;;
    --card)       [ $# -ge 2 ] || die "--card needs a value"; CARD=$2; shift 2 ;;
    --skip-start) [ $# -ge 2 ] || die "--skip-start needs a value"; SKIP=$2; shift 2 ;;
    --crf)        [ $# -ge 2 ] || die "--crf needs a value"; CRF=$2; shift 2 ;;
    --preset)     [ $# -ge 2 ] || die "--preset needs a value"; PRESET=$2; shift 2 ;;
    --title)      [ $# -ge 2 ] || die "--title needs a value"; TITLE_OPT=$2; shift 2 ;;
    --plain-card) PLAIN_CARD=1; shift ;;
    -f|--force)   FORCE=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*)           die "unknown option: $1 (try --help)" ;;
    *)            [ -z "$SRC" ] || die "only one video can be given"; SRC=$1; shift ;;
  esac
done

[ -n "$SRC" ] || { usage >&2; die "no video given"; }
[ -n "$AUTHOR" ] || { usage >&2; die "--author is required"; }
[ -f "$SRC" ] || die "no such file: $SRC"
have ffmpeg  || die "ffmpeg not found"
have ffprobe || die "ffprobe not found"

# ---- title from filename -----------------------------------------------------
BASE=$(basename "$SRC")
if [ -n "$TITLE_OPT" ]; then
  TITLE=$TITLE_OPT
else
  TITLE=${BASE%.*}
fi
TITLE="${TITLE//\//-}"                    # "/" is not allowed in filenames
TITLE="${TITLE%"${TITLE##*[![:space:]]}"}"   # trim trailing whitespace
[ -n "$TITLE" ] || die "empty title"

[ -n "$OUTDIR" ] || OUTDIR=$(dirname "$SRC")
mkdir -p "$OUTDIR"

# ---- probe source ------------------------------------------------------------
DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$SRC")
[ -n "$DUR" ] || die "cannot read duration of $SRC"
HAS_AUDIO=$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$SRC" | sed -n '1p')

W=$(ffprobe -v error -select_streams v:0 -show_entries stream=width  -of csv=p=0 "$SRC")
H=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$SRC")
W=${W%%,*}; H=${H%%,*}
[ -n "$W" ] && [ -n "$H" ] || die "no video stream in $SRC"

# phone videos often carry a rotation flag: card must use display dimensions
ROT=$(ffprobe -v error -select_streams v:0 -show_entries stream_side_data=rotation -of default=nw=1:nk=1 "$SRC" 2>/dev/null | sed -n '1p')
if [[ "$ROT" =~ ^-?[0-9]+$ ]] && (( ROT % 180 != 0 )); then
  t=$W; W=$H; H=$t
fi

FPS=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of csv=p=0 "$SRC")
FPS=${FPS%%,*}
case "$FPS" in ""|0/0|N/A) FPS=30 ;; esac

# card length snapped to whole frames so picture and card silence end together
FPSDEC=$(awk -v f="$FPS" 'BEGIN{split(f,a,"/"); if(a[2]=="") print a[1]; else print a[1]/a[2]}')
CARDF=$(awk -v c="$CARD" -v f="$FPSDEC" 'BEGIN{n=int(c*f+0.5); if(n<1)n=1; print n}')
CARDT=$(awk -v n="$CARDF" -v f="$FPSDEC" 'BEGIN{printf "%.6f", n/f}')
DELAYMS=$(awk -v t="$CARDT" 'BEGIN{printf "%d", int(t*1000+0.5)}')

# ---- split points ------------------------------------------------------------
# D = usable length, SEG = footage per full part
D=$(awk -v d="$DUR" -v s="$SKIP" 'BEGIN{d-=s; if(d<0)d=0; printf "%.3f", d}')
[ "$(awk -v d="$D" 'BEGIN{print (d>1)?1:0}')" -eq 1 ] || die "nothing left after --skip-start $SKIP"
SEG=$(awk -v m="$MAX" -v c="$CARD" 'BEGIN{printf "%.3f", m-c}')
N=$(awk -v d="$D" -v s="$SEG" 'BEGIN{n=int(d/s); if(n*s < d-0.0005) n++; if(n<1) n=1; print n}')

# parts are full length; only the last one is shorter
LEN=$SEG

[ "$N" -ge 1 ] || die "nothing to split"

echo "source : $SRC"
echo "title  : $TITLE"
echo "author : $AUTHOR"
echo "parts  : $N  (${LEN}s footage + ${CARD}s card, max ${MAX}s per part)"
echo

# ---- title card typography ---------------------------------------------------
FONT_T=""
for f in /usr/share/fonts/opentype/inter/InterDisplay-SemiBold.otf \
         /usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf \
         /usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf; do
  [ -f "$f" ] && { FONT_T=$f; break; }
done
FONT_B=""
for f in /usr/share/fonts/opentype/inter/InterDisplay-Regular.otf \
         /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf \
         /usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf; do
  [ -f "$f" ] && { FONT_B=$f; break; }
done
[ -n "$FONT_T" ] || FONT_T="$FONT_B"
[ -n "$FONT_B" ] || FONT_B="$FONT_T"
FT_OPT=""; FB_OPT=""
[ -n "$FONT_T" ] && FT_OPT="fontfile=${FONT_T}:"
[ -n "$FONT_B" ] && FB_OPT="fontfile=${FONT_B}:"

# ---- title layout: 1-3 balanced lines, then size the text --------------------
TLEN=${#TITLE}
if [ "$TLEN" -le 24 ]; then LINES=1
elif [ "$TLEN" -le 40 ]; then LINES=2
else LINES=3
fi

SPLIT=$(awk -v t="$TITLE" -v L="$LINES" 'BEGIN{
  n=split(t,a," ");
  if(L>n) L=n;
  pre[0]=0;
  for(i=1;i<=n;i++) pre[i]=pre[i-1]+length(a[i])+(i>1?1:0);
  best=-1; b1=0; b2=0;
  if(L==1){ b1=n }
  else if(L==2){
    for(i=1;i<n;i++){
      m=pre[i]; if(pre[n]-pre[i]-1>m) m=pre[n]-pre[i]-1;
      if(best<0 || m<best){best=m; b1=i}
    }
  } else {
    for(i=1;i<n-1;i++) for(j=i+1;j<n;j++){
      m=pre[i];
      l2=pre[j]-pre[i]-1; if(l2>m)m=l2;
      l3=pre[n]-pre[j]-1; if(l3>m)m=l3;
      if(best<0 || m<best){best=m; b1=i; b2=j}
    }
  }
  l[1]=""; l[2]=""; l[3]="";
  if(L==1){ for(k=1;k<=n;k++) l[1]=l[1] (k>1?" ":"") a[k]; }
  else if(L==2){
    for(k=1;k<=b1;k++) l[1]=l[1] (k>1?" ":"") a[k];
    for(k=b1+1;k<=n;k++) l[2]=l[2] (k>b1+1?" ":"") a[k];
  } else {
    for(k=1;k<=b1;k++) l[1]=l[1] (k>1?" ":"") a[k];
    for(k=b1+1;k<=b2;k++) l[2]=l[2] (k>b1+1?" ":"") a[k];
    for(k=b2+1;k<=n;k++) l[3]=l[3] (k>b2+1?" ":"") a[k];
  }
  print l[1] "|" l[2] "|" l[3]
}')

IFS='|' read -r L1 L2 L3 <<< "$SPLIT"
MAXLEN=$(awk -v s="$SPLIT" 'BEGIN{n=split(s,a,"|"); m=0; for(i=1;i<=n;i++) if(length(a[i])>m) m=length(a[i]); print m}')

TS=$(awk -v h="$H" -v w="$W" -v n="$MAXLEN" -v t="$TITLE" 'BEGIN{
        U=0; for(i=1;i<=length(t);i++){c=substr(t,i,1); if(c ~ /[A-Z]/) U++}
        cw=0.53; if(U>length(t)*0.4) cw=0.62;
        s=h*0.058; mw=w*0.94; sw=mw/(cw*n);
        if(sw<s) s=sw; if(s>140) s=140; if(s<18) s=18; printf "%d", s}')
NS=$(awk -v t="$TS" 'BEGIN{s=t*0.72; if(s<16)s=16; printf "%d", s}')
AS=$(awk -v h="$H" 'BEGIN{s=h*0.032; if(s>48)s=48; if(s<14)s=14; printf "%d", s}')
Y3=$(awk -v h="$H" 'BEGIN{printf "%d", h*0.90}')
FADE_OUT=$(awk -v c="$CARD" 'BEGIN{printf "%.2f", c-0.25}')
if [ "$LINES" -eq 1 ]; then
  Y1=$(awk -v h="$H" 'BEGIN{printf "%d", h*0.46}')
  Y2=$(awk -v y="$Y1" -v t="$TS" 'BEGIN{printf "%d", y+t*1.5}')
elif [ "$LINES" -eq 2 ]; then
  Y1=$(awk -v h="$H" 'BEGIN{printf "%d", h*0.43}')
  Y1B=$(awk -v y="$Y1" -v t="$TS" 'BEGIN{printf "%d", y+t*1.16}')
  Y2=$(awk -v y="$Y1B" -v t="$TS" 'BEGIN{printf "%d", y+t*1.30}')
else
  Y1=$(awk -v h="$H" 'BEGIN{printf "%d", h*0.37}')
  Y1B=$(awk -v y="$Y1" -v t="$TS" 'BEGIN{printf "%d", y+t*1.14}')
  Y1C=$(awk -v y="$Y1B" -v t="$TS" 'BEGIN{printf "%d", y+t*1.14}')
  Y2=$(awk -v y="$Y1C" -v t="$TS" 'BEGIN{printf "%d", y+t*1.28}')
fi

TMP=$(mktemp -d "$OUTDIR/.split-tmp.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
printf '%s' "$L1" > "$TMP/title.txt"
printf '%s' "$L2" > "$TMP/title2.txt"
printf '%s' "$L3" > "$TMP/title3.txt"
printf -- '- %s' "$AUTHOR" > "$TMP/author.txt"

# ---- encode parts ------------------------------------------------------------
OUTS=()
for i in $(seq 1 "$N"); do
  OUTS+=("$OUTDIR/$TITLE $i of $N.mp4")
done
if [ "$FORCE" -eq 0 ]; then
  for o in "${OUTS[@]}"; do
    [ -e "$o" ] && die "output exists: $o (use --force to overwrite)"
  done
fi

for i in $(seq 1 "$N"); do
  START=$(awk -v s="$SKIP" -v l="$LEN" -v i="$i" 'BEGIN{printf "%.3f", s+(i-1)*l}')
  if [ "$i" -lt "$N" ]; then
    DURPART=$LEN
  else
    DURPART=$(awk -v d="$D" -v l="$LEN" -v n="$N" 'BEGIN{printf "%.3f", d-(n-1)*l}')
  fi
  OUT=${OUTS[$((i-1))]}

  printf '%s' "$i/$N" > "$TMP/num.txt"

  # audio: put the silent card in front with adelay (a concat join here made the
  # AAC encoder produce noisy, low-bitrate audio; adelay keeps one clean stream)
  TOTAL=$(awk -v c="$CARDT" -v d="$DURPART" 'BEGIN{printf "%.3f", c+d}')

  TITLE_DT="drawtext=${FT_OPT}textfile=${TMP}/title.txt:expansion=none:fontcolor=white:fontsize=${TS}:\
x=(w-text_w)/2:y=${Y1}:shadowcolor=black@0.65:shadowx=2:shadowy=2"
  if [ -n "$L2" ]; then
    TITLE_DT+=",drawtext=${FT_OPT}textfile=${TMP}/title2.txt:expansion=none:fontcolor=white:fontsize=${TS}:\
x=(w-text_w)/2:y=${Y1B}:shadowcolor=black@0.65:shadowx=2:shadowy=2"
  fi
  if [ -n "$L3" ]; then
    TITLE_DT+=",drawtext=${FT_OPT}textfile=${TMP}/title3.txt:expansion=none:fontcolor=white:fontsize=${TS}:\
x=(w-text_w)/2:y=${Y1C}:shadowcolor=black@0.65:shadowx=2:shadowy=2"
  fi
  NUM_DT="drawtext=${FB_OPT}textfile=${TMP}/num.txt:expansion=none:fontcolor=0xD0D0D0:fontsize=${NS}:x=(w-text_w)/2:y=${Y2}:\
shadowcolor=black@0.65:shadowx=1:shadowy=1"
  AUT_DT="drawtext=${FB_OPT}textfile=${TMP}/author.txt:expansion=none:fontcolor=0xBFBFBF:fontsize=${AS}:x=(w-text_w)/2:y=${Y3}:\
shadowcolor=black@0.65:shadowx=1:shadowy=1"

  if [ "$PLAIN_CARD" -eq 1 ]; then
    CARD_IN=(-f lavfi -i "color=c=0x0b0b0b:s=${W}x${H}:r=${FPS}:d=${CARDT}")
    V0="[0:v]${TITLE_DT},${NUM_DT},${AUT_DT},\
fade=t=in:st=0:d=0.40,fade=t=out:st=${FADE_OUT}:d=0.25,setsar=1,format=yuv420p[cardv];"
  else
    # still frame from the part itself, blurred and darkened, so the opening
    # frame (which social platforms use as cover) shows the subject, not black
    FRAME_T=$(awk -v s="$START" -v d="$DURPART" 'BEGIN{t=d/2; if(t>3)t=3; printf "%.3f", s+t}')
    ffmpeg -hide_banner -loglevel error -y -ss "$FRAME_T" -i "$SRC" -frames:v 1 \
      -vf "scale=${W}:${H}:force_original_aspect_ratio=increase,crop=${W}:${H}" \
      "$TMP/card$i.png"
    CARD_IN=(-loop 1 -t "$CARDT" -i "$TMP/card$i.png")
    V0="[0:v]fps=${FPS},scale=${W}:${H},setsar=1,boxblur=14:2,drawbox=x=0:y=0:w=iw:h=ih:color=black@0.55:t=fill,\
${TITLE_DT},${NUM_DT},${AUT_DT},format=yuv420p[cardv];"
  fi

  FILTER="${V0}\
[2:v]fps=${FPS},setsar=1,format=yuv420p,tpad=start_duration=${CARDT}:start_mode=clone[vbase];\
[vbase][cardv]overlay=0:0:eof_action=pass:shortest=0[v];"

  if [ -n "$HAS_AUDIO" ]; then
    # asetpts must come before atrim: on a seeked input the frames otherwise
    # lose their timestamps and adelay garbles the whole part (audio at 0).
    FILTER+="[2:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,asetpts=N/SR/TB,\
atrim=duration=${DURPART},adelay=${DELAYMS}:all=1,apad=whole_dur=${TOTAL}[a]"
  else
    FILTER+="[1:a]atrim=duration=${TOTAL},asetpts=N/SR/TB[a]"
  fi

  echo "[$i/$N] ${START}s +${DURPART}s -> $(basename "$OUT")"
  if [ "$FORCE" -eq 1 ]; then YN="-y"; else YN="-n"; fi

  ffmpeg -hide_banner -loglevel error \
    $YN \
    "${CARD_IN[@]}" \
    -f lavfi -i "anullsrc=r=48000:cl=stereo" \
    -ss "$START" -t "$DURPART" -i "$SRC" \
    -filter_complex "$FILTER" \
    -map "[v]" -map "[a]" \
    -c:v libx264 -preset "$PRESET" -crf "$CRF" -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ar 48000 -ac 2 \
    -map_metadata -1 \
    -metadata title="$TITLE $i/$N" \
    -metadata artist="$AUTHOR" \
    -video_track_timescale 90000 \
    -movflags +faststart -shortest \
    "$OUT"

  echo "      done: $(ffprobe -v error -show_entries format=duration -of csv=p=0 "$OUT" | awk '{printf "%d:%02d", int($1/60), int($1%60)}')  ($(du -h "$OUT" | cut -f1))"
done

echo
echo "finished: $N part(s) in $OUTDIR"
