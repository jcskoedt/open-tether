#!/bin/bash
# Fake gphoto2 for testing Open Tether without a camera. Mimics the commands the app uses.
# FAKE_NO_CAMERA=1 simulates an unplugged camera. FAKE_MODEL: the model --auto-detect reports (default the A7 II).
# Reconnect tests: dev/fake-state/nocamera (unplugged now), nocamera-until (epoch seconds: unplugged until then),
# nocamera-quiet (unplugged, but a hung helper does not notice). usb-gone is read by the app itself (A7TETHER_FAKE_USB).
DIR="$(cd "$(dirname "$0")" && pwd)"
STATE="$DIR/fake-state"
mkdir -p "$STATE"
# The app must never run gphoto2 while a helper holds the camera: write it down, selftest.sh fails on it.
if pgrep -f 'dev/fake-(a7live|camlive)\.py' >/dev/null; then echo "$(date +%T) gphoto2 $*" >>"$STATE/usb-while-live"; fi

until=$(cat "$STATE/nocamera-until" 2>/dev/null)
if [ -n "${FAKE_NO_CAMERA:-}" ] || [ -e "$STATE/nocamera" ] || [ -e "$STATE/nocamera-quiet" ] ||
   { [ -n "$until" ] && [ "$(date +%s)" -lt "$until" ]; }; then
  # The real gphoto2 answers in Danish on a Danish Mac unless the app asks for English.
  if [ "${LC_ALL:-}" = C ]; then echo "*** Error: No camera found. ***" >&2
  else echo "*** Fejl: Intet kamera fundet. ***" >&2; fi
  exit 1
fi

choices_iso="Auto ISO|100|200|400|800|1600|3200|6400|12800"
choices_shutterspeed="30|15|8|4|2|1|1/2|1/4|1/8|1/15|1/30|1/60|1/125|1/250|1/500|1/1000|1/2000|1/4000|1/8000|Bulb"
choices_fnumber="f/2.8|f/3.5|f/4|f/5.6|f/8|f/11|f/16|f/22"
choices_exposurecompensation="-3|-2|-1.7|-1.3|-1|-0.7|-0.3|0|0.3|0.7|1|1.3|1.7|2|3"
choices_whitebalance="Automatic|Daylight|Shade|Cloudy|Tungsten|Fluorescent|Flash"
choices_capturemode="Single Shot|Burst|Continuous Low Speed|Selftimer 2s"
default_capturemode="Single Shot"
default_iso="400"; default_shutterspeed="1/125"; default_fnumber="f/4"
default_exposurecompensation="0"; default_whitebalance="Automatic"

key() { echo "${1//-/}"; }
cur() { local k; k=$(key "$1"); cat "$STATE/$k" 2>/dev/null || eval echo "\$default_$k"; }
label() {
  case $1 in
    iso) echo "ISO Speed" ;; shutterspeed) echo "Shutter Speed" ;; f-number) echo "F-Number" ;;
    exposurecompensation) echo "Exposure Compensation" ;; whitebalance) echo "WhiteBalance" ;; capturemode) echo "Still Capture Mode" ;;
  esac
}
widget() { # name [path]
  local k; k=$(key "$1")
  [ -n "${2:-}" ] && echo "$2"
  echo "Label: $(label "$1")"; echo "Readonly: 0"; echo "Type: RADIO"; echo "Current: $(cur "$1")"
  local ch="choices_$k" i=0
  IFS='|' read -ra arr <<<"${!ch}"
  for c in "${arr[@]}"; do echo "Choice: $i $c"; i=$((i + 1)); done
  echo "END"
}

while [ $# -gt 0 ]; do
  case $1 in
    --list-all-config)
      sleep 0.5
      widget iso /main/imgsettings/iso
      widget whitebalance /main/imgsettings/whitebalance
      widget shutterspeed /main/capturesettings/shutterspeed
      widget f-number /main/capturesettings/f-number
      widget exposurecompensation /main/capturesettings/exposurecompensation
      widget capturemode /main/capturesettings/capturemode
      printf '%s\n' /main/capturesettings/expprogram "Label: Exposure Program" "Readonly: 1" "Type: TEXT" "Current: M" END
      printf '%s\n' /main/status/batterylevel "Label: Battery Level" "Readonly: 1" "Type: TEXT" "Current: 80%" END
      ;;
    --get-config) shift; widget "$1" ;;
    --auto-detect)
      printf '%-31s%s\n' Model Port
      echo "----------------------------------------------------------"
      printf '%-31s%s\n' "${FAKE_MODEL:-Sony Alpha-A7 II (Control)}" "usb:020,007" ;;
    --set-config-value)
      shift; name=${1%%=*}; val=${1#*=}; k=$(key "$name"); ch="choices_$k"
      if ! printf '%s\n' "${!ch}" | tr '|' '\n' | grep -qxF "$val"; then
        echo "*** Error: '$val' is not a valid value for '$name' ***" >&2; exit 1
      fi
      sleep 0.5; echo "$val" >"$STATE/$k" ;;
  esac
  shift
done

