// a7live: live view, shutter and picture transfer for a Sony A7 II, directly over USB (PTP).
// One connection stays open the whole time, so a picture does not interrupt the live view process,
// and the preview inside a RAW file is handed over before the rest of the file has arrived.
//
// stdout: live view as MJPEG.   stdin: "SHOOT" takes a picture.
// stdin also: "SET iso 800" (0 = auto), "SET shutter 0.008" (seconds), "SET f 5.6", "SET drive <code>" and
// "SET wb <code>" (the camera's own codes). They change a setting while live view goes on.
// SIGINT: finish what is on its way and quit. SIGTERM: the same, and wait a little for a picture just being taken.
// A7TETHER_INCOMING=<folder>: where pictures go (also those taken with the camera's own button).
// stderr, one line each:
//   PRESSED            shutter released        NOFOCUS          the camera could not focus
//   PREVIEW <file>     small JPEG of a RAW file that is still being transferred
//   SAVED <file>       complete file           BATCH <n>        n files ready, nothing more waiting
//   STATE iso=.. shutter=n/d f=.. program=.. drive=.. wb=.. battery=..   at the start and when something changes
//   SETDONE <name>     the change is made, or as close as the camera can get
//   DISKFULL           no room; the picture stays in the camera until there is
//   FAILED <file>      a picture could not be fetched or written
//   Error: ...
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>
#include <libusb-1.0/libusb.h>

enum {
    OP_OPEN = 0x1002, OP_CLOSE = 0x1003, OP_OBJECT_INFO = 0x1008, OP_OBJECT = 0x1009,
    OP_SONY_CONNECT = 0x9201, OP_SONY_EXT_INFO = 0x9202, OP_SONY_SET = 0x9205, OP_SONY_CONTROL = 0x9207, OP_SONY_ALL_PROPS = 0x9209,
    PROP_WB = 0x5005, PROP_F = 0x5007, PROP_PROGRAM = 0x500e, PROP_BATTERY = 0xd218, PROP_ISO = 0xd21e,
    PROP_DRIVE = 0x5013, PROP_FOCUS = 0xd213, PROP_SHUTTER = 0xd20d, PROP_WAITING = 0xd215, PROP_HALF = 0xd2c1, PROP_FULL = 0xd2c2,
    RC_OK = 0x2001,
};
#define OBJ_PICTURE 0xffffc001u
#define OBJ_LIVE 0xffffc002u
#define CHUNK (256 * 1024)

static volatile sig_atomic_t stop = 0;
static volatile sig_atomic_t patient = 0;
static void on_signal(int s) { stop = 1; if (s == SIGTERM) patient = 1; }

static libusb_context *usb;
static libusb_device_handle *dev;
static uint8_t ep_in, ep_out, ep_int;
static uint32_t tid = 0;
static int usb_gone = 0;
static uint8_t chunk[CHUNK];

static uint16_t r16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t r32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static void w16(uint8_t *p, uint16_t v) { p[0] = v & 255; p[1] = v >> 8; }
static void w32(uint8_t *p, uint32_t v) { w16(p, v & 65535); w16(p + 2, v >> 16); }
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}
static double t_start;
static void say(const char *fmt, const char *arg) {
    if (getenv("A7LIVE_TIMING")) fprintf(stderr, "%.2f ", now() - t_start);
    fprintf(stderr, fmt, arg);
    fputc('\n', stderr);
}

// Growing buffer for a data phase. `on_data` (optional) sees the data while it arrives.
typedef struct { uint8_t *d; size_t n, cap; } Buf;
typedef int (*OnData)(void *ctx, const uint8_t *all, size_t have, size_t total);
static int grow(Buf *b, size_t need) {
    if (need <= b->cap) return 0;
    size_t cap = b->cap ? b->cap : 65536;
    while (cap < need) cap *= 2;
    uint8_t *p = realloc(b->d, cap);
    if (!p) return -1;
    b->d = p;
    b->cap = cap;
    return 0;
}

static int bulk(uint8_t ep, uint8_t *d, int n, int *got, unsigned ms) {
    int r = libusb_bulk_transfer(dev, ep, d, n, got, ms);
    if (r == LIBUSB_ERROR_PIPE) libusb_clear_halt(dev, ep);
    // After any error, also a timeout, answers and questions no longer match: start over with a new connection.
    if (r < 0) usb_gone = 1;
    return r;
}

