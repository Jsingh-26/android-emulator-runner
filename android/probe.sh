#!/usr/bin/env bash
# Probes for the cloud Android route (docs/future-plan.md, "Cloud Android route"). Runs on a GitHub Actions runner.
#   MODE=runner  KVM, RAM, emulator boot, crex installed from the release APKs with no Google account (US IP: an empty
#                ad slot here proves nothing; this only shows whether crex opens).
#   MODE=tunnel  chisel to the bom1 sandbox, no emulator: exit IP through SOCKS, held ~4 min, then fails once stopped.
#   MODE=full    tunnel + iptables + emulator as user emu: exit IP from inside the guest, then 3 crex loads.
#   MODE=check   as full, but stops at the first load with a filled ad view: $OUT/best.png and $OUT/best.json
#                (the production Android check, android/check.sh).
# Never taps an ad. Outputs go to $OUT (uploaded as the run artifact).
set -uo pipefail
MODE="${MODE:?}"; OUT="${OUT:-$PWD/out}"; mkdir -p "$OUT"
TUN=$( { [ "$MODE" = full ] || [ "$MODE" = check ]; } && echo 1 || echo 0)
HERE="$(cd "$(dirname "$0")" && pwd)"
PKG=in.cricketexchange.app.cricketexchange
IMG="system-images;android-34;google_apis_playstore;x86_64"
SDK="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"
ADB="$SDK/platform-tools/adb"
log() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$OUT/summary.txt"; }

ipcheck_host() { curl -s --max-time 8 --socks5-hostname 127.0.0.1:1080 'http://ip-api.com/json?fields=countryCode,city,as'; }

if [ "$MODE" = tunnel ]; then
  bash "$HERE/net.sh" up "$TUNNEL_URL" "$TUNNEL_AUTH" || { log "FAIL tunnel up"; exit 1; }
  for i in 1 2 3 4 5; do log "exit ip check $i: $(ipcheck_host)"; sleep 55; done
  bash "$HERE/net.sh" down; sleep 2
  r=$(ipcheck_host); log "after chisel stopped: '${r}' (empty = fails closed)"
  exit 0
fi

# --- emulator modes ---
log "nproc=$(nproc) mem=$(free -m | awk '/Mem:/{print $2" MB total, "$7" MB avail"}') kvm=$(ls -l /dev/kvm 2>&1)"
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm.rules >/dev/null
sudo udevadm control --reload-rules && sudo udevadm trigger --name-match=kvm
yes | "$SDK/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null 2>&1
SM="$SDK/cmdline-tools/latest/bin/sdkmanager"
"$SM" "emulator" "platform-tools" "$IMG" > "$OUT/sdkmanager.log" 2>&1 \
  || "$SM" "emulator" "platform-tools" "${IMG//;//}" >> "$OUT/sdkmanager.log" 2>&1 || { log "FAIL sdkmanager"; exit 1; }
ls "$SDK/system-images/android-34/google_apis_playstore/x86_64/system.img" >/dev/null 2>&1 || { log "FAIL system image missing"; exit 1; }

RUNAS=""; EXTRA=""
if [ "$TUN" = 1 ]; then
  bash "$HERE/net.sh" up "$TUNNEL_URL" "$TUNNEL_AUTH" || { log "FAIL tunnel up"; exit 1; }
  log "host exit ip: $(ipcheck_host)"
  # The same path the emulator will use: user emu, plain HTTP, DNS through the redirect. Must exit from Mumbai.
  e=$(sudo -u emu curl -s --max-time 15 'http://ip-api.com/json?fields=countryCode,city,as' 2>&1)
  log "user emu exit ip (iptables path): ${e:-empty}"
  echo "$e" | grep -q '"countryCode":"IN"' || { log "FAIL iptables path"; { sudo iptables -t nat -L OUTPUT -v -n; sudo iptables -L OUTPUT -v -n; tail -5 /tmp/singbox.log /tmp/singbox.out; } >> "$OUT/summary.txt" 2>&1; exit 1; }
  RUNAS="sudo -u emu -H env ANDROID_SDK_ROOT=$SDK ANDROID_HOME=$SDK"
  EXTRA="-dns-server 8.8.8.8"
  sudo chmod o+rx "$SDK" 2>/dev/null || true
