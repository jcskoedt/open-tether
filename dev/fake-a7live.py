#!/usr/bin/python3
# Fake a7live for testing without a camera: same lines on stderr, MJPEG on stdout, "SHOOT" on stdin.
# Touch dev/fake-state/press to "press the camera's own button". FAKE_NO_CAMERA=1: no camera.
# Reconnect tests, files in dev/fake-state: nocamera / nocamera-until (as the fake gphoto2: unplugged, the helper ends),
# crash (ends at once, not a connection problem), hang (stops sending but keeps running),
# die-on-shoot (the next SHOOT saves one whole JPG, then leaves a half .part file and the camera is gone for 3 s),
# slow-transfer (a picture from the camera's own button that takes 18 s to fetch: a .part grows, nothing is sent).
import os, select, shutil, signal, sys, time
D = os.path.dirname(os.path.abspath(__file__)); STATE = D + "/fake-state"; os.makedirs(STATE, exist_ok=True)
inbox = os.environ.get("A7TETHER_INCOMING", "")
stop = False
def quit(*_):
    global stop
    stop = True
signal.signal(signal.SIGINT, quit); signal.signal(signal.SIGTERM, quit)
def say(t): sys.stderr.write(t + "\n"); sys.stderr.flush()
def gone():
    if os.path.exists(STATE + "/nocamera"): return True
    try: return time.time() < float(open(STATE + "/nocamera-until").read())
    except (OSError, ValueError): return False
if os.environ.get("FAKE_NO_CAMERA") or gone(): say("Error: No camera found."); sys.exit(1)
if os.path.exists(STATE + "/crash"): say("Error: fake crash"); sys.exit(3)
frames = [open(f"{D}/frames/{i}.jpg", "rb").read() for i in (1, 2)]
n = 100; ready = []  # (time, what)
def picture(t):
    global n
    n += 1
    name = f"DSC{n:05d}"
    ready.append((t + .8, "preview", name)); ready.append((t + 1.6, "save", name))
def series():
    try: mode = open(STATE + "/capturemode").read().strip()
    except OSError: mode = "Single Shot"
    return 1 if mode == "Single Shot" else 3
# Settings live in the same files as the fake gphoto2 uses. The fake lens goes from f/2.8 to f/22.
DRIVE = {"Single Shot": 1, "Continuous Low Speed": 32786, "Burst": 2}
def val(k, d):
    try: return open(f"{STATE}/{k}").read().strip()
    except OSError: return d
def put(k, v): open(f"{STATE}/{k}", "w").write(v)
last = ""
def state():
    global last
    t = val("shutterspeed", "1/125")
    t = f"iso={val('iso', '400').replace('Auto ISO', '0')} shutter={t if '/' in t else t + '/1'} f={val('fnumber', 'f/4')[2:]} " \
        f"program=1 drive={DRIVE[val('capturemode', 'Single Shot')]} wb={4 if val('whitebalance', 'Automatic') == 'Daylight' else 2} battery=80"
    if t != last: last = t; say("STATE " + t)
def setting(name, v):
    if name == "iso": put("iso", "Auto ISO" if v == "0" else v)
    if name == "f": put("fnumber", "f/%g" % min(max(float(v), 2.8), 22))
    if name == "shutter": put("shutterspeed", "1/%d" % round(1 / float(v)) if float(v) < .35 else "%g" % float(v))
    if name == "drive": put("capturemode", {b: a for a, b in DRIVE.items()}[int(v)])
    if name == "wb": put("whitebalance", "Daylight" if v == "4" else "Automatic")
i = saved = 0
while True:
    now = time.time()
    if stop and not ready: break
    if gone(): say("Error: No camera found. The connection was lost."); sys.exit(1)
    if os.path.exists(STATE + "/crash"): say("Error: fake crash"); sys.exit(3)
    while os.path.exists(STATE + "/hang") and not stop: time.sleep(.1)
    try: sys.stdout.buffer.write(frames[i % 2]); sys.stdout.buffer.flush()
    except BrokenPipeError: os._exit(0)
    i += 1
    state()
    cmd = os.read(0, 200).decode() if select.select([sys.stdin], [], [], 0.05)[0] else ""
    for line in cmd.splitlines():
        if line.startswith("SET "): time.sleep(.4); setting(*line.split()[1:3]); state(); say("SETDONE " + line.split()[1])
    if "SHOOT" in cmd:
        say("PRESSED")
        if os.path.exists(STATE + "/die-on-shoot"):
            os.remove(STATE + "/die-on-shoot")
            open(STATE + "/nocamera-until", "w").write(str(int(time.time()) + 3))
            shutil.copy(f"{D}/frames/2.jpg", f"{inbox}/DSC{n + 1:05d}.JPG"); say(f"SAVED {inbox}/DSC{n + 1:05d}.JPG"); n += 1
            open(f"{inbox}/DSC{n + 1:05d}.ARW.part", "wb").write(frames[0][:len(frames[0]) // 2])
            say("Error: No camera found. The connection was lost."); sys.exit(1)
        for k in range(series()): picture(now + k * .3)
    if os.path.exists(STATE + "/press"): os.remove(STATE + "/press"); picture(now)
    if os.path.exists(STATE + "/slow-transfer"):
        os.remove(STATE + "/slow-transfer"); n += 1; name = f"DSC{n:05d}"; part = f"{inbox}/{name}.ARW.part"; data = frames[0]
        with open(part, "wb") as f:
            for k in range(18):
                if stop: break
                f.write(data[k * len(data) // 18:(k + 1) * len(data) // 18]); f.flush(); time.sleep(1)
        if not stop:
            os.rename(part, f"{inbox}/{name}.ARW"); shutil.copy(f"{D}/frames/1.jpg", f"{inbox}/{name}.JPG")
            say(f"SAVED {inbox}/{name}.ARW"); say(f"SAVED {inbox}/{name}.JPG"); say("BATCH 2")
    for job in [j for j in ready if j[0] <= now]:
        ready.remove(job)
        _, what, name = job
        if what == "preview":
            p = f"{inbox}/.preview-{name}.ARW.jpg"; shutil.copy(f"{D}/frames/1.jpg", p); say("PREVIEW " + p)
        else:
            for e in ("ARW", "JPG"): shutil.copy(f"{D}/frames/1.jpg", f"{inbox}/{name}.{e}"); say(f"SAVED {inbox}/{name}.{e}")
            saved += 2
    if saved and not ready: say(f"BATCH {saved}"); saved = 0
