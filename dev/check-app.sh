#!/bin/bash
# Proves that a built app can run on its own on macOS 13 and newer: nothing newer, nothing from Homebrew or the build Mac.
# Usage: dev/check-app.sh "<path to Open Tether.app>"     Exit code = number of failed checks.
# CHECK_REF=<another Open Tether.app> to compare the list of cameras with (default: the one in /Applications, if any).
set -u
APP="${1:?Usage: dev/check-app.sh <path to Open Tether.app>}"
APP="$(cd "$APP" && pwd)" || exit 99
REF="${CHECK_REF:-/Applications/Open Tether.app}"
MIN=13.0
MIN_CAMERAS=2790  # with libgphoto2 2.5.34 and its 17 drivers; fewer means that a driver did not load
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fails=0
ok() { echo "PASS  $1"; }
bad() { echo "FAIL  $1"; fails=$((fails + 1)); }
result() { # <file with problems> <what was checked>
  if [ -s "$1" ]; then bad "$2"; sed 's/^/        /' "$1" | head -40; else ok "$2"; fi
}
newer() { [ "$(printf '%s\n%s\n' "$1" "$MIN" | sort -t. -k1,1n -k2,2n | tail -1)" != "$MIN" ]; }

echo "== $APP, checked on macOS $(sw_vers -productVersion) ($(uname -m))"
machos=()
while IFS= read -r f; do
  case "$(file -b "$f")" in Mach-O*) machos+=("$f") ;; esac
done < <(find "$APP" -type f | sort)
[ ${#machos[@]} -ge 30 ] && ok "${#machos[@]} programs, libraries and drivers found" || bad "only ${#machos[@]} Mach-O files found"

# 1. Built for macOS 13 and Apple silicon.
: >"$T/os"; : >"$T/arch"
for f in "${machos[@]}"; do
  n="${f#"$APP"/Contents/}"
  lipo -archs "$f" | grep -qw arm64 || echo "$n: $(lipo -archs "$f")" >>"$T/arch"
  os="$(otool -l "$f" | awk '/cmd LC_BUILD_VERSION/ { b = 1 } /cmd LC_VERSION_MIN_MACOSX/ { v = 1 } b && $1 == "minos" { print $2; exit } v && $1 == "version" { print $2; exit }')"
  if [ -z "$os" ] || newer "$os"; then echo "$n: macOS ${os:-unknown}" >>"$T/os"; fi
done
result "$T/os" "every file is built for macOS $MIN or older"
result "$T/arch" "every file is for Apple silicon"
plist="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")"
newer "$plist" && bad "Info.plist asks for macOS $plist" || ok "Info.plist asks for macOS $plist"

# 2. Load commands: only the app's own files and parts of macOS that macOS 13 has. Weak ones may be missing there.
KNOWN=" libSystem.B libobjc.A libiconv.2 libxml2.2 libcurl.4 libz.1 libc++.1
 Accelerate CFNetwork AppKit Combine CoreFoundation CoreGraphics CoreImage CoreServices CoreText Foundation IOKit ImageIO QuartzCore Security SwiftUI UniformTypeIdentifiers
 libswiftCore libswiftCoreFoundation libswiftDarwin libswiftDispatch libswiftObjectiveC libswift_Concurrency libswiftos
 libswiftAppKit libswiftCoreGraphics libswiftFoundation libswiftCombine libswift_StringProcessing libswiftIOKit libswiftQuartzCore
 libswiftCoreImage libswiftMetal libswiftUniformTypeIdentifiers libswiftXPC libswiftsimd libswiftOSLog libswiftCoreAudio libswiftAccelerate "
: >"$T/paths"; : >"$T/libs"
for f in "${machos[@]}"; do
  n="${f#"$APP"/Contents/}"
  otool -l "$f" | grep -E '^ +(name|path) ' | grep -vE ' (/usr/lib/|/System/Library/|@loader_path/|@executable_path/)' | sed "s|^ *|$n: |" >>"$T/paths"
  otool -l "$f" | awk '$1 == "cmd" { c = $2 } c == "LC_LOAD_DYLIB" && $1 == "name" { print $2 }' | while read -r lib; do
    case "$lib" in
      @loader_path/*) [ -f "$(dirname "$f")/${lib#@loader_path/}" ] || echo "$n: $lib is not in the app" ;;
      *) b="$(basename "$lib" .dylib)"; case " $(echo $KNOWN) " in *" $b "*) ;; *) echo "$n: $lib is not known from macOS $MIN" ;; esac ;;
    esac
  done >>"$T/libs"
done
result "$T/paths" "no paths to Homebrew, /usr/local or the build folder in load commands"
result "$T/libs" "every library is in the app or in macOS $MIN"

# 3. Texts: nothing about the Mac it was built on.
(cd "$APP" && grep -raoE '(/Users/|/private/tmp/|/private/var/folders/|/home/|/opt/homebrew/(Cellar|opt|lib|etc|share))[A-Za-z0-9._/-]*' . | sort | uniq -c) >"$T/texts"
result "$T/texts" "no home folder, build folder or Homebrew folder in any file"

codesign --verify --deep --strict "$APP" 2>"$T/sign"; [ $? = 0 ] && : >"$T/sign"
result "$T/sign" "codesign --verify --deep --strict"

# 4. Functions newer than macOS 13. In our C code and libraries a weak one means just that; the SDK's headers tell for the rest.
: >"$T/weak"; : >"$T/undef"; : >"$T/swiftweak"
for f in "${machos[@]}"; do
  n="${f#"$APP"/Contents/}"
  nm -mu "$f" 2>/dev/null >"$T/nm"
  if [ "$n" = MacOS/OpenTether ]; then grep ' weak external ' "$T/nm" | awk '{ print $4 }' | xcrun swift-demangle >>"$T/swiftweak"
  else grep ' weak external ' "$T/nm" | sed "s|^ *|$n: |" >>"$T/weak"; fi
  grep -v '@\|(from libgphoto2\|(from libusb\|(from libexif\|(from libltdl\|(from libpopt\|(from libjpeg' "$T/nm" | sed -n 's/.*external \(_[^ ]*\).*/\1/p' >>"$T/undef"
done
result "$T/weak" "no weakly linked functions in gphoto2, the libraries and the helpers"
sort -u "$T/undef" | sed 's/^_//' | grep -v '^\$s\|^_*swift_\|^OBJC_METACLASS' >"$T/c"
{ cat <<'H'
#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <Security/Security.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <arpa/inet.h>
#include <curl/curl.h>
#include <dirent.h>
#include <dlfcn.h>
#include <fnmatch.h>
#include <glob.h>
#include <iconv.h>
#include <ifaddrs.h>
#include <langinfo.h>
#include <libgen.h>
#include <libxml/parser.h>
#include <locale.h>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>
#include <netdb.h>
#include <objc/message.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <regex.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <termios.h>
#include <utime.h>
H
  sed 's/^/#undef /' "$T/c" | grep -v '\$\|\.'
  echo 'void check(void) {'
  while read -r s; do case "$s" in
    'OBJC_CLASS_$_'*) echo "  (void)[${s#OBJC_CLASS_\$_} class];" ;; *'$'*|*.*) ;; *) echo "  (void)&$s;" ;; esac; done <"$T/c"
  echo '}'; } >"$T/check.m"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
