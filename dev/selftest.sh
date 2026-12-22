#!/bin/bash
# Builds the app and tests every feature against the fake camera. No real camera needed.
# SELFTEST_APP=<path to an Open Tether.app> tests that app instead and builds nothing: deps/ and Homebrew are not needed
# (the GitHub workflow older-macos.yml does this on older versions of macOS).
# Output: dev/test-out/ (logs and window snapshots). Exit code = number of failed checks.
set -u
DEV="$(cd "$(dirname "$0")" && pwd)"
DEPS="$DEV/../deps"
BUNDLE="${SELFTEST_APP:-$DEV/../Open Tether.app}"
if [ -n "${SELFTEST_APP:-}" ]; then
  BUNDLE="$(cd "$SELFTEST_APP" 2>/dev/null && pwd)" && [ -x "$BUNDLE/Contents/MacOS/OpenTether" ] \
    || { echo "ERROR: no Open Tether app at SELFTEST_APP=$SELFTEST_APP" >&2; exit 97; }
fi
APP="$BUNDLE/Contents/MacOS/OpenTether"
OUT="$DEV/test-out"
FAKE="$DEV/fake-gphoto2.sh"
LIVE="$DEV/fake-a7live.py"
CAMLIVE="$DEV/fake-camlive.py"
# Camera profiles from the tests go here, never to the user's own.
export A7TETHER_PROFILES="$OUT/profiles"
# The passive USB check (Reconnect.swift) reads this file instead of the I/O Registry: while it exists the camera is off the bus.
export A7TETHER_FAKE_USB="$DEV/fake-state/usb-gone"
# The test pictures are drawn by a script, so the repo owns them.
[ -f "$DEV/frames/1.jpg" ] && [ -f "$DEV/frames/2.jpg" ] || xcrun swift "$DEV/make-frames.swift" "$DEV/frames" || exit 98

if [ -n "${SELFTEST_APP:-}" ]; then echo "== testing $BUNDLE on macOS $(sw_vers -productVersion), nothing is built"
else "$DEV/../build.sh" || exit 99; fi
rm -rf "$OUT" "$DEV/fake-state"
mkdir -p "$OUT/photos/2026-11-28"
cp "$DEV/frames/2.jpg" "$OUT/photos/2026-11-28/A7_20261128-101500.jpg"
# A picture left in the inbox by a session that was cut off must be kept.
mkdir -p "$OUT/photos/.fra-kamera"; cp "$DEV/frames/2.jpg" "$OUT/photos/.fra-kamera/DSC00001.JPG"

# A folder of .cube files for the looks tests, made here: two normal LUTs in two groups and one log LUT (hidden).
LUTDIR="$OUT/luts"
/usr/bin/python3 - "$LUTDIR" <<'PY'
import os, sys
for rel, f in [("Varm/varm.cube", lambda r, g, b: (min(r + .1, 1), g, b * .9)), ("Kold/kold.cube", lambda r, g, b: (r * .9, g, min(b + .1, 1))),
               ("S-Log3/flad.cube", lambda r, g, b: (r, g, b))]:
    path = os.path.join(sys.argv[1], rel); os.makedirs(os.path.dirname(path), exist_ok=True)
    n = 17
    with open(path, "w") as out:
        out.write("LUT_3D_SIZE %d\n" % n)
        for b in range(n):
            for g in range(n):
                for r in range(n): out.write("%.6f %.6f %.6f\n" % f(r / (n - 1), g / (n - 1), b / (n - 1)))
PY

fails=0
echo "== camlive picture queue (no camera is opened)"
if [ ! -f "$DEPS/include/gphoto2/gphoto2.h" ]; then
  echo "SKIPPED: camlive-test needs libgphoto2 in deps/ (build-deps.sh), which is not here"
elif clang -O2 -Wall -Wextra -Wno-unused-function "$DEV/camlive-test.c" -I"$DEPS/include" -L"$DEPS/lib" -lgphoto2 -lgphoto2_port \
    -o "$OUT/camlive-test"; then
  "$OUT/camlive-test" "$OUT" | tee "$OUT/camlive-test.log"; [ "${PIPESTATUS[0]}" = 0 ] || fails=$((fails + 1))
