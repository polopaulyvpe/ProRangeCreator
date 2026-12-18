#!/bin/bash
# Lance l'app dans un simulateur d'iPad et trace avec chaque pinceau (App/SmokeTest.swift). Échoue si l'app s'arrête.
set -uo pipefail
cd "$(dirname "$0")/.."
app=build/Build/Products/Debug-iphonesimulator/ProRangeCreator.app
bundle=com.paulpenal.prorangecreator
mkdir -p smoke
device=$(xcrun simctl list devices available --json | /usr/bin/python3 -c '
import json, sys
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if "iOS" not in runtime: continue
    version = [int(x) for x in runtime.split("iOS-")[1].split("-")]
    for d in devices:
        if "iPad" in d["name"] and version[0] >= 18 and (best is None or version > best[0]): best = (version, d["udid"], d["name"])
print(best[1]); print(best[2], best[0], file=sys.stderr)')
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b > /dev/null
xcrun simctl install "$device" "$app" || exit 1

# essai <nom> <arguments> : 0 si l'app est allée au bout et s'est fermée d'elle-même.
essai() {
  local log="smoke/$1.txt"; shift
  : > "$log"
  xcrun simctl launch --console-pty --terminate-running-process "$device" "$bundle" "$@" > "$log" 2>&1 &
  local runner=$!
  for n in $(seq 1 240); do
    if grep -q "SMOKE FIN" "$log"; then break; fi
    # Une image toutes les 3 s : la sortie de l'app peut n'arriver ici qu'à la fin.
    if [ $((n % 3)) = 0 ]; then
      xcrun simctl io "$device" screenshot --type=jpeg "${log%.txt}-$(printf %03d "$n").jpg" > /dev/null 2>&1
    fi
    if ! kill -0 "$runner" 2> /dev/null; then break; fi
    sleep 1
  done
  xcrun simctl terminate "$device" "$bundle" > /dev/null 2>&1
  wait "$runner" 2> /dev/null
  # Image de la toile peinte, écrite par l'app (App/SmokeTest.swift).
  local data
  data=$(xcrun simctl get_app_container "$device" "$bundle" data 2> /dev/null)
  if [ -n "$data" ] && [ -f "$data/Library/Caches/essai-toile.jpg" ]; then
    mv "$data/Library/Caches/essai-toile.jpg" "${log%.txt}-toile.jpg"
  fi
  tail -n 60 "$log"
  grep -q "SMOKE FIN" "$log"
}

echo "== Version actuelle"
essai actuel -smokeTest; result=$?
echo "== Ancien ordre des appels, pour mémoire (doit s'arrêter si c'était bien la cause)"
if essai ancien -smokeTest -oldLinkOrder; then echo "L'ancien ordre ne s'arrête PAS ici"; else echo "L'ancien ordre s'arrête bien"; fi
sleep 5
cp ~/Library/Logs/DiagnosticReports/ProRangeCreator*.ips smoke/ 2> /dev/null
exit $result
