#!/bin/bash

# Set where you want the processed files to go.
# Automator controls this — simple, predictable, central.
export OUTPUT_DIR="$HOME/ProcessedAudio"

SCRIPT="$HOME/scripts/split_audio.sh"

if [ ! -x "$SCRIPT" ]; then
  echo "Automator Action: Script not found or not executable."
  echo "Automator Progress: 0"
  exit 1
fi

TOTAL_FILES=$#
CURRENT_INDEX=0

MULTIPLE_FILES=false
if [ "$TOTAL_FILES" -gt 1 ]; then
  MULTIPLE_FILES=true
fi

export MULTIPLE_FILES

for INPUT in "$@"; do
  CURRENT_INDEX=$((CURRENT_INDEX + 1))
  BASENAME="$(basename "$INPUT")"

  if [ "$MULTIPLE_FILES" = true ]; then
    FILE_PROGRESS=$(((CURRENT_INDEX * 100) / TOTAL_FILES))
    echo "Automator Action: Processing file ($CURRENT_INDEX/$TOTAL_FILES): $BASENAME"
    echo "Automator Progress: $FILE_PROGRESS"
  else
    echo "Automator Action: Processing: $BASENAME"
    echo "Automator Progress: 0"
  fi

  "$SCRIPT" "$INPUT"

  echo "Automator Action: Completed: $BASENAME"
done

echo "Automator Action: All files processed."
echo "Automator Progress: 100"
