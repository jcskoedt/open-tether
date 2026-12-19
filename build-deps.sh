#!/bin/bash
# Builds gphoto2, libgphoto2 and the libraries they need from source into deps/, for macOS 13 and newer on Apple silicon.
# build.sh puts them in the app. Needs only the Xcode Command Line Tools: no Homebrew, no cmake, no pkg-config.
# Usage: build-deps.sh <folder with the source archives>      (or OPENTETHER_SRC=<folder>)
# The archives are in Open-Tether-third-party-source.tar under Releases. Steps already done are skipped;
# remove deps/ to start over. At most 6 cores are used (OPENTETHER_JOBS).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-${OPENTETHER_SRC:-}}"
MIN=13.0
JOBS="${OPENTETHER_JOBS:-6}"
D="$here/deps"
W="$D/build"
# What configure is told. The folder is empty, sealed by macOS and never used: the app says itself where its drivers are.
# It keeps the build Mac's own folders out of the binaries.
PREFIX=/var/empty/opentether

# name | archive | SHA-256 | recipe number: raise it when a build_ function below changes.
COMPONENTS="
libusb|libusb-1.0.30.tar.bz2|fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf|1
libexif|libexif-0.6.26.tar.bz2|0830ed253fceeb60444fb309598bc8a9491d3007dc054aad3a50a347c5597c57|1
libtool|libtool-2.6.2.tar.xz|2ef1067c16c97db930fd740cc9bc3d3ba9a583804ae5ac42cc3e8719e49e191e|1
popt|popt-1.19.tar.gz|c25a4838fc8e4c1c8aacb8bd620edb3084a3d63bf8987fdad3ca2758c63240f9|1
jpeg-turbo|libjpeg-turbo-3.2.0.tar.gz|6f30092cef9fb839779646608f4ee14ae3cbac989c47fa05e841b0841f09878e|1
libgphoto2|libgphoto2-2.5.34.tar.bz2|5df9e774eb4ab6087a193afff84dcafe9f666e3443fe29e73e6779f659ff7f28|1
gphoto2|gphoto2-2.5.32.tar.bz2|4e379a0f12f72b49ee5ee2283ffd806b5d12d099939d75197a3f4bbc7f27a1a1|1
"
field() { echo "$COMPONENTS" | awk -F'|' -v n="$1" -v f="$2" '$1 == n { print $f }'; }
version() { local a; a="$(field "$1" 2)"; a="${a%.tar.*}"; echo "${a##*-}"; }

[ "$(uname -m)" = arm64 ] || { echo "ERROR: build-deps.sh needs a Mac with Apple silicon." >&2; exit 1; }
# Nothing from Homebrew or the user's shell may leak in: only Apple's tools and SDK.
SDK="$(xcrun --sdk macosx --show-sdk-path)"
CLANG="$(xcrun --sdk macosx -f clang)"
unset CPATH C_INCLUDE_PATH LIBRARY_PATH CPPFLAGS LIBS PKG_CONFIG_PATH PKG_CONFIG_LIBDIR CONFIG_SITE CAMLIBS IOLIBS
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C TZ=UTC
export MACOSX_DEPLOYMENT_TARGET="$MIN" SDKROOT="$SDK"
# A function newer than macOS $MIN is an error, when compiled (first flag) and when linked (no_weak_imports).
export CC="$CLANG" OBJC="$CLANG" PKG_CONFIG="$W/pkg-config"
export CFLAGS="-O2 -arch arm64 -mmacosx-version-min=$MIN -isysroot $SDK -Werror=unguarded-availability-new -Werror=unguarded-availability -Wno-deprecated-declarations"
export OBJCFLAGS="$CFLAGS"
# configure only asks whether the SDK has a function. These came after macOS 13, so the answer must be no.
export ac_cv_func_pipe2=no
export LDFLAGS="-arch arm64 -mmacosx-version-min=$MIN -isysroot $SDK -L$D/lib -Wl,-headerpad_max_install_names -Wl,-no_weak_imports"