fi
AVDHOME=$([ "$TUN" = 1 ] && echo /home/emu/.android/avd || echo "$HOME/.android/avd")
$RUNAS mkdir -p "$AVDHOME"
echo no | $RUNAS env ANDROID_AVD_HOME="$AVDHOME" "$SDK/cmdline-tools/latest/bin/avdmanager" create avd -n crex -k "$IMG" -d pixel_6 --force > "$OUT/avdmanager.log" 2>&1
[ -f "$AVDHOME/crex.ini" ] || { log "FAIL avd not created"; cat "$OUT/avdmanager.log" | tail -5 | tee -a "$OUT/summary.txt"; exit 1; }
CFG="$AVDHOME/crex.avd/config.ini"
$RUNAS sed -i 's/^hw.ramSize=.*/hw.ramSize=4096/; s/^PlayStore.enabled=.*/PlayStore.enabled=yes/' "$CFG"

# The emulator trusts the adb key of whoever runs it; give user emu the runner's key so adb is authorised.
if [ "$TUN" = 1 ]; then
  "$ADB" start-server >/dev/null 2>&1
  sudo mkdir -p /home/emu/.android && sudo cp "$HOME"/.android/adbkey "$HOME"/.android/adbkey.pub /home/emu/.android/
  sudo chown -R emu:emu /home/emu/.android
fi
t0=$(date +%s)
$RUNAS env ANDROID_AVD_HOME="$AVDHOME" nohup "$SDK/emulator/emulator" -avd crex -no-window -no-audio -no-boot-anim -no-snapshot \
  -gpu swiftshader_indirect -timezone Asia/Kolkata -memory 4096 $EXTRA > "$OUT/emulator.log" 2>&1 &