// Reads `want` bytes (a multiple of the USB packet size) with several requests queued at once,
// which is far faster than asking for one piece at a time.
#define QUEUED 8
#define PIECE (512 * 1024)
typedef struct { struct libusb_transfer *t; int done; } Slot;
static void LIBUSB_CALL slot_done(struct libusb_transfer *t) { ((Slot *)t->user_data)->done = 1; }

static int read_queued(Buf *in, size_t have, size_t want, size_t total, OnData on_data, void *ctx) {
    Slot q[QUEUED] = {{0}};
    size_t asked = 0, got = 0;
    int ok = 1, head = 0, active = 0;
    if (grow(in, have + want) < 0) return -1;
    for (int i = 0; i < QUEUED; i++) q[i].t = libusb_alloc_transfer(0);
    while (got < want) {
        while (ok && active < QUEUED && asked < want) {
            Slot *s = &q[(head + active) % QUEUED];
            size_t n = want - asked < PIECE ? want - asked : PIECE;
            s->done = 0;
            libusb_fill_bulk_transfer(s->t, dev, ep_in, in->d + have + asked, (int)n, slot_done, s, 8000);
            if (libusb_submit_transfer(s->t) < 0) { ok = 0; break; }
            asked += n;
            active++;
        }
        if (!active) break;
        Slot *s = &q[head];
        while (!s->done) {
            struct timeval tv = {1, 0};
            libusb_handle_events_timeout_completed(usb, &tv, &s->done);
        }
        head = (head + 1) % QUEUED;
        active--;
        if (s->t->status != LIBUSB_TRANSFER_COMPLETED || s->t->actual_length != s->t->length) {
            if (ok) for (int i = 0; i < active; i++) libusb_cancel_transfer(q[(head + i) % QUEUED].t);
            ok = 0;
            continue;
        }
        if (!ok) continue;
        got += (size_t)s->t->length;
        in->n = have + got;
        if (on_data) on_data(ctx, in->d, in->n, total);
    }
    for (int i = 0; i < QUEUED; i++) libusb_free_transfer(q[i].t);
    if (!ok) usb_gone = 1;  // the stream is out of step; the app starts a fresh connection
    return ok ? 0 : -1;
}

// One PTP transaction. `out`: data to send (or NULL). `in`: receives data (or NULL).
// Returns the PTP response code, or -1 on a USB error.
static int ptp(uint16_t op, const uint32_t *par, int np, const uint8_t *out, uint32_t nout, Buf *in,
               OnData on_data, void *ctx) {
    uint8_t c[64];
    int got = 0;
    uint32_t id = op == OP_OPEN ? 0 : ++tid;
    w32(c, 12 + 4 * np); w16(c + 4, 1); w16(c + 6, op); w32(c + 8, id);
    for (int i = 0; i < np; i++) w32(c + 12 + 4 * i, par[i]);
    if (bulk(ep_out, c, 12 + 4 * np, &got, 3000) < 0) return -1;
    if (out) {
        w32(c, 12 + nout); w16(c + 4, 2); w16(c + 6, op); w32(c + 8, id);
        memcpy(c + 12, out, nout);
        if (bulk(ep_out, c, (int)(12 + nout), &got, 3000) < 0) return -1;
    }
    if (in) in->n = 0;
    for (;;) {
        if (bulk(ep_in, chunk, CHUNK, &got, 8000) < 0) return -1;
        if (got == 0) continue;
        uint32_t len = got < 12 ? 0 : r32(chunk);
        uint16_t type = got < 12 ? 0 : r16(chunk + 4);
        if (len < 12 || (type != 2 && type != 3) || (op != OP_OPEN && r32(chunk + 8) != id)) { usb_gone = 1; return -1; }
        if (type == 3) return r16(chunk + 6);
        size_t total = len - 12, have = 0, skip = 12;
        size_t part = (size_t)got - 12;
        for (;;) {
            if (in) {
                if (grow(in, have + part) < 0) return -1;
                memcpy(in->d + have, chunk + skip, part);
                in->n = have + part;
            }
            have += part;
            skip = 0;
            if (on_data && in) on_data(ctx, in->d, in->n, total);
            if (have >= total) break;
            size_t left = total - have;
            if (in && left > 4 * PIECE && (have + 12) % 1024 == 0) {
                size_t want = (left - CHUNK / 2) / PIECE * PIECE;  // the end is read the plain way
                if (read_queued(in, have, want, total, on_data, ctx) < 0) return -1;
                have += want;
            }
            if (bulk(ep_in, chunk, CHUNK, &got, 8000) < 0) return -1;
            part = (size_t)got;
        }
    }
}