xcrun clang -fsyntax-only -ferror-limit=0 -w -target "arm64-apple-macos$MIN" -isysroot "$SDK" -I"$SDK/usr/include/libxml2" \
  -Werror=unguarded-availability-new -Werror=unguarded-availability "$T/check.m" 2>"$T/clang"
grep 'fatal error' "$T/clang" >"$T/fatal" && bad "the SDK lacks a header: $(head -1 "$T/fatal")"
grep -E "error: .*(only available|introduced)" "$T/clang" | sed 's/.*error: //' | sort -u >"$T/new"
result "$T/new" "$(wc -l <"$T/c" | tr -d ' ') C functions and classes used: none newer than macOS $MIN (SDK $(xcrun --show-sdk-version))"
grep 'undeclared identifier' "$T/clang" | sed "s/.*undeclared identifier '\([^']*\)'.*/\1/" | sort -u | tr '\n' ' ' >"$T/unknown"
echo "NOTE  not in the public headers, so not checked here: $(cat "$T/unknown")"
grep 'error:' "$T/clang" | grep -v 'undeclared identifier\|only available' | sed 's/.*error: /NOTE  compiler: /' | sort -u | head -5
echo "NOTE  Swift symbols that may be missing on an older macOS (the compiler only lets them be used where they exist): $(sort -u "$T/swiftweak" | wc -l | tr -d ' ')"
sort -u "$T/swiftweak" | head -20 | sed 's/^/        /'

# 5. The bundled gphoto2 finds all its drivers, with Homebrew and the build folder out of reach.
cameras() { # app
  env -i HOME="$T" LC_ALL=C CAMLIBS="$1/Contents/Frameworks/camlibs" IOLIBS="$1/Contents/Frameworks/iolibs" \
    sandbox-exec -p "(version 1)(allow default)(deny file-read* (subpath \"/opt/homebrew\") (subpath \"/usr/local\") (subpath \"$(cd "$(dirname "$0")/.." && pwd -P)/deps\"))" \
    "$1/Contents/MacOS/gphoto2" "$2" 2>"$T/err"
}
cameras "$APP" --list-cameras | grep '^	"' | sort >"$T/cams"
n="$(wc -l <"$T/cams" | tr -d ' ')"
if [ "$n" -ge $MIN_CAMERAS ]; then ok "bundled gphoto2 lists $n cameras without Homebrew"; else bad "bundled gphoto2 lists only $n cameras"; head -5 "$T/err"; fi
p="$(cameras "$APP" --list-ports | grep -c '^\(usb\|ptpip\|serial\|disk\|ip\):')"
grep -q 'USB PTP Class Camera' "$T/cams" && ok "the general PTP driver is among them ($p ports listed)" || bad "no USB PTP Class Camera"
if [ -d "$REF" ] && [ "$(cd "$REF" && pwd)" != "$APP" ]; then
  cameras "$REF" --list-cameras | grep '^	"' | sort >"$T/refcams"
  diff "$T/refcams" "$T/cams" >"$T/diff"
  result "$T/diff" "the same cameras as $REF ($(wc -l <"$T/refcams" | tr -d ' '))"
fi
echo "FAILED CHECKS: $fails"
exit $fails