else fails=$((fails + 1)); fi
runapp() { # mode logname [extra env...]
  local mode=$1 name=$2; shift 2
  local root="$OUT/photos"; { [ "$mode" = zoom ] || [ "$mode" = looks ] || [ "$mode" = client ] || [ "$mode" = ghost ] || [ "$mode" = peaking ]; } && root="$OUT/zoom"
  [ "$mode" = generic ] && root="$OUT/generic"
  [ "$mode" = reconnect ] && root="$OUT/reconnect"
  env "$@" A7TETHER_GPHOTO2="$FAKE" A7TETHER_LIVE="$LIVE" A7TETHER_CAMLIVE="$CAMLIVE" A7TETHER_ROOT="$root" A7TETHER_SELFTEST="$mode" \
    A7TETHER_SNAPSHOT="$OUT/$name.png" "$APP" ${APPARGS[@]+"${APPARGS[@]}"} </dev/null >"$OUT/$name.log" 2>&1 &
  local pid=$!
  ( sleep "${LIMIT:-150}"; kill "$pid" 2>/dev/null ) &
  local dog=$!
  wait "$pid"
  kill "$dog" 2>/dev/null
  grep '^SELFTEST' "$OUT/$name.log"
  grep -q 'SELFTEST DONE failures=0' "$OUT/$name.log" || fails=$((fails + 1))
}

echo "== with camera (grid + 4:5 guide, set for this launch only)"
APPARGS=(-grid '<true/>' -crop '4:5')
runapp camera camera
echo "== upright live view (rotated 90°, 9:16 guide)"
APPARGS=(-rotation '<integer>90</integer>' -crop '9:16' -grid '<true/>')
runapp snapshot upright
APPARGS=()
echo "== newest picture instead of live view"
runapp snapshot latest A7TETHER_LATEST=1
echo "== zoom"
mkdir -p "$OUT/zoom/$(date +%Y-%m-%d)"; for i in 1 2; do sips -z 4000 6000 "$DEV/frames/$i.jpg" --out "$OUT/zoom/$(date +%Y-%m-%d)/$i.jpg" >/dev/null; done  # as large as the camera's
runapp zoom zoom
echo "== ghost overlay over live view (4:5 guide and grid above it)"
APPARGS=(-grid '<true/>' -crop '4:5')
runapp ghost ghost
APPARGS=()
echo "== looks (LUT folder made by the test)"
runapp looks looks A7TETHER_LUTDIR="$LUTDIR" A7TETHER_EXPECT_LOOKS=2
echo "== looks with no LUT folder chosen"
runapp looks looks-tom
# The owner's own LUTs, if they are on this Mac (read only): 207 + 8 normal ones, the log ones hidden.
if [ -d "$HOME/Movies/LUTS/SONY_A7II_CUSTOM" ]; then
  echo "== looks from ~/Movies/LUTS"
  runapp looks looks-alle A7TETHER_LUTDIR="$HOME/Movies/LUTS" A7TETHER_EXPECT_LOOKS=215 A7TETHER_LOOK=Food_4
fi
echo "== client window (Klientvisning)"
runapp client client A7TETHER_LUTDIR="$LUTDIR"
echo "== focus peaking: the measure on drawn frames (PeakingCore.swift)"
if xcrun swiftc -O -parse-as-library -target arm64-apple-macos13.0 "$DEV/../PeakingCore.swift" "$DEV/peaking-test.swift" -o "$OUT/peaking-test" \
    && "$OUT/peaking-test" >"$OUT/peaking-test.log"; then :; else fails=$((fails + 1)); fi
grep -v '^PASS' "$OUT/peaking-test.log"
echo "== focus peaking in the app (grid and 4:5 guide above it, drawn 6000x4000 picture at 100 %)"
"$OUT/peaking-test" --write "$OUT/zoom/$(date +%Y-%m-%d)/peak-test.jpg" >/dev/null || fails=$((fails + 1))
APPARGS=(-grid '<true/>' -crop '4:5')
runapp peaking peaking A7TETHER_LUTDIR="$LUTDIR"
APPARGS=()
echo "== update check: a local list of releases, GitHub is never asked (UpdateSelfTest.swift)"
mkdir -p "$OUT/update"
/usr/bin/python3 - "$OUT/update/releases.json" "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUNDLE/Contents/Info.plist")" <<'PY'
import json, sys
v = [int(x) for x in sys.argv[2].split(".")]
v += [0] * (3 - len(v)); v[-1] += 1
nxt, page = "v" + ".".join(map(str, v)), "https://github.com/jcskoedt/open-tether/releases/tag/"
rel = lambda tag, draft=False: {"tag_name": tag, "draft": draft, "prerelease": True, "html_url": page + tag}
json.dump([rel("v99.0.0", True), rel("nightly"), {"draft": False}, rel(nxt), rel("v" + sys.argv[2])], open(sys.argv[1], "w"))
PY
runapp update update A7TETHER_UPDATE_URL="$OUT/update/releases.json"
echo "== page with all pictures"
runapp snapshot library A7TETHER_PAGE=library
echo "== another brand: fake Canon on camlive"
runapp generic generic FAKE_MODEL="Canon EOS 5D Mark IV"
echo "== no camera"
runapp nocamera nocamera FAKE_NO_CAMERA=1