timeout 300 "$ADB" wait-for-device || { log "FAIL no device after 5 min"; tail -5 "$OUT/emulator.log" | tee -a "$OUT/summary.txt"; exit 1; }
until [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
  sleep 5; [ $(( $(date +%s) - t0 )) -gt 600 ] && { log "FAIL boot over 10 min"; exit 1; }
done
log "boot took $(( $(date +%s) - t0 ))s"

if [ "$TUN" = 1 ]; then
  q='printf "GET /json?fields=countryCode,city,as HTTP/1.0\r\nHost: ip-api.com\r\n\r\n"'
  g=""
  for i in $(seq 1 18); do   # the guest's network comes up a little after boot_completed
    g=$("$ADB" shell "$q | nc ip-api.com 80" 2>&1 | tail -1)
    echo "$g" | grep -q countryCode && break
    [ $i = 6 ] && log "guest by name empty so far; by IP: $("$ADB" shell "$q | nc 208.95.112.1 80" 2>&1 | tail -1)"
    sleep 5
  done
  log "guest exit ip: $g"
  if ! echo "$g" | grep -q '"countryCode":"IN"'; then
    log "FAIL guest ip not IN, crex not opened. Diagnostics:"
    { echo "--- guest net"; "$ADB" shell 'ip route; getprop net.dns1; dumpsys connectivity | grep -m3 -iE "NetworkAgentInfo|VALIDATED"' 2>&1
      echo "--- nat"; sudo iptables -t nat -L OUTPUT -v -n; echo "--- filter"; sudo iptables -L OUTPUT -v -n
      echo "--- redsocks"; tail -5 /tmp/singbox.log /tmp/singbox.out; echo "--- chisel"; tail -8 /tmp/chisel.log | sed 's/crex:[^ @]*/crex:***/g'; } >> "$OUT/summary.txt" 2>&1
    exit 1
  fi
  python3 "$HERE/hosts.py" "$OUT/hosts.json" > "$OUT/hosts.txt" 2>&1 & METER=$!
  log "reject counter: $(sudo iptables -L OUTPUT -v -n | grep REJECT | awk '{print $1" pkts"}')"
fi

# crex from the private crex repo release (read-only token secret), checksums verified
if [ -z "${GH_TOKEN:-}" ]; then log "no CREX_APK_TOKEN secret yet: boot checked, crex not installed"; exit 0; fi
mkdir -p apk && gh release download crex-apk-26.12.02 --repo Jsingh-26/crex --dir apk --clobber
(cd apk && sha256sum -c "$HERE/apk.sha256") >> "$OUT/summary.txt" 2>&1 || { log "FAIL apk checksum"; exit 1; }
"$ADB" install-multiple apk/base.apk apk/split_config.x86_64.apk apk/split_config.xxhdpi.apk >> "$OUT/summary.txt" 2>&1 \
  || { log "FAIL install"; exit 1; }
"$ADB" shell pm grant $PKG android.permission.POST_NOTIFICATIONS
log "crex installed: $("$ADB" shell dumpsys package $PKG | grep -m1 versionName | tr -d '\r ')"

focus() { local f; f=$("$ADB" shell dumpsys window | grep -m1 mCurrentFocus | grep -oE '[A-Za-z0-9_.]+/[A-Za-z0-9_.]+' | head -1); echo "${f##*.}"; }
dump() { "$ADB" shell uiautomator dump /sdcard/u.xml >/dev/null 2>&1; "$ADB" exec-out cat /sdcard/u.xml; }
# All windows (pop-ups such as the test-device native ad validator are their own window); falls back to the app window.
dumpall() { "$ADB" shell uiautomator dump --windows /sdcard/w.xml >/dev/null 2>&1 && "$ADB" exec-out cat /sdcard/w.xml || dump; }
tap_in() { # tap the centre of the first node whose text is exactly $2 in dump file $1 (dialogs only, never an ad)
  local b; b=$(grep -oE "text=\"$2\"[^>]*bounds=\"\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]\"" "$1" | grep -oE '\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]' | head -1)
  [ -z "$b" ] && return 1
  set -- $(echo "$b" | tr '[],' '   '); "$ADB" shell input tap $(( ($1+$3)/2 )) $(( ($2+$4)/2 )); sleep 2
}
# Status bar for screenshots (owner, 12-Dec-2026: date beside the clock): Android's demo mode hides notification
# icons; the clock is set to the real IST time just before each picture, and the date is written after it.
command -v convert >/dev/null || sudo apt-get install -y -qq imagemagick fonts-dejavu-core >/dev/null 2>&1 || log "WARN imagemagick install failed"
"$ADB" shell settings put global sysui_demo_allowed 1 >/dev/null 2>&1
demo() { "$ADB" shell am broadcast -a com.android.systemui.demo -e command "$@" >/dev/null 2>&1; }
demo enter; demo notifications -e visible false
clock_now() { demo clock -e hhmm "$(TZ=Asia/Kolkata date +%H%M)"; sleep 1; }
stamp_date() { # $1 png, $2 all-windows dump: write "Sat, 12 Dec 2026" after the status-bar clock
  local b x y h d; b=$(grep -oE 'resource-id="com.android.systemui:id/clock"[^>]*bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' "$2" | grep -oE '\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]' | head -1)
  [ -z "$b" ] && b="[60,40][160,90]"
  set -- "$1" $(echo "$b" | tr '[],' '   ')
  x=$(( $4 + 22 )); h=$(( $5 - $3 )); d=$(TZ=Asia/Kolkata date '+%a, %-d %b %Y')
  convert "$1" -font DejaVu-Sans -pointsize $(( h * 28 / 100 )) -fill '#636363' -gravity NorthWest \
    -annotate +${x}+$(( $3 + h * 35 / 100 )) "$d" "$1" 2>>"$OUT/stamp.err" || log "WARN date not drawn: $(tail -1 "$OUT/stamp.err")"
}
# The emulator's Bluetooth stack crashes on start ("Bluetooth keeps stopping"); switch it off.
"$ADB" shell cmd bluetooth_manager disable >/dev/null 2>&1; "$ADB" shell settings put global bluetooth_on 0 >/dev/null 2>&1

LOADS=$([ "$TUN" = 1 ] && echo 3 || echo 1)
for n in $(seq 1 $LOADS); do
  "$ADB" shell am force-stop $PKG; "$ADB" logcat -c
  "$ADB" shell monkey -p $PKG -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  home=0; taps=""; relaunch=0; fill=""; t1=$(date +%s); X="$OUT/cur.xml"
  # Up to 150 s: answer dialogs (owner, 11-Dec-2026: tap "Consent"; skip onboarding; dismiss the test-device
  # validator; close a crashed system app), and stop as soon as an ad view shows its "Test Ad" stamp.
  while [ $(( $(date +%s) - t1 )) -lt 150 ]; do
    sleep 4; f=$(focus); dump > "$X"
    [ "$f" = HomeActivity ] && [ $home = 0 ] && home=$(( $(date +%s) - t1 ))
    for t in "Close app" "Skip for now" "Consent" "Dismiss"; do tap_in "$X" "$t" && taps="$taps,$t"; done
    if [ $home != 0 ] && ! "$ADB" shell dumpsys window | grep -m1 mCurrentFocus | grep -q cricketexchange && [ $relaunch -lt 2 ]; then
      relaunch=$((relaunch+1)); "$ADB" shell monkey -p $PKG -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1; continue
    fi
    v=$(python3 "$HERE/adviews.py" "$X")
    if echo "$v" | grep -q '"testAd": true'; then
      # Give pop-ups time to appear over the ad, answer them, then check again on a fresh dump before the picture.
      sleep 4; dumpall > "$OUT/win.xml"
      for t in "Dismiss" "Consent" "Close app"; do tap_in "$OUT/win.xml" "$t" && taps="$taps,$t+"; done
      dump > "$X"; v=$(python3 "$HERE/adviews.py" "$X")
      echo "$v" | grep -q '"testAd": true' && [ -z "$(echo "$v" | grep -oE '"dialogs": \[[^]]+\]')" ] && { fill="$v"; break; }
    fi
  done
  clock_now; shotat=$(date -u +%Y-%m-%dT%H:%M:%SZ); "$ADB" exec-out screencap -p > "$OUT/load$n.png"; dump > "$OUT/load$n.xml"; dumpall > "$OUT/load${n}_all.xml"; stamp_date "$OUT/load$n.png" "$OUT/load${n}_all.xml"; "$ADB" logcat -d > "$OUT/load$n.log"
  L="$OUT/load$n.log"; v=$(python3 "$HERE/adviews.py" "$OUT/load$n.xml")
  log "load $n: home_at=${home}s took=$(( $(date +%s) - t1 ))s taps=${taps#,} relaunch=$relaunch focus_end=$(focus) adreq=$(grep -c 'pubads.g.doubleclick.net' "$L") nofill=$(grep -c NO_FILL "$L") crash=$(grep -c 'FATAL EXCEPTION' "$L") filled_at_stop=$([ -n "$fill" ] && echo yes || echo no) views=$v validator_window=$(grep -c 'native ad validator' "$OUT/load${n}_all.xml") windows_dump=$(grep -c '<window' "$OUT/load${n}_all.xml")"
  if [ "$MODE" = check ] && [ -n "$fill" ] && echo "$v" | grep -q '"testAd": true'; then
    # The validator pop-up is its own window and can come back after Dismiss. If it is in the all-windows dump,
    # tap Dismiss again and take the picture again. (Its window can also linger in the dump after it has gone
    # from the screen, seen 12-Dec-2026, so it does not by itself reject the picture.)
    if tap_in "$OUT/load${n}_all.xml" "Dismiss"; then
      sleep 2; clock_now; shotat=$(date -u +%Y-%m-%dT%H:%M:%SZ); "$ADB" exec-out screencap -p > "$OUT/load$n.png"; stamp_date "$OUT/load$n.png" "$OUT/load${n}_all.xml"
      dump > "$OUT/load$n.xml"; v=$(python3 "$HERE/adviews.py" "$OUT/load$n.xml"); log "load $n: validator dismissed again before the picture"
    fi
    if echo "$v" | grep -q '"testAd": true'; then
      cp "$OUT/load$n.png" "$OUT/best.png"; echo "$v" > "$OUT/best.json"; echo "$shotat" > "$OUT/best.at"; break
    fi
  fi
done
if [ -n "${METER:-}" ]; then kill -TERM $METER 2>/dev/null; sleep 3; log "$(cat "$OUT/hosts.txt" | head -14)"; fi
[ "$TUN" = 1 ] && bash "$HERE/net.sh" down
exit 0
