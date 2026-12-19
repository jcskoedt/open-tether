# Third-party software in Open Tether

The app carries its own copy of gphoto2, libgphoto2 and libusb, so the Mac it runs on needs no Homebrew.
`build.sh` calls `bundle-libs.sh`, which copies them from the build Mac's Homebrew into the app, together with every
library they load. The licence texts are in `Open Tether.app/Contents/Resources/Licenses`, and `BUNDLED.txt` in that
folder lists the exact versions of a given build. The versions below are those of the build made 2026-12-18.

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
| libintl (from GNU gettext) | 1.0 | LGPL-2.1-or-later | `Contents/Frameworks/libintl.8.dylib` | https://www.gnu.org/software/gettext/ |
| GNU readline (used by the gphoto2 program only) | 8.3.3 | GPL-3.0-or-later | `Contents/Frameworks/libreadline.8.dylib` | https://tiswww.case.edu/php/chet/readline/rltop.html |
| popt (used by the gphoto2 program only) | 1.19 | MIT (X11) | `Contents/Frameworks/libpopt.0.dylib` | https://github.com/rpm-software-management/popt |
| libjpeg-turbo | 3.2.0 | IJG, BSD-3-Clause, Zlib | `Contents/Frameworks/libjpeg.8.dylib` | https://github.com/libjpeg-turbo/libjpeg-turbo |

Four libgphoto2 drivers are left out on purpose: ax203, st2205 and tp6801 (USB photo frames) and docupen
(a pen scanner). They are not cameras and would pull in about 9 MB of image libraries.

## Notes for publishing

- GPL and LGPL ask that whoever passes on the binaries also offers the matching source code. The links above point to
  the upstream projects; Homebrew's build recipes are at https://github.com/Homebrew/homebrew-core. To be safe, attach
  the source archives of the GPL/LGPL components (gphoto2, libgphoto2, libusb, libexif, libtool, gettext, readline)
  in the same GitHub release as the app, or add a written offer.
- gphoto2 is GPL-2.0-or-later and readline is GPL-3.0-or-later, so the bundled gphoto2 program as a whole is
  passed on under GPL-3.0. That is allowed; it only concerns the gphoto2 program, not Open Tether's own code.
- When `build.sh` runs on a Mac with other Homebrew versions, check `Contents/Resources/Licenses/BUNDLED.txt` and
  update this table.
