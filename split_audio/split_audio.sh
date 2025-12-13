#!/bin/bash

#########################################################################################
# OPUS @ 48 kbps STEREO FOR GEMINI
# Best accuracy while preserving stereo, small file size, and stable spectral clarity.
#########################################################################################

set -euo pipefail
IFS=$'\n\t'

####################################
# Argument Validation
####################################

if [ "$#" -ne 1 ]; then
  osascript -e 'display dialog "Usage: Provide exactly one file." buttons {"OK"} default button 1 with icon caution'
  exit 1
fi

INPUT_FILE="$1"

if [ ! -f "$INPUT_FILE" ]; then
  osascript -e 'display dialog "Error: File does not exist." buttons {"OK"} default button 1 with icon stop'
  exit 1
fi

####################################
# Tools
####################################

FFMPEG="/opt/homebrew/bin/ffmpeg"
FFPROBE="/opt/homebrew/bin/ffprobe"

if [ ! -x "$FFMPEG" ] || [ ! -x "$FFPROBE" ]; then
  osascript -e 'display dialog "ffmpeg or ffprobe not found." buttons {"OK"} default button 1 with icon stop'
  exit 1
fi

####################################
# Paths
####################################

EXT="${INPUT_FILE##*.}"
DIR="$(dirname "$INPUT_FILE")"
BASE="$(basename "$INPUT_FILE" ."$EXT")"

# Where split files go
OUTPUT_DIR="/Users/ipf/Library/CloudStorage/GoogleDrive-info@innerpeacefoundation.org/My Drive/!! FLOW #1 INPUT M4A TO CONVERT TO EDL XML FILE/"
mkdir -p "$OUTPUT_DIR"

####################################
# Hour Marker from Creation Time
####################################

CREATION_TIME=$(stat -f "%B" "$INPUT_FILE")
HOUR_MARKER=$(date -r "$CREATION_TIME" +"H%H")

####################################
# Duration
####################################

TOTAL_SECONDS=$("$FFPROBE" -v error \
  -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$INPUT_FILE" | awk '{print int($1)}')

H=$((TOTAL_SECONDS / 3600))
M=$(((TOTAL_SECONDS % 3600) / 60))
S=$((TOTAL_SECONDS % 60))
DURATION_HMS=$(printf "%d-%02d-%02d" "$H" "$M" "$S")

####################################
# Chunking
####################################

CHUNK_SECONDS=$((20 * 60))
CHUNK_COUNT=$(( (TOTAL_SECONDS + CHUNK_SECONDS - 1) / CHUNK_SECONDS ))

####################################
# Notify start
####################################

osascript -e "display notification \"Splitting into $CHUNK_COUNT chunks...\" with title \"Audio Processing\""

####################################
# Split Loop
####################################

for ((i=0; i<CHUNK_COUNT; i++)); do
  START=$((i * CHUNK_SECONDS))
  PART=$((i + 1))

  # IMPORTANT:
  # FULL filename in quotes → prevents zsh brace expansion.
  OUTPUT_FILE="${OUTPUT_DIR}/${BASE} {${HOUR_MARKER};${DURATION_HMS};part${PART}of${CHUNK_COUNT}}.m4a"

  osascript -e "display notification \"Chunk $PART of $CHUNK_COUNT\" with title \"Processing\""

  "$FFMPEG" -y -i "$INPUT_FILE" \
    -ss "$START" -t "$CHUNK_SECONDS" \
    -vn -c:a aac -b:a 64k -ac 2 -ar 16000 \
    -af loudnorm=I=-16:LRA=11:TP=-1.5 \
    "$OUTPUT_FILE"
done

####################################
# Done
####################################

osascript -e 'display dialog "Audio split completed successfully." buttons {"OK"} default button 1 with icon note'