# Third-party software in Open Tether

The app carries its own copy of gphoto2, libgphoto2 and libusb, so the Mac it runs on needs no Homebrew.
`build-deps.sh` builds them from the original, unchanged source archives for macOS 13 and newer on Apple silicon, and `build.sh`
calls `bundle-libs.sh`, which copies them into the app. The licence texts are in `Open Tether.app/Contents/Resources/Licenses`,
and `BUNDLED.txt` in that folder lists the exact versions of a given build.

Open Tether's own code only runs the gphoto2 program as a separate process (`Contents/MacOS/gphoto2`) and links its
helper `camlive` dynamically against libgphoto2, and `a7live` dynamically against libusb. All libraries stay separate,
replaceable files in `Contents/Frameworks` (LGPL section 6).

| Component | Version | Licence | Where in the app | Source |
|---|---|---|---|---|
| gphoto2 (command-line program) | 2.5.32 | GPL-2.0-or-later | `Contents/MacOS/gphoto2` | https://github.com/gphoto/gphoto2 |
| libgphoto2, libgphoto2_port | 2.5.34 / 0.12.2 | LGPL-2.1-or-later | `Contents/Frameworks/libgphoto2*.dylib` | https://github.com/gphoto/libgphoto2 |
| libgphoto2 camera drivers (camlibs, 17) | 2.5.34 | LGPL-2.1-or-later | `Contents/Frameworks/camlibs` | https://github.com/gphoto/libgphoto2 |
| libgphoto2 port drivers (iolibs: disk, ptpip, serial, usb1) | 0.12.2 | LGPL-2.1-or-later | `Contents/Frameworks/iolibs` | https://github.com/gphoto/libgphoto2 |
| libusb | 1.0.30 | LGPL-2.1-or-later | `Contents/Frameworks/libusb-1.0.0.dylib` | https://github.com/libusb/libusb |
| libexif | 0.6.26 | LGPL-2.1-or-later | `Contents/Frameworks/libexif.12.dylib` | https://github.com/libexif/libexif |
| libltdl (from GNU libtool) | 2.6.2 | LGPL-2.1-or-later | `Contents/Frameworks/libltdl.7.dylib` | https://www.gnu.org/software/libtool/ |
| popt (used by the gphoto2 program only) | 1.19 | MIT (X11) | `Contents/Frameworks/libpopt.0.dylib` | https://github.com/rpm-software-management/popt |
| libjpeg-turbo (used by the drivers ptp2 and jl2005c) | 3.2.0 | IJG, BSD-3-Clause, Zlib | `Contents/Frameworks/libjpeg.8.dylib` | https://github.com/libjpeg-turbo/libjpeg-turbo |

Four libgphoto2 drivers are left out on purpose: ax203, st2205 and tp6801 (USB photo frames) and docupen
(a pen scanner). They are not cameras and would pull in about 9 MB of image libraries.

## How they were built

`build-deps.sh` holds the exact archives, SHA-256 checksums and options. All are shared libraries, built with Apple's clang,
`-O2 -arch arm64 -mmacosx-version-min=13.0`. Functions newer than macOS 13 are an error, both when compiling and when linking.
Debug notes are stripped. libcurl, libxml2 and libiconv are the ones in macOS.

| Component | Options | What that leaves out |
|---|---|---|
| libusb | `pipe2` off (new in macOS 27) | nothing: it uses `pipe` and `fcntl`, as on every older macOS |
| libexif, popt | `--disable-nls` | translated messages |
| libltdl | only the folder `libltdl` of libtool | libtool's own programs |
| libjpeg-turbo | compiled from the file list in its `CMakeLists.txt`, API version 8, no SIMD | speed only |
| libgphoto2 | `--disable-nls`, without libgd and libtiff, camlibs `standard` minus the four above | translated messages; the app always asks for English |
| gphoto2 | `--disable-nls --without-readline --without-jpeg --without-aalib --without-cdk` | line editing in `gphoto2 --shell`, which the app does not use. Pictures as text in a terminal need aalib, which was never included |

GNU gettext (libintl) and GNU readline, which were in the app up to version 0.9.1, are therefore no longer in it.
libjpeg-turbo stays: without it, the driver jl2005c (small USB cameras with a JL2005B/C/D chip) could not decode its pictures,
and Canon PowerShots with the CHDK firmware would send live view in a format the app does not read.

## Notes for publishing

- GPL and LGPL ask that whoever passes on the binaries also offers the matching source code. It is attached to the same
  GitHub release as the app: `Open-Tether-third-party-source.tar`. It must hold the original source archive of every component
  above, `build-deps.sh`, `build.sh`, `bundle-libs.sh` and checksums. Make a new one when a bundled version or a build script changes.
- The bundled gphoto2 program is passed on under GPL-2.0-or-later. That only concerns the gphoto2 program, not Open Tether's own code.
- A new version of a component: put the archive in the source folder, change its line in `build-deps.sh`, and update the table here.
