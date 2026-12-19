#!/bin/bash
# Builds "Open Tether.app" next to this script, for macOS 13 and newer on Apple silicon. Needs Xcode Command Line Tools
# and deps/: gphoto2, libgphoto2 and libusb built from source by build-deps.sh. The finished app carries them inside
# (bundle-libs.sh), so neither this Mac nor the ones it runs on need Homebrew.
set -euo pipefail
cd "$(dirname "$0")"
APP="Open Tether.app"
MIN=13.0  # also LSMinimumSystemVersion below, and in build-deps.sh
DEPS="$PWD/deps"
if [ ! -f "$DEPS/versions.txt" ]; then
  echo "ERROR: deps/ is missing: the libraries for the app have not been built yet. Make it once (about a minute):" >&2
  echo "  ./build-deps.sh <folder with the source archives>" >&2
  echo "The archives are in Open-Tether-third-party-source.tar: https://github.com/jcskoedt/open-tether/releases" >&2
  exit 1
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
xcrun swiftc -O -swift-version 5 -target "arm64-apple-macos$MIN" -parse-as-library *.swift -o "$APP/Contents/MacOS/OpenTether"
CC=(clang -arch arm64 "-mmacosx-version-min=$MIN" -Werror=unguarded-availability-new -O2 -Wall -Wextra "-I$DEPS/include" "-L$DEPS/lib")
"${CC[@]}" a7live.c -lusb-1.0 -Wl,-headerpad_max_install_names -o "$APP/Contents/MacOS/a7live"
codesign --force -s - "$APP/Contents/MacOS/a7live" >/dev/null 2>&1
# The general helper for every other camera. Without it the app still works with the A7 II.
if [ -f camlive.c ]; then
  if "${CC[@]}" camlive.c -lgphoto2 -lgphoto2_port -Wl,-headerpad_max_install_names -o "$APP/Contents/MacOS/camlive"; then
    codesign --force -s - "$APP/Contents/MacOS/camlive" >/dev/null 2>&1
  else
    echo "WARNING: camlive.c did not compile. The app is built without it: only the Sony A7 II will work." >&2
  fi
else
  echo "Note: no camlive.c yet, so only the Sony A7 II will work." >&2
fi
mkdir -p "$APP/Contents/Resources"
# gphoto2, libgphoto2 with its drivers, libusb and what they need, plus their licences: no Homebrew on the user's Mac.
./bundle-libs.sh "$APP" "$DEPS"
cat >"$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>OpenTether</string>
  <key>CFBundleIdentifier</key><string>io.github.jcskoedt.opentether</string>
  <key>CFBundleName</key><string>Open Tether</string>
  <key>CFBundleDisplayName</key><string>Open Tether</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.9.1</string>
  <key>LSMinimumSystemVersion</key><string>$MIN</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force -s - "$APP" >/dev/null 2>&1
codesign --verify --deep --strict "$APP"
echo "Built: $PWD/$APP"