# done = the stamp says the same archive, recipe, tools and (for the two last ones) the same libraries underneath.
stamp() { # name [names it is built on]
  local n="$1"; shift
  { field "$n" 3; field "$n" 4; echo "$MIN $SDK"; "$CLANG" --version | head -1; for d in "$@"; do cat "$D/stamps/$d"; done; } \
    | shasum -a 256 | cut -d' ' -f1
}
todo() { [ "$(cat "$D/stamps/$1" 2>/dev/null)" != "$(stamp "$@")" ]; }

unpack() { # name -> $W/<name>/src, empty except for the archive's contents
  local a; a="$SRC/$(field "$1" 2)"
  [ -f "$a" ] || { echo "ERROR: $a is missing." >&2; return 1; }
  echo "$(field "$1" 3)  $a" | shasum -a 256 -c - >/dev/null 2>&1 || { echo "ERROR: wrong checksum: $a" >&2; return 1; }
  rm -rf "${W:?}/$1"; mkdir -p "$W/$1/src"
  tar -xf "$a" -C "$W/$1/src" --strip-components 1
}

conf() { ./configure --prefix="$PREFIX" --disable-silent-rules --disable-dependency-tracking "$@"; }

# Installed under the made-up prefix in a folder of its own, then moved to deps/ with the real path as library name,
# so the next library can link to it (bundle-libs.sh changes it again in the app).
collect() { # name
  local root="$W/$1/root$PREFIX" f dep
  mkdir -p "$D/lib" "$D/include" "$D/bin"
  find "$root" -name '*.la' -delete
  if [ -d "$root/include" ]; then cp -R "$root/include/." "$D/include/"; fi
  if [ -d "$root/lib" ]; then cp -R "$root/lib/." "$D/lib/"; fi
  if [ -f "$root/bin/gphoto2" ]; then cp "$root/bin/gphoto2" "$D/bin/"; fi
  (cd "$root" && find lib bin -type f \( -name '*.dylib' -o -name '*.so' -o -name gphoto2 \) 2>/dev/null || true) | while read -r f; do
    case "$f" in *.dylib) install_name_tool -id "$D/lib/$(basename "$(otool -D "$root/$f" | sed -n 2p)")" "$D/$f" ;; esac
    for dep in $(otool -L "$D/$f" | tail -n +2 | awk '{print $1}' | grep "^$PREFIX/" || true); do
      install_name_tool -change "$dep" "$D/lib/$(basename "$dep")" "$D/$f"
    done
    strip -S "$D/$f"  # debug notes name every file in the build folder
    codesign --force -s - "$D/$f"
  done
}

licence() { mkdir -p "$D/licenses"; cp "$2" "$D/licenses/$1-$(basename "$2")"; }

