
#!/bin/bash

set -euo pipefail
IFS=$'\n\t'

####################################
# Validate input
####################################

if [ "$#" -ne 1 ]; then
  echo "Automator Action: ERROR — Expected exactly 1 file."
  exit 1
fi

INPUT_FILE="$1"
MULTIPLE_FILES="${MULTIPLE_FILES:-false}"

if [ ! -f "$INPUT_FILE" ]; then
  echo "Automator Action: ERROR — File does not exist: $INPUT_FILE"
  exit 1
fi

####################################
# Tools
####################################

FFMPEG="/opt/homebrew/bin/ffmpeg"
FFPROBE="/opt/homebrew/bin/ffprobe"

if [ ! -x "$FFMPEG" ] || [ ! -x "$FFPROBE" ]; then
  echo "Automator Action: ERROR — ffmpeg/ffprobe not found."
  exit 1
fi

####################################
# Output Directory — from Automator or env
####################################

# Use OUTPUT_DIR if provided. Otherwise fallback.
OUTPUT_DIR="${OUTPUT_DIR:-$HOME/ProcessedAudio}"

mkdir -p "$OUTPUT_DIR"

####################################
# Metadata
####################################

EXT="${INPUT_FILE##*.}"
DIR="$(dirname "$INPUT_FILE")"
BASE="$(basename "$INPUT_FILE" ."$EXT")"

CREATION_TIME=$(stat -f "%B" "$INPUT_FILE")
HOUR_MARKER=$(date -r "$CREATION_TIME" +"H%H")

TOTAL_SECONDS=$("$FFPROBE" -v error \
  -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" | awk '{print int($1)}')

H=$((TOTAL_SECONDS / 3600))
M=$(((TOTAL_SECONDS % 3600) / 60))
S=$((TOTAL_SECONDS % 60))
DURATION_HMS=$(printf "%d-%02d-%02d" "$H" "$M" "$S")

####################################
# Chunking Setup
####################################

CHUNK_SECONDS=$((20 * 60))
CHUNK_COUNT=$(( (TOTAL_SECONDS + CHUNK_SECONDS - 1) / CHUNK_SECONDS ))

echo "Automator Action: Splitting '$BASE' into $CHUNK_COUNT chunks"

####################################
# Main Loop
####################################

for ((i=0; i<CHUNK_COUNT; i++)); do
  START=$((i * CHUNK_SECONDS))
  PART=$((i + 1))

  OUTPUT_FILE="${OUTPUT_DIR}/${BASE} {${HOUR_MARKER};${DURATION_HMS};part${PART}of${CHUNK_COUNT}}.m4a"

  if [ "$MULTIPLE_FILES" = false ]; then
    CHUNK_PCT=$(( PART * 100 / CHUNK_COUNT ))
    echo "Automator Action: Starting chunk $PART/$CHUNK_COUNT"
    echo "Automator Progress: $CHUNK_PCT"
  else
    echo "Automator Action: Chunk $PART/$CHUNK_COUNT of $BASE"
  fi

  #
  # Stream ffmpeg progress
  #
  "$FFMPEG" -y -i "$INPUT_FILE" \
    -ss "$START" -t "$CHUNK_SECONDS" \
    -vn -c:a aac -b:a 64k -ac 2 -ar 16000 \
    -af loudnorm=I=-16:LRA=11:TP=-1.5 \
    -progress - -nostats 2>&1 \
    | while IFS= read -r line; do
        case "$line" in
          frame=* )
            echo "Automator Action: ffmpeg $line"
          ;;
          out_time_ms=* )
            if [ "$MULTIPLE_FILES" = false ]; then
              MS=${line#out_time_ms=}
              CURRENT=$((MS/1000000))
              if [ "$CHUNK_SECONDS" -gt 0 ]; then
                SUBPCT=$(( (CURRENT * 100) / CHUNK_SECONDS ))
                echo "Automator Progress: $SUBPCT"
              fi
            fi
          ;;
        esac
      done

done

if [ "$MULTIPLE_FILES" = false ]; then
  echo "Automator Progress: 100"
fi

echo "Automator Action: Completed file: $BASE"
