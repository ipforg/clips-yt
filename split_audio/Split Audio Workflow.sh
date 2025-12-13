SCRIPT="$HOME/scripts/split_audio.sh"

if [ ! -x "$SCRIPT" ]; then
  osascript -e 'display dialog "Script not found or not executable." buttons {"OK"} default button 1 with icon stop'
  exit 1
fi

for f in "$@"; do
  "$SCRIPT" "$f"
done