// The camera announces events on a separate pipe. Nothing here needs them (the state is polled),
// but they must be read, or the camera slows down.
#define EVENTS 4
static struct libusb_transfer *event_t[EVENTS];
static uint8_t event_buf[EVENTS][64];
static int events_active = 0;
static void LIBUSB_CALL event_done(struct libusb_transfer *t) {
    if (t->status != LIBUSB_TRANSFER_COMPLETED || libusb_submit_transfer(t) < 0) events_active--;
}
static void listen_for_events(void) {
    for (int i = 0; i < EVENTS; i++) {
        event_t[i] = libusb_alloc_transfer(0);
        libusb_fill_interrupt_transfer(event_t[i], dev, ep_int, event_buf[i], sizeof event_buf[i], event_done, NULL, 0);
        if (libusb_submit_transfer(event_t[i]) == 0) events_active++;
    }
}
static void stop_listening(void) {
    for (int i = 0; i < EVENTS; i++) if (event_t[i]) libusb_cancel_transfer(event_t[i]);
    for (int k = 0; k < 20 && events_active > 0; k++) {
        struct timeval tv = {0, 50000};
        libusb_handle_events_timeout(usb, &tv);
    }
}

static int connect_camera(void) {
    libusb_device **list;
    ssize_t n = libusb_get_device_list(usb, &list);
    int result = LIBUSB_ERROR_NOT_FOUND;
    for (ssize_t i = 0; i < n && !dev; i++) {
        struct libusb_device_descriptor dd;
        struct libusb_config_descriptor *cfg;
        if (libusb_get_device_descriptor(list[i], &dd) < 0 || dd.idVendor != 0x054c) continue;
        if (libusb_get_active_config_descriptor(list[i], &cfg) < 0) continue;
        for (int k = 0; k < cfg->bNumInterfaces && !dev; k++) {
            const struct libusb_interface_descriptor *f = &cfg->interface[k].altsetting[0];
            if (f->bInterfaceClass != 6) continue;  // still image (PTP)
            for (int e = 0; e < f->bNumEndpoints; e++) {
                const struct libusb_endpoint_descriptor *ep = &f->endpoint[e];
                int bulk_ep = (ep->bmAttributes & 3) == LIBUSB_TRANSFER_TYPE_BULK;
                if (bulk_ep && (ep->bEndpointAddress & 0x80)) ep_in = ep->bEndpointAddress;
                else if (bulk_ep) ep_out = ep->bEndpointAddress;
                else ep_int = ep->bEndpointAddress;
            }
            if ((result = libusb_open(list[i], &dev)) < 0) { dev = NULL; continue; }
            if ((result = libusb_claim_interface(dev, f->bInterfaceNumber)) < 0) { libusb_close(dev); dev = NULL; }
        }
        libusb_free_config_descriptor(cfg);
    }
    libusb_free_device_list(list, 1);
    if (!dev) {
        if (result == LIBUSB_ERROR_NOT_FOUND || result == LIBUSB_ERROR_NO_DEVICE) say("Error: No camera found.", "");
        else say("Error: Could not claim the USB device (%s)", libusb_error_name(result));
        return -1;
    }
    if (ep_int) listen_for_events();
    Buf b = {0};
    uint32_t one = 1;
    int r = ptp(OP_OPEN, &one, 1, NULL, 0, NULL, NULL, NULL);
    if (r < 0) {  // a session that was cut off earlier can leave the pipes out of step
        usb_gone = 0;
        libusb_clear_halt(dev, ep_in);
        libusb_clear_halt(dev, ep_out);
        r = ptp(OP_OPEN, &one, 1, NULL, 0, NULL, NULL, NULL);
    }
    if (r != RC_OK && r != 0x201e) { say("Error: the camera did not answer", ""); return -1; }
    for (uint32_t step = 1; step <= 3; step++) {
        if (step == 3) {
            uint32_t v = 0xc8;
            for (int t = 0; t < 10 && ptp(OP_SONY_EXT_INFO, &v, 1, NULL, 0, &b, NULL, NULL) != RC_OK; t++) usleep(100000);
        }
        uint32_t p[3] = {step, 0, 0};
        r = ptp(OP_SONY_CONNECT, p, 3, NULL, 0, &b, NULL, NULL);
        if (r != RC_OK) { say("Error: the camera refused remote control", ""); free(b.d); return -1; }
    }
    free(b.d);
    return 0;
}

