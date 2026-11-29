#!/usr/bin/env bash
# Render README screenshots from results/index.html with headless Chrome (2x for sharp text on GitHub).
#   ./scripts/screenshots.sh
set -euo pipefail
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PAGE="file://$ROOT/results/index.html"
OUT="$ROOT/docs/images"
mkdir -p "$OUT"
shot() {  # name section height
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=2 \
    --window-size=1180,"$3" --virtual-time-budget=4000 --screenshot="$OUT/$1" "$PAGE?only=$2" >/dev/null 2>&1
  echo "  docs/images/$1"
}
shot 01-agreed-numbers.png agreed 330
shot 02-reconciliation.png recon 640
shot 03-exception-log.png exceptions 1010
shot 04-load-run.png load 400
