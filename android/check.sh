#!/usr/bin/env bash
# One production Android check, started by the crex checker (Vercel) through workflow_dispatch with a job id.
# Gets this job's tunnel from Vercel, runs probe.sh in check mode (emulator behind the Mumbai tunnel, up to
# 3 crex loads, stops at the first filled ad view), posts the screenshot back, and always tells Vercel to stop
# the tunnel. Secrets: CREX_SECRET (shared with the checker), CREX_BYPASS (Vercel deployment protection).
# Public repo: nothing secret is echoed; the tunnel password is masked; no artifact is uploaded.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; OUT="${OUT:-$PWD/out}"; mkdir -p "$OUT"
API="https://crex-jsingh-26s-projects.vercel.app/api/android"
H=(-H "x-crex-secret: $CREX_SECRET" -H "x-vercel-protection-bypass: $CREX_BYPASS")
problem=""
stop() { # always: stop the tunnel sandbox on Vercel, passing on any problem for the Health tab
  curl -s --max-time 60 "${H[@]}" -H 'content-type: application/json' -X POST "$API?op=stop&job=$JOB" \
    --data "$(python3 -c 'import json,sys; print(json.dumps({"problem": sys.argv[1]} if sys.argv[1] else {}))' "$problem")" >/dev/null || true
}
trap stop EXIT
j=$(curl -s --max-time 30 "${H[@]}" "$API?op=job&job=$JOB")
url=$(echo "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("url",""))' 2>/dev/null)
auth=$(echo "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("auth",""))' 2>/dev/null)
[ -n "$auth" ] && echo "::add-mask::$auth" && echo "::add-mask::${auth#crex:}"
if [ -z "$url" ] || [ -z "$auth" ]; then problem="runner could not get job $JOB from the checker"; echo "could not get the job"; exit 1; fi
MODE=check OUT="$OUT" TUNNEL_URL="$url" TUNNEL_AUTH="$auth" bash "$HERE/probe.sh"; rc=$?
if [ ! -f "$OUT/best.png" ]; then
  problem="no filled ad view in 3 crex loads (exit $rc): $(grep -E 'FAIL|load [0-9]' "$OUT/summary.txt" | tail -4 | cut -c1-200 | tr '\n' ' ')"
  echo "no filled ad view in 3 loads"; exit 0
fi
img="$OUT/best.png"
command -v convert >/dev/null && convert "$img" -quality 85 "$OUT/best.jpg" && img="$OUT/best.jpg"
python3 - "$img" "$OUT/best.json" "$OUT/best.at" > "$OUT/capture.json" <<'PY'
import base64, json, sys
print(json.dumps({"image": base64.b64encode(open(sys.argv[1], "rb").read()).decode(),
                  "views": json.load(open(sys.argv[2])), "at": open(sys.argv[3]).read().strip()}))
PY
r=$(curl -s --max-time 90 "${H[@]}" -H 'content-type: application/json' -X POST "$API?op=capture&job=$JOB" --data @"$OUT/capture.json")
# Public log: counts only, no rule names.
echo "capture: $(echo "$r" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("rules matched:", len(d.get("matchedRules") or []), "filled:", d.get("filled"), "error:", bool(d.get("error")))' 2>&1)"
echo "$r" | grep -q '"error"' && problem="capture upload failed: $(echo "$r" | cut -c1-200)"
exit 0