// --- Camera state ---

typedef struct {
    int drive, focus, waiting;
    double exposure;  // seconds, 0 = bulb
    uint32_t iso, shutter, f, program, wb, battery;
} State;

static int type_size(uint16_t t) {
    switch (t) { case 1: case 2: return 1; case 3: case 4: return 2; case 5: case 6: return 4; case 7: case 8: return 8; }
    return 0;
}

static int read_state(State *s) {
    static Buf b;
    if (ptp(OP_SONY_ALL_PROPS, NULL, 0, NULL, 0, &b, NULL, NULL) != RC_OK || b.n < 8) return -1;
    size_t i = 8;
    while (i + 6 < b.n) {
        uint16_t code = r16(b.d + i), type = r16(b.d + i + 2);
        size_t sz = (size_t)type_size(type);
        i += 6;
        uint32_t cur = 0;
        if (type == 0xffff) {  // strings: default, current
            for (int k = 0; k < 2 && i < b.n; k++) i += 1 + 2 * (size_t)b.d[i];
        } else {
            if (!sz || i + 2 * sz + 1 > b.n) break;
            const uint8_t *p = b.d + i + sz;
            cur = sz == 1 ? p[0] : sz == 2 ? r16(p) : r32(p);
            i += 2 * sz;
        }
        if (i >= b.n) break;
        uint8_t form = b.d[i++];
        if (form == 1) i += 3 * sz;
        else if (form == 2) {
            if (i + 2 > b.n) break;
            uint16_t cnt = r16(b.d + i);
            i += 2;
            if (type == 0xffff) { for (int k = 0; k < cnt && i < b.n; k++) i += 1 + 2 * (size_t)b.d[i]; }
            else i += cnt * sz;
        }
        if (code == PROP_DRIVE) s->drive = (int)cur;
        if (code == PROP_FOCUS) s->focus = (int)cur;
        if (code == PROP_WAITING) s->waiting = (int)cur;
        if (code == PROP_ISO) s->iso = cur;
        if (code == PROP_F) s->f = cur;
        if (code == PROP_PROGRAM) s->program = cur;
        if (code == PROP_WB) s->wb = cur;
        if (code == PROP_BATTERY) s->battery = cur;
        if (code == PROP_SHUTTER) s->shutter = cur;
        if (code == PROP_SHUTTER) s->exposure = cur & 65535 ? (double)(cur >> 16) / (cur & 65535) : 0;
    }
    return 0;
}

static int button(uint32_t prop, int down) {
    uint8_t v[2];
    w16(v, down ? 2 : 1);
    return ptp(OP_SONY_CONTROL, &prop, 1, v, 2, NULL, NULL, NULL);
}

// --- Settings ---

static void report(const State *s) {
    static char last[200];
    char t[200];
    unsigned iso = s->iso & 0xffffff;
    snprintf(t, sizeof t, "iso=%u shutter=%u/%u f=%g program=%u drive=%d wb=%u battery=%d", iso == 0xffffff ? 0 : iso,
             s->shutter >> 16, s->shutter & 65535, s->f / 100.0, s->program, s->drive, s->wb, (int8_t)s->battery);
    // All zero right after the camera is switched on: not real values yet.
    if ((!s->shutter && !s->iso) || strcmp(t, last) == 0) return;
    strcpy(last, t);
    say("STATE %s", t);
}