echo "== reconnect: camera unplugged, helper hangs or dies, shot cut off, wake from sleep"
LIMIT=300 runapp reconnect reconnect A7TETHER_BACKOFF_AFTER=6 A7TETHER_HANG_AFTER=14
rm -f "$DEV/fake-state/nocamera" "$DEV/fake-state/nocamera-until" "$DEV/fake-state/nocamera-quiet" "$DEV/fake-state/hang" \
  "$DEV/fake-state/crash" "$DEV/fake-state/die-on-shoot" "$DEV/fake-state/usb-gone" "$DEV/fake-state/slow-transfer"

echo "== kill (SIGTERM) stops live view"
A7TETHER_TESTPREFS=1 A7TETHER_GPHOTO2="$FAKE" A7TETHER_LIVE="$LIVE" A7TETHER_CAMLIVE="$CAMLIVE" A7TETHER_ROOT="$OUT/photos" "$APP" </dev/null >"$OUT/sigterm.log" 2>&1 &
pid=$!
sleep 6
before=$(pgrep -f dev/fake-a7live | wc -l | tr -d ' ')
# Quit while a picture is on its way: it must still be saved.
count() { find "$OUT/photos" -maxdepth 2 -iname "OT_*.arw" | wc -l | tr -d ' '; }
n=$(count); mkdir -p "$DEV/fake-state"; touch "$DEV/fake-state/press"; sleep 1
kill "$pid"; sleep 4
echo "picture on its way when quitting: $n -> $(count) RAW files"
[ "$(count)" -eq $((n + 1)) ] || fails=$((fails + 1))
after=$(pgrep -f dev/fake-a7live | wc -l | tr -d ' ')
echo "live view processes: before kill $before, after $after"
[ "$before" -ge 1 ] && [ "$after" -eq 0 ] || fails=$((fails + 1))

echo "== picture folder tests (PhotoStore.swift)"
(echo "import Foundation"; sed -n '/^struct Shot:/,/^}/p' "$DEV/../A7Tether.swift") > "$OUT/Shot.swift"
if xcrun swiftc -swift-version 5 -parse-as-library "$DEV/../PhotoStore.swift" "$DEV/store-test.swift" "$OUT/Shot.swift" -o "$OUT/store-test"; then
  "$OUT/store-test" >"$OUT/store-test.log" || fails=$((fails + 1))
  grep '^FAIL' "$OUT/store-test.log"; tail -1 "$OUT/store-test.log"
else fails=$((fails + 1)); fi
echo "== gphoto2 runs while a helper held the camera: $(cat "$DEV/fake-state/usb-while-live" 2>/dev/null | wc -l | tr -d ' ') (want 0)"
[ -e "$DEV/fake-state/usb-while-live" ] && { cat "$DEV/fake-state/usb-while-live"; fails=$((fails + 1)); }
echo "== leftovers after all runs: $(pgrep -f dev/fake- | wc -l | tr -d ' ') (want 0)"
pgrep -f dev/fake- >/dev/null && fails=$((fails + 1))
echo "== saved test photos:"; ls "$OUT/photos"/* "$OUT/generic"/*
echo "== camera profiles:"; ls "$OUT/profiles"
echo "SELFTEST lines: $(cat "$OUT"/*.log | grep -c '^SELFTEST PASS') PASS, $(cat "$OUT"/*.log | grep -c '^SELFTEST FAIL') FAIL"
echo "FAILED RUNS/CHECKS: $fails"
exit $fails
