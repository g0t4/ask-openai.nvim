#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/../.."
label=com.g0t4.voiced
domain="gui/$(id -u)"
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
vad="$HOME/Library/Application Support/pywhispercpp/models/ggml-silero-v6.2.0.bin"
if [[ ! -f "$vad" ]]; then
    curl -fsSL "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin" -o "$vad"
fi
echo "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987  $vad" | shasum -a 256 -c -
.venv/bin/python - "$plist" "$label" "$@" <<'PY'
from pathlib import Path
import plistlib
import sys
from tools.voiced.config import DEFAULT_MODEL_PATH

if not Path(DEFAULT_MODEL_PATH).is_file():
    sys.exit(f"Missing model {DEFAULT_MODEL_PATH}")
root = Path.cwd()
with open(sys.argv[1], "wb") as f:
    plistlib.dump(dict(Label=sys.argv[2], WorkingDirectory=str(root),
        ProgramArguments=[str(root/".venv/bin/python"), "-m", "tools.voiced",
                          "--on-demand", "--step-ms", "400", *sys.argv[3:]],
        KeepAlive=True, RunAtLoad=True, ThrottleInterval=15, Umask=0o077,
        StandardErrorPath=str(Path.home()/"Library/Logs/voiced.stderr.log")), f)
PY
plutil -lint "$plist"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
    sleep 1
fi
for attempt in 1 2 3 4 5; do
    if launchctl bootstrap "$domain" "$plist"; then exit 0; fi
    sleep 1
done
exit 1