static const double ISOS[] = {0, 100,  // the wheel goes from 100 straight to auto
    125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000, 2500, 3200,
    4000, 5000, 6400, 8000, 10000, 12800, 16000, 20000, 25600};
static const double TIMES[] = {30, 25, 20, 15, 13, 10, 8, 6, 5, 4, 3.2, 2.5, 2, 1.6, 1.3, 1, .8, .6, .5, .4, 1/3., 1/4., 1/5., 1/6.,
    1/8., 1/10., 1/13., 1/15., 1/20., 1/25., 1/30., 1/40., 1/50., 1/60., 1/80., 1/100., 1/125., 1/160., 1/200., 1/250., 1/320.,
    1/400., 1/500., 1/640., 1/800., 1/1000., 1/1250., 1/1600., 1/2000., 1/2500., 1/3200., 1/4000., 1/5000., 1/6400., 1/8000.};
static const double STOPS[] = {1, 1.1, 1.2, 1.4, 1.6, 1.8, 2, 2.2, 2.5, 2.8, 3.2, 3.5, 4, 4.5, 5, 5.6, 6.3, 7.1, 8, 9, 10, 11, 13, 14,
    16, 18, 20, 22, 25, 29, 32, 36, 40, 45};
#define COUNT(a) ((int)(sizeof(a) / sizeof((a)[0])))

static int nearest(const double *list, int n, double v) {
    int best = 0;
    double d = 1e9;
    for (int i = 0; i < n; i++) {
        double e = list[i] > 0 && v > 0 ? fabs(log(list[i] / v)) : (list[i] == v ? 0 : 1e8);
        if (e < d) { d = e; best = i; }
    }
    return best;
}

// ISO, shutter and aperture can only be turned step by step, like the camera's wheels. For shutter and aperture
// the camera takes many quick steps at once; ISO loses steps that come faster than about four a second.
// It needs one to two seconds to report where it ended, so: send all steps, wait, correct.
typedef struct {
    char name[16];
    uint32_t prop;
    const double *list;
    int count, goal, seen, rounds, stuck, todo;
    double sent, changed;
} Turn;

static int place(const Turn *t, const State *s) {
    double v = t->prop == PROP_ISO ? ((s->iso & 0xffffff) == 0xffffff ? 0 : s->iso & 0xffffff)
             : t->prop == PROP_F ? s->f / 100.0 : s->exposure;
    return nearest(t->list, t->count, v);
}

static void send_steps(Turn *t) {
    double gap = t->prop == PROP_ISO ? 0.25 : 0;
    while (t->todo && now() - t->sent >= gap) {
        uint8_t v = t->todo > 0 ? 1 : 0xff;
        if (ptp(OP_SONY_CONTROL, &t->prop, 1, &v, 1, NULL, NULL, NULL) < 0) { t->todo = 0; return; }
        t->todo -= t->todo > 0 ? 1 : -1;
        t->sent = t->changed = now();
    }
}

static int start_setting(const char *cmd, Turn *t, const State *s) {
    double v;
    memset(t, 0, sizeof *t);
    if (sscanf(cmd, "%15s %lf", t->name, &v) != 2) return 0;
    if (!strcmp(t->name, "drive") || !strcmp(t->name, "wb")) {
        uint8_t d[2];
        uint32_t prop = t->name[0] == 'd' ? PROP_DRIVE : PROP_WB;
        w16(d, (uint16_t)v);
        ptp(OP_SONY_SET, &prop, 1, d, 2, NULL, NULL, NULL);
        t->sent = now();
        return 1;
    }
    if (!strcmp(t->name, "iso")) { t->prop = PROP_ISO; t->list = ISOS; t->count = COUNT(ISOS); }
    else if (!strcmp(t->name, "shutter")) { t->prop = PROP_SHUTTER; t->list = TIMES; t->count = COUNT(TIMES); }
    else if (!strcmp(t->name, "f")) { t->prop = PROP_F; t->list = STOPS; t->count = COUNT(STOPS); }
    else return 0;
    t->goal = nearest(t->list, t->count, v);
    t->seen = place(t, s);
    if (t->goal == t->seen) { say("SETDONE %s", t->name); return 0; }
    t->todo = t->goal - t->seen;
    t->rounds = 1;
    send_steps(t);
    return 1;
}

