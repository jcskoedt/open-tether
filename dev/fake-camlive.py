#!/usr/bin/python3
# Fake camlive for testing without a camera: a Canon EOS as the general helper sees it (dev/camlive-protocol.md).
# MJPEG on stdout, CAMERA/SETTING/LIVEVIEW/PRESSED/SAVED/BATCH/SETDONE on stderr, "SHOOT" and "SET <key> <value>" on stdin.
# FAKE_NO_CAMERA=1: no camera. FAKE_NO_LIVEVIEW=1: a camera without live view. FAKE_MODEL, FAKE_PROGRAM: other camera, mode dial.
# Touch dev/fake-state/nofocus: the next SHOOT finds no focus (no picture). dev/fake-state/nocard: the next SHOOT has no
# memory card (camlive switches to the camera's RAM, says so in an Error line, and the picture still comes).
import json, os, select, shutil, signal, sys, time
D = os.path.dirname(os.path.abspath(__file__)); STATE = D + "/fake-state"
inbox = os.environ.get("A7TETHER_INCOMING", "")
stop = False
def quit(*_):
    global stop
    stop = True
signal.signal(signal.SIGINT, quit); signal.signal(signal.SIGTERM, quit)
def say(t): sys.stderr.write(t + "\n"); sys.stderr.flush()
if os.environ.get("FAKE_NO_CAMERA"): say("Error: No camera found"); sys.exit(2)
# Canon's own texts, as libgphoto2 gives them. The aperture widget is "aperture"; camlive calls it f-number.
S = {
    "iso": ("400", ["Auto", "100", "200", "400", "800", "1600", "3200", "6400", "12800"], False),
    "shutterspeed": ("1/125", ["30", "15", "8", "4", "2", "1", "0.5", "1/4", "1/8", "1/15", "1/30", "1/60", "1/125", "1/250",
                               "1/500", "1/1000", "1/2000", "1/4000"], False),
    "f-number": ("f/5.6", ["f/4", "f/4.5", "f/5", "f/5.6", "f/6.3", "f/7.1", "f/8", "f/9", "f/10", "f/11", "f/13", "f/14", "f/16",
                           "f/18", "f/20", "f/22"], False),
    "exposurecompensation": ("0", ["-3", "-2", "-1.6", "-1", "-0.6", "-0.3", "0", "0.3", "0.6", "1", "1.6", "2", "3"], False),
    "whitebalance": ("Auto", ["Auto", "AWB White", "Daylight", "Shadow", "Cloudy", "Tungsten", "Fluorescent", "Flash", "Manual"], False),
    "capturemode": ("Single", ["Single", "Continuous high speed", "Continuous low speed", "Timer 10 sec", "Timer 2 sec",
                               "Silent single shooting"], False),
    "expprogram": (os.environ.get("FAKE_PROGRAM", "M"), [], True),
    "batterylevel": ("75%", [], True),
    "imageformat": ("RAW + Large Fine JPEG", [], True),
}
cur = {k: v[0] for k, v in S.items()}
def setting(k): say("SETTING " + json.dumps({"key": k, "current": cur[k], "choices": S[k][1], "readonly": S[k][2]}))
time.sleep(.3)
say("CAMERA " + os.environ.get("FAKE_MODEL", "Canon EOS 5D Mark IV"))
for k in S: setting(k)
live = not os.environ.get("FAKE_NO_LIVEVIEW")
if not live: say("LIVEVIEW none This camera has no live view over USB")
frames = [open(f"{D}/frames/{i}.jpg", "rb").read() for i in (1, 2)]
t0 = time.time(); shown = 0; told = not live
n = 0; ready = []; saved = 0; line = b""
def save(name):
    # As camlive does: .part first, then the final name.
    global saved
    for e in ("CR2", "JPG"):
        final = f"{inbox}/{name}.{e}"
        shutil.copy(f"{D}/frames/1.jpg", final + ".part"); os.rename(final + ".part", final)
        say("SAVED " + final); saved += 1
while True:
    now = time.time()
    if stop and not ready: break
    if live:
        try: sys.stdout.buffer.write(frames[shown % 2]); sys.stdout.buffer.flush()
        except BrokenPipeError: os._exit(0)
        shown += 1
        if not told and now - t0 >= 2: say("LIVEVIEW ok %.1f" % (shown / (now - t0))); told = True
    if select.select([sys.stdin], [], [], 0.04)[0]:
        got = os.read(0, 4096)
        if not got: stop = True  # the app is gone
        line += got
    while b"\n" in line:
        cmd, line = line.split(b"\n", 1)
        cmd = cmd.decode().rstrip("\r")
        if cmd.startswith("SET "):
            key, _, value = cmd[4:].partition(" ")
            time.sleep(.3)
            if key in S and not S[key][2] and value in S[key][1]: cur[key] = value
            else: say(f"Error: '{value}' is not a valid value for '{key}'")
            if key in S: setting(key)
            say("SETDONE " + key)
        elif cmd == "SHOOT":
            if os.path.exists(STATE + "/nofocus"):
                os.remove(STATE + "/nofocus"); say("NOFOCUS"); continue
            say("PRESSED")
            if os.path.exists(STATE + "/nocard"):
                os.remove(STATE + "/nocard"); say("Error: No memory card, the picture only lands on the Mac")
            for k in range(3 if cur["capturemode"].startswith("Continuous") else 1):
                n += 1; ready.append((now + .8 + k * .3, f"IMG_{n:04d}"))
    for job in [j for j in ready if j[0] <= now]:
        ready.remove(job); save(job[1])
    if saved and not ready: say(f"BATCH {saved}"); saved = 0
