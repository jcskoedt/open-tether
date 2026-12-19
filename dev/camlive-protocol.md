# camlive: the general camera helper (all brands, via libgphoto2)

The Sony A7 II keeps its own fast helper, `a7live` (Sony PTP over libusb). Every other camera
(Canon, Nikon, Fuji, other Sony models, ...) uses `camlive`, built on libgphoto2 from Homebrew.
Both run as a child process of the app and talk the same way, so the app treats them alike.

## Start
- Env `A7TETHER_INCOMING=<folder>`: where finished pictures go.
- The app has already killed `ptpcamerad`, so the USB device is free.
- No camera: print `Error: No camera found` on stderr and exit with code 2 within a few seconds.
- A Sony that shows up only as a plain PTP/MTP camera ("USB PTP Class Camera"; the summary names Sony) is in the
  wrong USB mode: `Error: No camera found. The Sony camera's USB setting is not PC Remote.`, exit 2. The app then shows
  its hint "USB-forbindelse: Fjernbetjent pc".

## Memory card (capturetarget)
Canon, Nikon and others keep a picture only in the camera's RAM unless told otherwise. Right after connecting, if the
camera has a `capturetarget` widget, camlive sets it to the memory card choice (the choice with "card" in it, else
the second of two), so every picture also stays on the card. If that fails: `Error: Could not make the camera keep its
pictures on the memory card (...)`.
If a `SHOOT` then fails because there is no card (libgphoto2 names a card or storage, or the camera reports no
storage with room), camlive switches `capturetarget` to the RAM choice, tries the shot once more and, when it worked,
says `PRESSED` and then `Error: No memory card, the picture only lands on the Mac`. It stays on RAM after that.

## stdout
Live view as MJPEG: complete JPEG frames one after another, nothing else.
If the camera cannot give live view, stdout stays silent; the helper keeps running for shots and settings.

## stdin (one command per line)
- `SHOOT`: take a picture (autofocus as the camera is set up).
- `SET <key> <value>`: `<value>` is the rest of the line, exactly one of the choices the helper reported
  for that key (may contain spaces, e.g. `SET capturemode Single Shot`, `SET shutterspeed 1/125`).

## stderr (one line each, UTF-8)
| Line | Meaning |
|---|---|
| `CAMERA <model>` | first line once connected, model as libgphoto2 names it (`Canon EOS R6`) |
| `SETTING <json>` | one setting: `{"key":"iso","current":"800","choices":["Auto","100",...],"readonly":false}`. Sent for every key found at start, and again whenever the current value changes (also from the camera's own wheels). |
| `LIVEVIEW ok <fps>` | first frames arrived; fps measured over the first 2 s, one decimal |
| `LIVEVIEW none <reason>` | camera gives no live view (reason in plain English) |
| `PRESSED` | the shutter went |
| `NOFOCUS` | the camera could not focus, no picture will come (the app ends the shot at once) |
| `SAVED <file>` | complete file in the incoming folder |
| `BATCH <n>` | n files ready, nothing more waiting |
| `SETDONE <key>` | a SET is finished (accepted or not); the `SETTING` line with the real value comes first |
| `DISKFULL` | no room; the picture stays in the camera and is fetched when there is room |
| `FAILED <file>` | a picture could not be fetched or written, after retries (see Files) |
| `Error: ...` | anything else that went wrong. During a shot the app takes it as the end of that shot. |

## Keys (the same for all brands; the helper maps the brand's own widget names)
| key | libgphoto2 widget names to try, in order | notes |
|---|---|---|
| `iso` | iso, isospeed | |
| `shutterspeed` | shutterspeed, shutterspeed2 | |
| `f-number` | f-number, aperture | |
| `exposurecompensation` | exposurecompensation, exposurecompensation2 | |
| `whitebalance` | whitebalance | |
| `capturemode` | capturemode, drivemode, stillcapturemode | single / continuous |
| `expprogram` | expprogram, autoexposuremode, autoexposuremodedial, exposureprogram | readonly; current normalised to `M`, `A`, `S`, `P` or `Auto` when recognisable (Canon `Manual`/`AV`/`TV`/`P`, Nikon `M`/`A`/`S`/`P`), else the raw text |
| `batterylevel` | batterylevel | readonly, e.g. `57%` |
| `imageformat` | imageformat, imagequality | readonly |

Values are the camera's own texts, passed through unchanged. Keys the camera does not have are not sent.

## Files
- Write `<name>.part` in the incoming folder, then rename to the final name. On a name clash add `_1`, `_2`, ...
- Never delete a picture from the camera's memory card.
- Check free space before each download (size + 100 MB); if short: `DISKFULL`, keep it in the camera, retry about every 10 s.
  Only a full disk is DISKFULL: a missing or unwritable incoming folder is an ordinary failure (retried, then `FAILED`).
- A download that fails is tried again after 1, 2, 4, 8, 8 ... s, for about 30 s from the first failure; then
  `Error: Could not fetch ...` and `FAILED <file>`. A file whose size differs from the size the camera announced
  (`gp_camera_file_get_info`, when known) counts as failed.
- A file is never fetched twice: camlive remembers the last 256 files it fetched or gave up on, so a late or repeated
  `FILE_ADDED` for the same folder and name is ignored.
- Pictures taken with the camera's own button (GP_EVENT_FILE_ADDED) are fetched too. When `imageformat` contains `+`
  (RAW+JPEG), camlive waits up to 3 s for the pair before `BATCH`, as after `SHOOT`, so the pair becomes one shot.
- Live view that stops after it has worked is asked again twice a second after 10 failures in a row (not 45 times).

## Quit
SIGINT: finish what is on its way and quit. SIGTERM: the same, and wait a little for a picture just being taken.
Files queued or waiting for another try are still fetched: camlive waits for them at most 20 s (30 s with SIGTERM).
Anything still not fetched then gets a `FAILED <file>` line (with a memory card the picture stays on the card).
The app waits 25 s without movement in the inbox (35 s when quitting), and while a shot is going on at least the
shutter time + 30 s, before it gives up with SIGKILL.
Always `gp_camera_exit` so the camera is released (turn off the viewfinder/live view first where the camera has that widget).