// Returns 0 when the change is finished.
static int go_on_setting(Turn *t, const State *s) {
    double n = now();
    if (!t->prop) {
        if (n - t->sent < 1.0) return 1;
        say("SETDONE %s", t->name);
        return 0;
    }
    int at = place(t, s), moved = 0;
    if (at != t->seen) { t->seen = at; t->changed = n; moved = 1; }
    if (t->todo) { send_steps(t); t->stuck = moved ? 0 : t->stuck; return 1; }
    double still = n - t->changed, since = n - t->sent;
    int heard = t->changed > t->sent;  // it has reported something after the last step
    if (at == t->goal && still > 0.35 && since > (t->rounds > 1 ? 1.7 : 1.0)) { say("SETDONE %s", t->name); return 0; }
    // Correcting too early would add steps to the ones still being carried out.
    if (still < (t->prop == PROP_ISO ? (heard ? 0.8 : 1.3) : heard ? 2.0 : 2.6)) return 1;
    t->stuck = heard ? 0 : t->stuck + 1;
    if (at == t->goal || t->rounds >= 6 || t->stuck >= 2) { say("SETDONE %s", t->name); return 0; }
    t->todo = t->goal - at;
    t->rounds++;
    send_steps(t);
    return 1;
}

// --- Live view ---

static int write_all(const uint8_t *d, size_t n) {
    while (n > 0) {
        ssize_t w = write(STDOUT_FILENO, d, n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return -1;
        d += w;
        n -= (size_t)w;
    }
    return 0;
}

static int live_frame(void) {
    static Buf b;
    uint32_t h = OBJ_LIVE;
    if (ptp(OP_OBJECT, &h, 1, NULL, 0, &b, NULL, NULL) != RC_OK || b.n < 8) return -1;
    uint32_t off = r32(b.d), len = r32(b.d + 4);
    if (off > b.n || len > b.n - off || len < 4 || b.d[off] != 0xff || b.d[off + 1] != 0xd8) return -1;
    if (write_all(b.d + off, len) != 0) stop = 1;  // the app is gone
    return 0;
}

// --- Pictures ---

typedef struct { const char *dir, *name; int fd, previewed, failed; size_t written; } Incoming;

// Position of the preview JPEG in an ARW (TIFF) file, from what has arrived so far.
static int find_preview(const uint8_t *d, size_t n, uint32_t *off, uint32_t *len) {
    if (n < 4096 || memcmp(d, "II*\0", 4) != 0) return 0;
    uint32_t ifd = r32(d + 4);
    if (ifd > n - 2) return 0;
    int cnt = r16(d + ifd);
    *off = *len = 0;
    for (int i = 0; i < cnt; i++) {
        size_t e = (size_t)ifd + 2 + 12 * (size_t)i;
        if (e + 12 > n) return 0;
        if (r16(d + e) == 0x0201) *off = r32(d + e + 8);
        if (r16(d + e) == 0x0202) *len = r32(d + e + 8);
    }
    return *off && *len && *len < 20000000;
}

static int picture_data(void *ctx, const uint8_t *all, size_t have, size_t total) {
    Incoming *in = ctx;
    (void)total;
    while (in->written < have && !in->failed) {
        ssize_t w = write(in->fd, all + in->written, have - in->written);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) { in->failed = 1; break; }
        in->written += (size_t)w;
    }
    uint32_t off, len;
    if (!in->previewed && find_preview(all, have, &off, &len) && (size_t)off + len <= have) {
        in->previewed = 1;
        char tmp[2048], path[2048];
        snprintf(tmp, sizeof tmp, "%s/.preview-%s.tmp", in->dir, in->name);
        snprintf(path, sizeof path, "%s/.preview-%s.jpg", in->dir, in->name);
        int fd = open(tmp, O_CREAT | O_TRUNC | O_WRONLY, 0644);
        if (fd >= 0) {
            ssize_t w = write(fd, all + off, len);
            close(fd);
            if (w == (ssize_t)len && rename(tmp, path) == 0) say("PREVIEW %s", path);
            else unlink(tmp);
        }
    }
    return 0;
}

