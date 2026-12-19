#!/bin/bash
# Builds "Open Tether.app" next to this script. Needs Xcode Command Line Tools and, on the build Mac only,
# gphoto2 (brew install gphoto2). The finished app carries gphoto2, libgphoto2 and libusb inside (bundle-libs.sh),
# so the Macs it runs on need no Homebrew.
set -euo pipefail
cd "$(dirname "$0")"
APP="Open Tether.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
xcrun swiftc -O -swift-version 5 -parse-as-library *.swift -o "$APP/Contents/MacOS/OpenTether"
BREW="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
clang -O2 -Wall -Wextra a7live.c -I"$BREW/include" -L"$BREW/lib" -lusb-1.0 -Wl,-headerpad_max_install_names -o "$APP/Contents/MacOS/a7live"
codesign --force -s - "$APP/Contents/MacOS/a7live" >/dev/null 2>&1
# The general helper for every other camera. Without it the app still works with the A7 II.
if [ -f camlive.c ]; then
  if clang -O2 -Wall -Wextra camlive.c -I"$BREW/include" -L"$BREW/lib" -lgphoto2 -lgphoto2_port -Wl,-headerpad_max_install_names -o "$APP/Contents/MacOS/camlive"; then
    codesign --force -s - "$APP/Contents/MacOS/camlive" >/dev/null 2>&1
  else
    echo "WARNING: camlive.c did not compile. The app is built without it: only the Sony A7 II will work." >&2
  fi
else
  echo "Note: no camlive.c yet, so only the Sony A7 II will work." >&2
fi
mkdir -p "$APP/Contents/Resources"
# gphoto2, libgphoto2 with its drivers, libusb and what they need, plus their licences: no Homebrew on the user's Mac.
./bundle-libs.sh "$APP" "$BREW"
cat >"$APP/Contents/Info.plist" <<'EOF'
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
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
codesign --force -s - "$APP" >/dev/null 2>&1
codesign --verify --deep --strict "$APP"
echo "Built: $PWD/$APP"