build_libusb() {
  conf --disable-static
  make -j"$1"
  make install DESTDIR="$W/libusb/root"
  licence libusb COPYING
}
build_libexif() {
  conf --disable-static --disable-nls --disable-docs
  make -j"$1"
  make install DESTDIR="$W/libexif/root"
  licence libexif COPYING
}
build_libtool() { # only libltdl, which libgphoto2 loads its drivers with
  licence libtool COPYING; cp libltdl/COPYING.LIB "$D/licenses/libtool-libltdl-COPYING.LIB"
  cd libltdl
  conf --disable-static --enable-ltdl-install
  make -j"$1"
  make install DESTDIR="$W/libtool/root"
}
build_popt() {
  conf --disable-static --disable-nls
  make -j"$1"
  make install DESTDIR="$W/popt/root"
  licence popt COPYING
}
# The project's own build needs cmake, so this does what its CMakeLists.txt does, with the same list of files, the same API
# version as Homebrew's (8) and without the assembler-like SIMD parts: they only make it faster.
build_jpeg_turbo() {
  local v root="$W/jpeg-turbo/root$PREFIX"; v="$(version jpeg-turbo)"
  mkdir -p gen obj "$root/lib" "$root/include"
  fill() {
    sed -e 's/@JPEG_LIB_VERSION@/80/' -e "s/@VERSION@/$v/" -e 's/@LIBJPEG_TURBO_VERSION_NUMBER@/3002000/' \
      -e 's/#cmakedefine \([CD]_ARITH_CODING_SUPPORTED\) 1/#define \1 1/' -e 's/#cmakedefine HAVE_BUILTIN_CTZL/#define HAVE_BUILTIN_CTZL/' \
      -e 's|^#cmakedefine \([A-Z_]*\).*|/* #undef \1 */|' -e 's/@BUILD@/opentether/' -e 's/@SIZE_T@/8/' -e 's/@THREAD_LOCAL@/__thread/' \
      -e 's/@HIDDEN@/__attribute__((visibility("hidden")))/' -e 's/@INLINE@/__inline__ __attribute__((always_inline))/' \
      -e 's/@CMAKE_PROJECT_NAME@/libjpeg-turbo/' -e 's/@SIMD_ARCHITECTURE@/NONE/' -e 's/@COPYRIGHT_YEAR@/1991-2026/' "src/$1.in" >"gen/$1"
    if grep -n '@[A-Z_]*@\|cmakedefine' "gen/$1"; then echo "ERROR: $1 has unknown fields" >&2; return 1; fi
  }
  fill jconfig.h; fill jconfigint.h; fill jversion.h
  local files; files="$(sed -n '/^set(JPEG_SOURCES src/,/)$/p' CMakeLists.txt | grep -o 'src/[A-Za-z0-9_/-]*\.c') src/jaricom.c src/jcarith.c src/jdarith.c"
  # shellcheck disable=SC2086
  printf '%s\n' $files | xargs -P "$1" -I{} sh -c "\"\$1\" $CFLAGS -fPIC -Igen -Isrc -c \"\$2\" -o \"obj/\$(basename \"\$2\" .c).o\"" _ "$CC" {}
  # shellcheck disable=SC2086
  "$CC" $LDFLAGS -dynamiclib -install_name "$PREFIX/lib/libjpeg.8.dylib" -compatibility_version 8.0.0 -current_version 8.3.2 \
    obj/*.o -o "$root/lib/libjpeg.8.dylib"
  ln -sf libjpeg.8.dylib "$root/lib/libjpeg.dylib"
  cp gen/jconfig.h src/jpeglib.h src/jmorecfg.h src/jerror.h "$root/include/"
  licence jpeg-turbo LICENSE.md
}
# Without the drivers for photo frames (ax203, st2205, tp6801) and a pen scanner (docupen): no cameras, and they need libgd.
# libcurl and libxml2 are macOS' own.
build_libgphoto2() {
  export LTDLINCL="-I$D/include" LIBLTDL="-L$D/lib -lltdl"
  export LIBUSB1_CFLAGS="-I$D/include/libusb-1.0" LIBUSB1_LIBS="-L$D/lib -lusb-1.0"
  export LIBEXIF_CFLAGS="-I$D/include" LIBEXIF_LIBS="-L$D/lib -lexif"
  export LIBJPEG_CFLAGS="-I$D/include" LIBJPEG_LIBS="-L$D/lib -ljpeg"
  export LIBXML2_CFLAGS="-I$SDK/usr/include/libxml2" LIBXML2_LIBS=-lxml2 LIBCURL_CFLAGS="-I$SDK/usr/include" LIBCURL_LIBS=-lcurl
  conf --disable-static --disable-nls --with-jpeg=yes --with-gdlib=no --with-libtiff-4=no --with-libusb=no \
    --with-camlibs=standard,-ax203,-st2205,-tp6801,-docupen
  make -j"$1"
  make install DESTDIR="$W/libgphoto2/root"
  licence libgphoto2 COPYING
}
# Without readline (only for gphoto2 --shell) and libjpeg (only for pictures as text in a terminal, which needs aalib too).
build_gphoto2() {
  export LIBGPHOTO2_CFLAGS="-I$D/include -I$D/include/gphoto2" LIBGPHOTO2_LIBS="-L$D/lib -lgphoto2 -lgphoto2_port"
  export LIBEXIF_CFLAGS="-I$D/include" LIBEXIF_LIBS="-L$D/lib -lexif" POPT_CFLAGS="-I$D/include" POPT_LIBS="-L$D/lib -lpopt"
  conf --disable-nls --without-readline --without-jpeg --without-aalib --without-cdk
  make -j"$1"
  make install DESTDIR="$W/gphoto2/root"
  licence gphoto2 COPYING
}

build() { # cores name [names it is built on]
  local cores="$1"; shift
  local n="$1" start=$SECONDS
  if ! todo "$@"; then echo "$n $(version "$n"): already built"; return 0; fi
  rm -f "$D/stamps/$n"
  unpack "$n" || return 1
  # Not "if (...)": that would switch set -e off inside.
  set +e
  (set -e; cd "$W/$n/src"; "build_${n//-/_}" "$cores"; collect "$n") >"$W/$n/log.txt" 2>&1
  local r=$?
  set -e
  if [ $r != 0 ]; then echo "ERROR: $n could not be built. See $W/$n/log.txt:" >&2; tail -15 "$W/$n/log.txt" >&2; return 1; fi
  stamp "$@" >"$D/stamps/$n"
  echo "$n $(version "$n"): built in $((SECONDS - start)) s"
}

LEAVES="libusb libexif libtool popt jpeg-turbo"
missing=0
for n in $LEAVES; do if todo "$n"; then missing=1; fi; done
if [ $missing = 1 ] || todo libgphoto2 $LEAVES || todo gphoto2 libgphoto2; then
  if [ -z "$SRC" ] || [ ! -d "$SRC" ]; then
    echo "ERROR: give the folder with the source archives: ./build-deps.sh <folder>" >&2
    echo "They are in Open-Tether-third-party-source.tar: https://github.com/jcskoedt/open-tether/releases" >&2; exit 1
  fi
  SRC="$(cd "$SRC" && pwd)"
fi
mkdir -p "$D/stamps" "$W"
# configure insists on a pkg-config. This one knows no libraries, so only those named in this script are used.
printf '#!/bin/sh\ncase "$1" in --atleast-pkgconfig-version*) exit 0 ;; esac\nexit 1\n' >"$PKG_CONFIG"
chmod +x "$PKG_CONFIG"
# The five small ones do not need each other: side by side, one core each.
pids=()
for n in $LEAVES; do build 1 "$n" & pids+=($!); done
bad=0
for p in "${pids[@]}"; do wait "$p" || bad=1; done
[ $bad = 0 ] || exit 1
# shellcheck disable=SC2086
build "$JOBS" libgphoto2 $LEAVES
build "$JOBS" gphoto2 libgphoto2

# Nothing may come from Homebrew or be newer than macOS $MIN. dev/check-app.sh checks the finished app more closely.
for f in "$D/bin/gphoto2" "$D"/lib/*.dylib "$D"/lib/libgphoto2/*/*.so "$D"/lib/libgphoto2_port/*/*.so; do
  if otool -L "$f" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/var/empty'; then echo "ERROR: $f uses a library from outside deps/" >&2; exit 1; fi
  os="$(otool -l "$f" | awk '/minos/ { print $2; exit }')"
  [ "$os" = "$MIN" ] || { echo "ERROR: $f is built for macOS $os, not $MIN" >&2; exit 1; }
done
for n in $LEAVES libgphoto2 gphoto2; do echo "$n $(version "$n")"; done >"$D/versions.txt"
echo "Ready: $D"