static int save_again(const char *part, const Buf *b) {
    int fd = open(part, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    if (fd < 0) return -1;
    size_t n = 0;
    while (n < b->n) {
        ssize_t w = write(fd, b->d + n, b->n - n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) break;
        n += (size_t)w;
    }
    return close(fd) == 0 && n == b->n ? 0 : -1;
}

// 0: saved, -1: failed, -2: no room (left in the camera)
static int fetch_picture(const char *dir) {
    static Buf info, data;
    uint32_t h = OBJ_PICTURE;
    if (ptp(OP_OBJECT_INFO, &h, 1, NULL, 0, &info, NULL, NULL) != RC_OK || info.n < 53) return -1;
    struct statvfs fs;
    if (statvfs(dir, &fs) != 0 || (double)fs.f_bavail * (double)fs.f_frsize < r32(info.d + 8) + 100e6) return -2;
    char name[128] = "";
    int chars = info.d[52];
    for (int i = 0, k = 0; i < chars && k < 100 && 53 + 2 * (size_t)i + 1 < info.n; i++) {
        char c = (char)info.d[53 + 2 * i];
        if (!c) break;
        int ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c == '-' || (c == '.' && k);
        name[k++] = ok ? c : '_';
        name[k] = 0;
    }
    if (!name[0]) snprintf(name, sizeof name, "IMG_%ld.%s", (long)time(NULL), r16(info.d + 4) == 0x3801 ? "JPG" : "ARW");

    char part[2048], final[2048];
    const char *dot = strrchr(name, '.');
    int stem = dot ? (int)(dot - name) : (int)strlen(name);
    snprintf(final, sizeof final, "%s/%s", dir, name);
    // Never overwrite a picture the app has not collected yet.
    for (int i = 2; access(final, F_OK) == 0 && i < 1000; i++)
        snprintf(final, sizeof final, "%s/%.*s_%d%s", dir, stem, name, i, dot ? dot : "");
    snprintf(part, sizeof part, "%s.part", final);
    Incoming in = {.dir = dir, .name = name, .fd = open(part, O_CREAT | O_TRUNC | O_WRONLY, 0644)};
    // Without a place to put it, leave the picture in the camera.
    if (in.fd < 0) return -2;
    int r = ptp(OP_OBJECT, &h, 1, NULL, 0, &data, picture_data, &in);
    if (close(in.fd) != 0) in.failed = 1;
    if (r != RC_OK || data.n == 0) {  // a half file stays as .part; the app keeps what there is
        say("FAILED %s", name);
        return -1;
    }
    // The camera has let go of the picture now, so this copy in memory may be the only one.
    for (int i = 0; in.failed || in.written != data.n || rename(part, final) != 0; i++) {
        if (i == 0) say("DISKFULL", "");
        if (i >= 120) { say("FAILED %s", name); return -1; }
        sleep(1);
        in.failed = save_again(part, &data) != 0;
        in.written = data.n;
    }
    say("SAVED %s", final);
    return 0;
}

int main(void) {
    t_start = now();
    struct sigaction sa = {0};
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stderr, NULL, _IOLBF, 0);

    const char *dir = getenv("A7TETHER_INCOMING");
    if (libusb_init(&usb) < 0) { say("Error: USB is not available", ""); return 1; }
    if (connect_camera() != 0) {
        if (dev) { stop_listening(); libusb_close(dev); }
        libusb_exit(usb);
        return 1;
    }

    int code = 0, batch = 0, shoot = 0, stdin_open = 1;
    unsigned long frames = 0;
    double last_ok = now(), last_state = 0, last_pic = 0, stop_t = 0;
    // Shutter sequence: 0 idle, 1 half pressed (waiting for focus), 2 fully pressed
    int phase = 0;
    double phase_t = 0, hold = 0;
    State st = {.drive = 1};
    Turn turn;
    int turning = 0;
    char wish[4][64];  // settings asked for while another change is under way
    int wishes = 0;
    double expect_until = 0;   // a picture was just taken and has not shown up yet
    double blocked_until = 0;  // fetching did not work; live view goes on until the next try
    int failures = 0;

    while (!usb_gone) {
        double t = now();
        if (stop && phase == 0) {
            // Take along what the camera still holds or is still making, then leave.
            if (!stop_t) stop_t = t;
            if (read_state(&st) != 0 || !dir || failures >= 3 || blocked_until > t) break;
            if (st.waiting == 0 && t >= expect_until && t - last_pic > 0.3 && t - stop_t > (patient ? 1.5 : 0)) break;
            if (st.waiting < 0x8000 && t - stop_t > 15 + st.exposure && t - last_pic > 15) break;
        }
        // Live view, except while a picture waits: the picture goes first.
        if (st.waiting < 0x8000 || !dir || blocked_until > t) {
            if (live_frame() == 0) { frames++; last_ok = now(); }
            else usleep(15000);
        }
        if (stdin_open) {
            struct pollfd pf = {STDIN_FILENO, POLLIN, 0};
            if (poll(&pf, 1, 0) > 0) {
                char cmd[256];
                ssize_t n = read(STDIN_FILENO, cmd, sizeof cmd - 1);
                if (n <= 0) stdin_open = 0;
                else {
                    cmd[n] = 0;
                    if (strstr(cmd, "SHOOT")) shoot = 1;
                    for (char *c = cmd; (c = strstr(c, "SET ")); c += 4)
                        if (wishes < 4) snprintf(wish[wishes++], sizeof wish[0], "%.*s", (int)strcspn(c + 4, "\n"), c + 4);
                }
            }
        }
        if (wishes && !turning && phase == 0 && st.iso) {
            turning = start_setting(wish[0], &turn, &st);
            memmove(wish[0], wish[1], sizeof wish[0] * 3);
            wishes--;
        }
        if (shoot && phase == 0 && !stop && !turning) {
            shoot = 0;
            if (button(PROP_HALF, 1) == RC_OK) { phase = 1; phase_t = now(); st.focus = 0; }
            else say("Error: the camera did not accept the shutter", "");
        }
        if (now() - last_state > (phase || batch || turning ? 0.02 : 0.1)) {
            if (read_state(&st) == 0) { last_ok = now(); report(&st); }
            last_state = now();
            if (turning) turning = go_on_setting(&turn, &st);
        }
        if (phase == 1) {
            double waited = now() - phase_t;
            int locked = st.focus == 2 || st.focus == 6;
            if ((locked && waited > 0.03) || waited > 1.5) {
                if (!locked && st.focus == 3) say("NOFOCUS", "");
                button(PROP_FULL, 1);
                say("PRESSED", "");
                phase = 2;
                phase_t = now();
                // Continuous drive: hold the button for a short series.
                hold = st.drive == 2 || st.drive == 0x8012 ? 1.0 : 0.15;
            }
        } else if (phase == 2 && now() - phase_t > hold) {
            button(PROP_FULL, 0);
            button(PROP_HALF, 0);
            phase = 0;
            expect_until = now() + 3 + 2 * st.exposure;
        }
        if (dir && st.waiting >= 0x8000 && phase != 2 && now() > blocked_until) {
            int got = fetch_picture(dir);
            if (got == 0) { batch++; failures = 0; expect_until = 0; }
            else {
                if (got == -2) say("DISKFULL", "");
                failures++;
                blocked_until = now() + 3;
            }
            last_pic = last_ok = now();
            last_state = 0;
            if (read_state(&st) != 0) st.waiting = 0;
        } else if (batch && st.waiting == 0 && now() - last_pic > 0.25) {
            char n[16];
            snprintf(n, sizeof n, "%d", batch);
            say("BATCH %s", n);
            batch = 0;
        }
        if (now() - last_ok > 8) { say("Error: live view stopped", ""); code = 1; break; }
    }
    if (usb_gone) { say("Error: No camera found. The connection was lost.", ""); code = 1; }
    if (batch) say("BATCH %s", "1");
    if (phase) { button(PROP_FULL, 0); button(PROP_HALF, 0); }
    if (!usb_gone) ptp(OP_CLOSE, NULL, 0, NULL, 0, NULL, NULL, NULL);
    char n[32];
    snprintf(n, sizeof n, "%lu", frames);
    say("Live view finished (%s frames)", n);
    stop_listening();
    libusb_close(dev);
    libusb_exit(usb);
    return code;
}
