// camlive: live view, shutter, picture transfer and settings for any camera libgphoto2 supports
// (Canon, Nikon, Fuji, Sony, ...). It talks to the app the same way as a7live; the contract is dev/camlive-protocol.md.
//
// stdout: live view as MJPEG (silent if the camera has none).
// stdin, one command per line: "SHOOT", "SET <key> <value>" (value: one of the choices reported for that key).
// SIGINT or end of stdin: finish what is on its way and quit. SIGTERM: the same, and wait a little for a picture just being taken.
// A7TETHER_INCOMING=<folder>: where pictures go (also those taken with the camera's own button).
// stderr, one line each:
//   CAMERA <model>      SETTING <json>      LIVEVIEW ok <fps>      LIVEVIEW none <reason>
//   PRESSED             NOFOCUS             SAVED <file>           BATCH <n>
//   SETDONE <key>       DISKFULL            FAILED <file>          Error: ...
// Exit code: 0 done, 1 something went wrong on the way, 2 no camera.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>
#include <gphoto2/gphoto2.h>

static volatile sig_atomic_t stop = 0;
static volatile sig_atomic_t patient = 0;
static void on_signal(int s) { stop = 1; if (s == SIGTERM) patient = 1; }

static Camera *cam;
static GPContext *ctx;
static const char *incoming;  // folder for finished pictures, NULL: pictures stay in the camera
static char last_error[512];  // the latest complaint from libgphoto2, in its own words
static double t_start, last_ok;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void say(const char *fmt, const char *arg) {
    if (getenv("CAMLIVE_TIMING")) fprintf(stderr, "%.2f ", now() - t_start);
    // One line each: the camera's own texts may carry line breaks.
    char *a = strdup(arg ? arg : "");
    for (char *c = a; c && *c; c++) if (*c == '\n' || *c == '\r') *c = ' ';
    fprintf(stderr, fmt, a ? a : "");
    fputc('\n', stderr);
    free(a);
}

static void on_gp_error(GPContext *c, const char *text, void *data) {
    (void)c;
    (void)data;
    snprintf(last_error, sizeof last_error, "%s", text ? text : "");
}
static const char *why(int r) { return last_error[0] ? last_error : gp_result_as_string(r); }

// --- Text ---

typedef struct { char *s; size_t n, cap; } Str;
static void put(Str *b, const char *t, size_t len) {
    if (b->n + len + 1 > b->cap) {
        size_t cap = b->cap ? b->cap : 256;
        while (cap < b->n + len + 1) cap *= 2;
        char *p = realloc(b->s, cap);
        if (!p) return;
        b->s = p;
        b->cap = cap;
    }
    memcpy(b->s + b->n, t, len);
    b->n += len;
    b->s[b->n] = 0;
}
static void put_s(Str *b, const char *t) { put(b, t, strlen(t)); }

// Length of the valid UTF-8 sequence at p, 0 if it is not one.
static int utf8_len(const unsigned char *p) {
    int n;
    unsigned min, cp;
    if (p[0] >= 0xc2 && p[0] <= 0xdf) { n = 2; min = 0x80; cp = p[0] & 0x1f; }
    else if ((p[0] & 0xf0) == 0xe0) { n = 3; min = 0x800; cp = p[0] & 0x0f; }
    else if (p[0] >= 0xf0 && p[0] <= 0xf4) { n = 4; min = 0x10000; cp = p[0] & 0x07; }
    else return 0;
    for (int i = 1; i < n; i++) {
        if ((p[i] & 0xc0) != 0x80) return 0;  // also stops at the closing 0
        cp = cp << 6 | (p[i] & 0x3f);
    }
    if (cp < min || cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return 0;
    return n;
}

static void json_string(Str *b, const char *text) {
    const unsigned char *p = (const unsigned char *)text;
    put(b, "\"", 1);
    while (*p) {
        int n;
        if (*p == '"' || *p == '\\') {
            char e[2] = {'\\', (char)*p++};
            put(b, e, 2);
        } else if (*p < 0x20 || *p == 0x7f) {
            char e[8];
            switch (*p) {
            case '\n': strcpy(e, "\\n"); break;
            case '\r': strcpy(e, "\\r"); break;
            case '\t': strcpy(e, "\\t"); break;
            case '\b': strcpy(e, "\\b"); break;
            case '\f': strcpy(e, "\\f"); break;
            default: snprintf(e, sizeof e, "\\u%04x", *p);
            }
            put_s(b, e);
            p++;
        } else if (*p < 0x80) {
            put(b, (const char *)p++, 1);
        } else if ((n = utf8_len(p)) > 0) {
            put(b, (const char *)p, (size_t)n);
            p += n;
        } else {
            put_s(b, "\\ufffd");  // a stray byte that is not UTF-8
            p++;
        }
    }
    put(b, "\"", 1);
}

// The exposure program in one word the app knows: M, A, S, P or Auto. Anything else stays as the camera says it.
static const char *normal_program(const char *raw) {
    static const struct { const char *from, *to; } map[] = {
        {"M", "M"}, {"Manual", "M"},                                        // Nikon, Sony, Fuji / Canon
        {"A", "A"}, {"Av", "A"}, {"Aperture Priority", "A"},
        {"S", "S"}, {"Tv", "S"}, {"Shutter Priority", "S"},
        {"P", "P"}, {"Program", "P"}, {"Program AE", "P"},
        {"Auto", "Auto"}, {"Automatic", "Auto"}, {"Green", "Auto"},       // Canon calls full auto "Green"
        {"Intelligent Auto", "Auto"}, {"Superior Auto", "Auto"}, {"Scene Intelligent Auto", "Auto"}, {"A+", "Auto"},
    };
    char t[128];
    size_t a = 0, z;
    while (raw[a] == ' ') a++;
    snprintf(t, sizeof t, "%s", raw + a);
    for (z = strlen(t); z > 0 && t[z - 1] == ' '; z--) t[z - 1] = 0;
    for (size_t i = 0; i < sizeof map / sizeof map[0]; i++)
        if (strcasecmp(t, map[i].from) == 0) return map[i].to;
    // Nikon "Auto (no flash)" and the like
    if (strncasecmp(t, "auto ", 5) == 0 || strncasecmp(t, "auto(", 5) == 0) return "Auto";
    return raw;
}

// --- Settings ---

typedef struct {
    const char *key;
    const char *names[5];  // the brands' own widget names, tried in order
    int readonly;          // only shown, never set from the app
    const char *widget;    // the name this camera uses, NULL if it does not have the setting
    char *json;            // the line last sent
    char current[256];
} Key;

static Key keys[] = {
    {.key = "iso", .names = {"iso", "isospeed"}},
    {.key = "shutterspeed", .names = {"shutterspeed", "shutterspeed2"}},
    {.key = "f-number", .names = {"f-number", "aperture"}},
    {.key = "exposurecompensation", .names = {"exposurecompensation", "exposurecompensation2"}},
    {.key = "whitebalance", .names = {"whitebalance"}},
    {.key = "capturemode", .names = {"capturemode", "drivemode", "stillcapturemode"}},
    {.key = "expprogram", .names = {"expprogram", "autoexposuremode", "autoexposuremodedial", "exposureprogram"}, .readonly = 1},
    {.key = "batterylevel", .names = {"batterylevel"}, .readonly = 1},
    {.key = "imageformat", .names = {"imageformat", "imagequality"}, .readonly = 1},
};
#define NKEYS ((int)(sizeof keys / sizeof keys[0]))

static int use_full = 0;  // the camera cannot read or write one setting alone
static int has_viewfinder = 0;
static double next_refresh, last_refresh;

static const char *key_current(const char *key) {
    for (int i = 0; i < NKEYS; i++) if (!strcmp(keys[i].key, key) && keys[i].widget) return keys[i].current;
    return "";
}

static void add_choice(char ***list, int *n, const char *c, int unique) {
    if (unique) for (int i = 0; i < *n; i++) if (!strcmp((*list)[i], c)) return;
    char **l = realloc(*list, sizeof *l * (size_t)(*n + 1));
    if (!l) return;
    *list = l;
    if ((l[*n] = strdup(c))) (*n)++;
}

// The SETTING json for one widget. `cur` (256 bytes) receives the current value as sent.
static int widget_json(const Key *k, CameraWidget *w, Str *out, char *cur) {
    CameraWidgetType type;
    int ro = 0, n = 0, program = !strcmp(k->key, "expprogram");
    char **ch = NULL;
    cur[0] = 0;
    if (gp_widget_get_type(w, &type) != GP_OK) return -1;
    gp_widget_get_readonly(w, &ro);
    if (type == GP_WIDGET_RADIO || type == GP_WIDGET_MENU || type == GP_WIDGET_TEXT) {
        const char *v = NULL;
        if (gp_widget_get_value(w, &v) == GP_OK && v) snprintf(cur, 256, "%s", program ? normal_program(v) : v);
        int count = type == GP_WIDGET_TEXT ? 0 : gp_widget_count_choices(w);
        for (int i = 0; i < count; i++) {
            const char *c = NULL;
            if (gp_widget_get_choice(w, i, &c) == GP_OK && c) add_choice(&ch, &n, program ? normal_program(c) : c, program);
        }
    } else if (type == GP_WIDGET_RANGE) {
        float v = 0, lo = 0, hi = 0, step = 0;
        gp_widget_get_value(w, &v);
        gp_widget_get_range(w, &lo, &hi, &step);
        snprintf(cur, 256, "%g", v);
        if (step > 0 && (hi - lo) / step <= 400)
            for (int i = 0; lo + i * step <= hi + step / 1000; i++) {
                char t[32];
                snprintf(t, sizeof t, "%g", lo + i * step);
                add_choice(&ch, &n, t, 0);
            }
    } else if (type == GP_WIDGET_TOGGLE) {
        int v = 0;
        gp_widget_get_value(w, &v);
        snprintf(cur, 256, "%d", v);
        add_choice(&ch, &n, "0", 0);
        add_choice(&ch, &n, "1", 0);
    } else {
        return -1;
    }
    put_s(out, "{\"key\":");
    json_string(out, k->key);
    put_s(out, ",\"current\":");
    json_string(out, cur);
    put_s(out, ",\"choices\":[");
    for (int i = 0; i < n; i++) {
        if (i) put(out, ",", 1);
        json_string(out, ch[i]);
        free(ch[i]);
    }
    free(ch);
    put_s(out, "],\"readonly\":");
    put_s(out, k->readonly || ro ? "true" : "false");
    put_s(out, "}");
    return out->s ? 0 : -1;
}

// Sends the line for key i if it differs from the last one (or always, with `force`).
static void report(int i, CameraWidget *w, int force) {
    Key *k = &keys[i];
    Str j = {0};
    char cur[256];
    if (widget_json(k, w, &j, cur) == 0 && (force || !k->json || strcmp(j.s, k->json) != 0)) {
        say("SETTING %s", j.s);
        free(k->json);
        k->json = j.s;
        j.s = NULL;
        memcpy(k->current, cur, sizeof cur);
    }
    free(j.s);
}

// At the start: which of the brand names this camera uses for each key.
static void find_settings(void) {
    CameraWidget *root = NULL, *w;
    int r = gp_camera_get_config(cam, &root, ctx);
    if (r < GP_OK) { say("Error: Could not read the camera's settings (%s)", why(r)); return; }
    for (int i = 0; i < NKEYS; i++) {
        Key *k = &keys[i];
        for (int j = 0; j < 5 && k->names[j] && !k->widget; j++) {
            CameraWidgetType type;
            if (gp_widget_get_child_by_name(root, k->names[j], &w) != GP_OK || gp_widget_get_type(w, &type) != GP_OK) continue;
            if (type != GP_WIDGET_RADIO && type != GP_WIDGET_MENU && type != GP_WIDGET_TEXT && type != GP_WIDGET_RANGE &&
                type != GP_WIDGET_TOGGLE) continue;
            k->widget = k->names[j];
            report(i, w, 1);
        }
    }
    has_viewfinder = gp_widget_get_child_by_name(root, "viewfinder", &w) == GP_OK;
    gp_widget_free(root);
    last_refresh = now();
    next_refresh = last_refresh + 2;
}

// Reads the settings again (all, or only key `only`) and sends those that changed. `force`: key always sent, -1 none.
static void refresh(int only, int force) {
    CameraWidget *root = NULL;
    int ok = 0, tried_root = 0;
    for (int i = 0; i < NKEYS; i++) {
        Key *k = &keys[i];
        if (!k->widget || (only >= 0 && i != only)) continue;
        CameraWidget *single = NULL, *w = NULL;
        if (!use_full) {
            int r = gp_camera_get_single_config(cam, k->widget, &single, ctx);
            if (r == GP_OK) w = single;
            else {
                single = NULL;
                if (r == GP_ERROR_NOT_SUPPORTED) use_full = 1;
            }
        }
        if (!w && !tried_root) {
            tried_root = 1;
            if (gp_camera_get_config(cam, &root, ctx) != GP_OK) root = NULL;
        }
        if (!w && root && gp_widget_get_child_by_name(root, k->widget, &w) != GP_OK) w = NULL;
        if (w) {
            ok = 1;
            report(i, w, i == force);
        } else if (i == force && k->json) {
            say("SETTING %s", k->json);  // could not read it again: the last known value
        }
        if (single) gp_widget_free(single);
    }
    if (root) gp_widget_free(root);
    last_refresh = now();
    next_refresh = last_refresh + 2;
    if (ok) last_ok = last_refresh;
}

// Puts `value` into the widget, if it is one the widget can take. 0: done, -1: `err` says why not.
static int apply_value(CameraWidget *w, const char *value, char *err, size_t en) {
    CameraWidgetType type;
    int r = GP_ERROR;
    gp_widget_get_type(w, &type);
    if (type == GP_WIDGET_RADIO || type == GP_WIDGET_MENU) {
        int n = gp_widget_count_choices(w), known = 0;
        for (int i = 0; i < n && !known; i++) {
            const char *c = NULL;
            known = gp_widget_get_choice(w, i, &c) == GP_OK && c && !strcmp(c, value);
        }
        if (!known) { snprintf(err, en, "\"%s\" is not one of the choices", value); return -1; }
        r = gp_widget_set_value(w, value);
    } else if (type == GP_WIDGET_TEXT) {
        r = gp_widget_set_value(w, value);
    } else if (type == GP_WIDGET_RANGE) {
        float lo = 0, hi = 0, step = 0, f;
        char *end;
        gp_widget_get_range(w, &lo, &hi, &step);
        f = strtof(value, &end);
        if (end == value || *end || f < lo - step / 1000 - 1e-6f || f > hi + step / 1000 + 1e-6f) {
            snprintf(err, en, "\"%s\" is not one of the choices", value);
            return -1;
        }
        r = gp_widget_set_value(w, &f);
    } else if (type == GP_WIDGET_TOGGLE) {
        int v = value[0] - '0';
        if ((v != 0 && v != 1) || value[1]) { snprintf(err, en, "\"%s\" is not one of the choices", value); return -1; }
        r = gp_widget_set_value(w, &v);
    } else {
        snprintf(err, en, "this setting cannot be changed");
        return -1;
    }
    if (r < GP_OK) { snprintf(err, en, "%s", gp_result_as_string(r)); return -1; }
    return 0;
}

static int writable(CameraWidget *w, char *err, size_t en) {
    int ro = 0;
    gp_widget_get_readonly(w, &ro);
    if (ro) snprintf(err, en, "the camera does not allow it right now");
    return !ro;
}

// Sets one widget on the camera: alone where the camera can, else through the whole configuration.
static int write_setting(const char *name, const char *value, char *err, size_t en) {
    CameraWidget *w = NULL, *root = NULL;
    int r = GP_ERROR_NOT_SUPPORTED;
    last_error[0] = 0;
    if (!use_full && gp_camera_get_single_config(cam, name, &w, ctx) == GP_OK) {
        if (!writable(w, err, en) || apply_value(w, value, err, en) != 0) { gp_widget_free(w); return -1; }
        r = gp_camera_set_single_config(cam, name, w, ctx);
        gp_widget_free(w);
        if (r == GP_OK) return 0;
    }
    if (r == GP_ERROR_NOT_SUPPORTED) {
        CameraWidget *c;
        if ((r = gp_camera_get_config(cam, &root, ctx)) == GP_OK) {
            if (gp_widget_get_child_by_name(root, name, &c) != GP_OK) {
                snprintf(err, en, "the camera does not have it any more");
                gp_widget_free(root);
                return -1;
            }
            if (!writable(c, err, en) || apply_value(c, value, err, en) != 0) { gp_widget_free(root); return -1; }
            r = gp_camera_set_config(cam, root, ctx);
            gp_widget_free(root);
            if (r == GP_OK) return 0;
        }
    }
    snprintf(err, en, "%s", why(r));
    return -1;
}

static void set_setting(char *args) {
    char *value = strchr(args, ' '), err[600] = "", m[1400];
    int idx = -1;
    if (value) *value++ = 0;
    else value = args + strlen(args);
    for (int i = 0; i < NKEYS; i++) if (!strcmp(keys[i].key, args) && keys[i].widget) idx = i;
    if (idx < 0) say("Error: Unknown setting %s", args);
    else if (keys[idx].readonly) say("Error: %s can only be changed on the camera", args);
    else if (write_setting(keys[idx].widget, value, err, sizeof err) != 0) {
        snprintf(m, sizeof m, "Could not set %s to %s: %s", args, value, err);
        say("Error: %s", m);
    }
    if (idx >= 0) refresh(idx, idx);  // the real value comes before SETDONE, also when nothing changed
    say("SETDONE %s", args);
}

// --- Live view ---

static int write_all(const char *d, size_t n) {
    while (n > 0) {
        ssize_t w = write(STDOUT_FILENO, d, n);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return -1;
        d += w;
        n -= (size_t)w;
    }
    return 0;
}

// --- Pictures ---

typedef struct { CameraFilePath p; int tries; double first_fail; } Item;
#define QMAX 64
static Item queue[QMAX];
static int queued, batch, diskfull, expect_files;
static double retry_at, expect_until, last_file;
static double retry_window = 30;  // seconds a picture that will not come is tried again before FAILED
// Every file fetched or given up on: a picture is never fetched twice, however often or late it is announced.
#define DONE_MAX 256
static CameraFilePath done[DONE_MAX];
static int done_count, done_next;

static int same(const CameraFilePath *a, const CameraFilePath *b) {
    return !strcmp(a->folder, b->folder) && !strcmp(a->name, b->name);
}

static void remember(const CameraFilePath *p) {
    done[done_next] = *p;
    done_next = (done_next + 1) % DONE_MAX;
    if (done_count < DONE_MAX) done_count++;
}

static void enqueue(const CameraFilePath *p) {
    if (!incoming || !p->name[0]) return;
    // The same file can be announced twice: by the capture and again as an event, also after it was fetched.
    for (int i = 0; i < done_count; i++) if (same(&done[i], p)) return;
    for (int i = 0; i < queued; i++) if (same(&queue[i].p, p)) return;
    last_file = now();
    if (queued == QMAX) {
        say("Error: Too many pictures waiting; %s stays in the camera", p->name);
        say("FAILED %s", p->name);
        remember(p);
        return;
    }
    queue[queued].p = *p;
    queue[queued].tries = 0;
    queue[queued].first_fail = 0;
    queued++;
}

// 1: room for `need` bytes, 0: not enough, -1: the folder cannot be checked (errno says why)
static int room(const char *dir, double need) {
    struct statvfs fs;
    if (statvfs(dir, &fs) != 0) return -1;
    return (double)fs.f_bavail * (double)fs.f_frsize >= need;
}

// 0: saved, -1: failed (`err` says why), -2: no room (left in the camera)
static int fetch(const CameraFilePath *p, const char *dir, char *err, size_t en) {
    CameraFileInfo info;
    double size = 0;
    memset(&info, 0, sizeof info);
    last_error[0] = 0;
    if (gp_camera_file_get_info(cam, p->folder, p->name, &info, ctx) == GP_OK && (info.file.fields & GP_FILE_INFO_SIZE))
        size = (double)info.file.size;
    int space = room(dir, size + 100e6);
    if (space < 0) { snprintf(err, en, "%s: %s", dir, strerror(errno)); return -1; }  // not a full disk: no DISKFULL
    if (!space) return -2;

    char name[160] = "";
    for (int i = 0, k = 0; p->name[i] && k < 150; i++) {
        char c = p->name[i];
        int ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c == '-' || (c == '.' && k);
        name[k++] = ok ? c : '_';
        name[k] = 0;
    }
    if (!name[0]) snprintf(name, sizeof name, "IMG_%ld", (long)time(NULL));
    char part[2048], final[2048];
    const char *dot = strrchr(name, '.');
    int stem = dot ? (int)(dot - name) : (int)strlen(name);
    snprintf(final, sizeof final, "%s/%s", dir, name);
    // Never overwrite a picture the app has not collected yet.
    for (int i = 1; access(final, F_OK) == 0 && i < 1000; i++)
        snprintf(final, sizeof final, "%s/%.*s_%d%s", dir, stem, name, i, dot ? dot : "");
    snprintf(part, sizeof part, "%s.part", final);

    int fd = open(part, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    if (fd < 0) {
        if (errno == ENOSPC || errno == EDQUOT) return -2;  // no room: the picture waits in the camera
        snprintf(err, en, "%s: %s", part, strerror(errno));
        return -1;
    }
    // libgphoto2 closes the descriptor it is given, so it gets a copy; this one tells whether all of it reached the disk.
    CameraFile *f = NULL;
    int copy = dup(fd), r = GP_ERROR_NO_MEMORY;
    if (copy >= 0 && (r = gp_file_new_from_fd(&f, copy)) < GP_OK) close(copy);
    if (r >= GP_OK) {
        r = gp_camera_file_get(cam, p->folder, p->name, GP_FILE_TYPE_NORMAL, f, ctx);
        gp_file_free(f);
    }
    struct stat st;
    int bad = fstat(fd, &st) != 0 || st.st_size == 0;
    // A driver that stops early can still say OK: the size the camera announced must have arrived.
    if (!bad && size > 0 && (double)st.st_size != size) bad = 2;
    if (close(fd) != 0) bad = 1;
    if (r < GP_OK || bad) {
        unlink(part);
        // Running out of room on the way ends here too; then the picture waits in the camera.
        if (room(dir, size + 10e6) == 0) return -2;
        if (r < GP_OK) snprintf(err, en, "%s", why(r));
        else if (bad == 2) snprintf(err, en, "only %lld of %.0f bytes arrived", (long long)st.st_size, size);
        else snprintf(err, en, "the file could not be written");
        return -1;
    }
    if (rename(part, final) != 0) {
        snprintf(err, en, "%s", strerror(errno));
        unlink(part);
        return -1;
    }
    say("SAVED %s", final);
    return 0;
}

static void download_next(void) {
    char err[600] = "", m[1400];
    Item *it = &queue[0];
    int r = fetch(&it->p, incoming, err, sizeof err);
    double t = now();
    if (r == -2) {
        say("DISKFULL", "");
        diskfull = 1;
        retry_at = t + 10;
        return;
    }
    diskfull = 0;
    last_ok = t;
    if (r == -1) {
        // A camera still writing a burst answers "busy": try again after 1, 2, 4, 8, 8 ... s, for about retry_window.
        if (!it->first_fail) it->first_fail = t;
        if (t - it->first_fail < retry_window) {
            retry_at = t + (double)(1 << (it->tries < 3 ? it->tries : 3));
            it->tries++;
            return;
        }
        snprintf(m, sizeof m, "Could not fetch %s: %s", it->p.name, err);
        say("Error: %s", m);
        say("FAILED %s", it->p.name);
    } else {
        batch++;
    }
    remember(&it->p);
    last_file = t;
    retry_at = 0;
    queued--;
    memmove(queue, queue + 1, sizeof queue[0] * (size_t)queued);
}

// When leaving: everything not fetched by now gets a FAILED line (with a memory card it stays on the card).
static void give_up(void) {
    for (int i = 0; i < queued; i++) {
        say("FAILED %s", queue[i].p.name);
        remember(&queue[i].p);
    }
    queued = 0;
}

static void say_batch(void) {
    char n[16];
    snprintf(n, sizeof n, "%d", batch);
    say("BATCH %s", n);
    batch = 0;
    expect_files = 0;
}

// --- Camera ---

// Takes what the camera has announced: new files (also from its own button) and changed settings.
static void drain_events(int wait_ms) {
    for (int i = 0; i < 20; i++) {
        CameraEventType type = GP_EVENT_TIMEOUT;
        void *data = NULL;
        int r = gp_camera_wait_for_event(cam, i ? 0 : wait_ms, &type, &data, ctx);
        if (r < GP_OK) { free(data); return; }
        last_ok = now();
        if (type == GP_EVENT_FILE_ADDED && data) {
            // RAW+JPEG from the camera's own button: wait for the pair, as after SHOOT, so it becomes one shot.
            if (!expect_files && strchr(key_current("imageformat"), '+')) {
                expect_files = 2;
                expect_until = now() + 3;
            }
            enqueue(data);
        }
        if (type == GP_EVENT_UNKNOWN && data && strstr(data, "roperty")) {
            // A setting changed (also by the camera's own wheels): read them again soon, but not too often.
            double soon = last_refresh + 0.5 > last_ok + 0.1 ? last_refresh + 0.5 : last_ok + 0.1;
            if (soon < next_refresh) next_refresh = soon;
        }
        free(data);
        if (type == GP_EVENT_TIMEOUT) return;
    }
}

// --- Memory card ---
// Canon, Nikon and others keep a picture only in the camera's RAM unless told otherwise ("capturetarget"):
// a picture the Mac then could not fetch would be lost. With the card as target there is always a copy on it.
static char card_choice[128], ram_choice[128];
static int card_target;  // 1: camlive told the camera to save to its card

static void use_card(void) {
    CameraWidget *root = NULL, *w = NULL;
    char err[600] = "", m[800];
    if (gp_camera_get_config(cam, &root, ctx) < GP_OK) return;
    if (gp_widget_get_child_by_name(root, "capturetarget", &w) == GP_OK) {
        int n = gp_widget_count_choices(w);
        const char *c = NULL;
        for (int i = 0; i < n; i++) {
            if (gp_widget_get_choice(w, i, &c) != GP_OK || !c) continue;
            if (!card_choice[0] && strcasestr(c, "card")) snprintf(card_choice, sizeof card_choice, "%s", c);
            if (!ram_choice[0] && strcasestr(c, "ram")) snprintf(ram_choice, sizeof ram_choice, "%s", c);
        }
        // Other texts: libgphoto2 lists the RAM first and the card second.
        if (!card_choice[0] && n == 2 && gp_widget_get_choice(w, 1, &c) == GP_OK && c) snprintf(card_choice, sizeof card_choice, "%s", c);
        if (!ram_choice[0] && n == 2 && gp_widget_get_choice(w, 0, &c) == GP_OK && c) snprintf(ram_choice, sizeof ram_choice, "%s", c);
    }
    gp_widget_free(root);
    if (!card_choice[0]) return;
    if (write_setting("capturetarget", card_choice, err, sizeof err) == 0) {
        card_target = 1;
    } else {
        snprintf(m, sizeof m, "Could not make the camera keep its pictures on the memory card (%s)", err);
        say("Error: %s", m);
    }
}

// After a failed capture: true when the camera has no memory card to save to.
static int no_card(const char *complaint) {
    if (strcasestr(complaint, "card") || strcasestr(complaint, "store not available") || strcasestr(complaint, "storage")) return 1;
    CameraStorageInformation *si = NULL;
    int n = 0, usable = 0;
    if (gp_camera_get_storageinfo(cam, &si, &n, ctx) < GP_OK) return 0;
    for (int i = 0; i < n; i++) if (!(si[i].fields & GP_STORAGEINFO_MAXCAPACITY) || si[i].capacitykbytes > 0) usable++;
    free(si);
    return usable == 0;
}

static void shoot(void) {
    CameraFilePath p;
    char complaint[sizeof last_error], err[600];
    int nocard = 0;
    memset(&p, 0, sizeof p);
    last_error[0] = 0;
    int r = gp_camera_capture(cam, GP_CAPTURE_IMAGE, &p, ctx);
    last_ok = now();
    snprintf(complaint, sizeof complaint, "%s", r == GP_OK ? "" : why(r));
    if (r != GP_OK && card_target && !strcasestr(complaint, "focus") && no_card(complaint)) {
        // No card: the picture goes to the camera's RAM and only to the Mac. Tried once.
        card_target = 0;
        if (ram_choice[0] && write_setting("capturetarget", ram_choice, err, sizeof err) == 0) {
            nocard = 1;
            memset(&p, 0, sizeof p);
            last_error[0] = 0;
            r = gp_camera_capture(cam, GP_CAPTURE_IMAGE, &p, ctx);
            last_ok = now();
            snprintf(complaint, sizeof complaint, "%s", r == GP_OK ? "" : why(r));
        }
    }
    if (r == GP_OK) {
        say("PRESSED", "");
        if (nocard) say("Error: No memory card, the picture only lands on the Mac", "");
        // RAW+JPEG: the second file comes as an event shortly after.
        expect_files = strchr(key_current("imageformat"), '+') ? 2 : 1;
        expect_until = now() + 3;
        enqueue(&p);
        return;
    }
    if (strcasestr(complaint, "focus")) say("NOFOCUS", "");
    else say("Error: The camera did not take a picture (%s)", complaint);
}

static char inbuf[4096];
static size_t inlen;
static int stdin_open = 1;

static void run_command(char *line) {
    size_t n = strlen(line);
    if (n && line[n - 1] == '\r') line[n - 1] = 0;
    if (!strcmp(line, "SHOOT")) { if (!stop) shoot(); }
    else if (!strncmp(line, "SET ", 4)) set_setting(line + 4);
    else if (line[0]) say("Error: Unknown command %s", line);
}

static void read_commands(void) {
    struct pollfd pf = {STDIN_FILENO, POLLIN, 0};
    if (!stdin_open || poll(&pf, 1, 0) <= 0) return;
    ssize_t n = read(STDIN_FILENO, inbuf + inlen, sizeof inbuf - 1 - inlen);
    if (n < 0 && (errno == EINTR || errno == EAGAIN)) return;
    if (n <= 0) {  // the app closed our input: quit
        if (inlen) { inbuf[inlen] = 0; inlen = 0; run_command(inbuf); }
        stdin_open = 0;
        stop = 1;
        return;
    }
    inlen += (size_t)n;
    char *line = inbuf, *nl;
    while ((nl = memchr(line, '\n', (size_t)(inbuf + inlen - line)))) {
        *nl = 0;
        run_command(line);
        line = nl + 1;
    }
    inlen -= (size_t)(line - inbuf);
    memmove(inbuf, line, inlen);
    if (inlen == sizeof inbuf - 1) inlen = 0;  // a line this long is no command
}

static int is_phone(const char *model) {
    return strncasecmp(model, "Apple", 5) == 0 || strcasestr(model, "iPhone") || strcasestr(model, "iPad");
}

// A Sony set to MTP (not "PC Remote") shows up as a plain PTP camera and cannot be remote-controlled.
static int sony_not_remote(const char *model) {
    static CameraText t;
    if (!strcasestr(model, "PTP Class") && !strcasestr(model, "MTP")) return 0;
    if (gp_camera_get_summary(cam, &t, ctx) < GP_OK) return 0;
    return strcasestr(t.text, "Sony") != NULL;
}

// The first camera found that is not a phone or tablet: an iPhone on a cable shows up as a camera too.
// 0: `cam` is set up for it, -1: none.
static int pick_camera(CameraList *list, int count) {
    static CameraAbilitiesList *al;  // kept: the camera refers to the port list entry
    static GPPortInfoList *pl;
    for (int i = 0; i < count; i++) {
        const char *model = NULL, *port = NULL;
        if (gp_list_get_name(list, i, &model) != GP_OK || gp_list_get_value(list, i, &port) != GP_OK || !model || !port) continue;
        if (is_phone(model)) continue;
        if (!al && (gp_abilities_list_new(&al) != GP_OK || gp_abilities_list_load(al, ctx) < GP_OK)) return 0;  // let init choose
        if (!pl && (gp_port_info_list_new(&pl) != GP_OK || gp_port_info_list_load(pl) < GP_OK)) return 0;
        CameraAbilities ab;
        GPPortInfo pi;
        int m = gp_abilities_list_lookup_model(al, model), p = gp_port_info_list_lookup_path(pl, port);
        if (m < 0 || p < 0 || gp_abilities_list_get_abilities(al, m, &ab) != GP_OK || gp_port_info_list_get_info(pl, p, &pi) != GP_OK)
            return 0;
        gp_camera_set_abilities(cam, ab);
        gp_camera_set_port_info(cam, pi);
        return 0;
    }
    return -1;
}

#ifndef CAMLIVE_NO_MAIN
#include <mach-o/dyld.h>
#include <limits.h>
#include <libgen.h>

// build.sh puts libgphoto2's camera and port drivers in Contents/Frameworks/camlibs and iolibs.
// The app sets CAMLIBS and IOLIBS; started on its own, camlive finds them next to itself.
static void use_bundled_drivers(void) {
    char exe[PATH_MAX], real[PATH_MAX], dir[PATH_MAX];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) != 0 || !realpath(exe, real)) return;
    const char *names[2][2] = {{"CAMLIBS", "camlibs"}, {"IOLIBS", "iolibs"}};
    for (int i = 0; i < 2; i++) {
        if (getenv(names[i][0])) continue;
        char tmp[PATH_MAX];
        strncpy(tmp, real, sizeof tmp - 1);
        tmp[sizeof tmp - 1] = 0;
        snprintf(dir, sizeof dir, "%s/../Frameworks/%s", dirname(tmp), names[i][1]);
        struct stat st;
        if (stat(dir, &st) == 0 && S_ISDIR(st.st_mode)) setenv(names[i][0], dir, 1);
    }
}

int main(void) {
    t_start = last_ok = now();
    struct sigaction sa = {0};
    sa.sa_handler = on_signal;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stderr, NULL, _IOLBF, 0);
    // The camera's texts in libgphoto2's English, whatever language the Mac uses.
    unsetenv("LANGUAGE");
    setenv("LC_ALL", "C", 1);
    use_bundled_drivers();

    incoming = getenv("A7TETHER_INCOMING");
    if (incoming && !incoming[0]) incoming = NULL;
    ctx = gp_context_new();
    gp_context_set_error_func(ctx, on_gp_error, NULL);
    CameraList *list = NULL;
    int count = gp_list_new(&list) == GP_OK ? gp_camera_autodetect(list, ctx) : 0;
    gp_camera_new(&cam);
    if (pick_camera(list, count) != 0) {
        say("Error: No camera found", "");
        if (list) gp_list_free(list);
        gp_camera_free(cam);
        gp_context_unref(ctx);
        return 2;
    }
    if (list) gp_list_free(list);
    last_error[0] = 0;
    int r = gp_camera_init(cam, ctx);
    if (r < GP_OK) {
        int none = r == GP_ERROR_MODEL_NOT_FOUND || r == GP_ERROR_IO_USB_FIND;
        if (none) say("Error: No camera found", "");
        else say("Error: Could not connect to the camera (%s)", why(r));
        gp_camera_free(cam);
        gp_context_unref(ctx);
        return none ? 2 : 1;
    }
    CameraAbilities a;
    const char *model = gp_camera_get_abilities(cam, &a) == GP_OK && a.model[0] ? a.model : "Camera";
    if (sony_not_remote(model)) {
        // As a7live says it: the app then shows the hint about the camera's USB setting.
        say("Error: No camera found. The Sony camera's USB setting is not PC Remote.", "");
        gp_camera_exit(cam, ctx);
        gp_camera_free(cam);
        gp_context_unref(ctx);
        return 2;
    }
    say("CAMERA %s", model);
    if (!incoming) say("Error: A7TETHER_INCOMING is not set; pictures stay in the camera", "");
    use_card();
    find_settings();

    int live = 1, notsup = 0, fails = 0, lost = 0, code = 0, fps_said = 0;
    unsigned long frames = 0;
    double first = 0, live_start = now();
    CameraFile *frame = NULL;
    gp_file_new(&frame);
    last_ok = now();

    while (!stop && !lost) {
        if (live) {
            const char *d = NULL;
            unsigned long sz = 0;
            last_error[0] = 0;
            r = gp_camera_capture_preview(cam, frame, ctx);
            if (r == GP_OK && gp_file_get_data_and_size(frame, &d, &sz) == GP_OK && sz > 2 &&
                (unsigned char)d[0] == 0xff && (unsigned char)d[1] == 0xd8) {
                if (write_all(d, sz) != 0) stop = 1;  // the app is gone
                frames++;
                fails = notsup = 0;
                last_ok = now();
                if (!first) first = last_ok;
                else if (!fps_said && last_ok - first >= 2) {
                    char f[32];
                    snprintf(f, sizeof f, "%.1f", (double)(frames - 1) / (last_ok - first));
                    say("LIVEVIEW ok %s", f);
                    fps_said = 1;
                }
            } else {
                if (r == GP_OK) last_ok = now();  // it answered, only not with a picture
                if (r == GP_ERROR_NOT_SUPPORTED) notsup++;
                fails++;
                if (!frames && (notsup >= 3 || (fails >= 5 && now() - live_start > 10))) {
                    // Go on without it, for shots and settings.
                    char m[700];
                    live = 0;
                    if (notsup >= 3) snprintf(m, sizeof m, "this camera does not give live view over USB");
                    else if (r == GP_OK) snprintf(m, sizeof m, "the camera's preview pictures are not JPEG");
                    else snprintf(m, sizeof m, "live view did not start (%s)", why(r));
                    say("LIVEVIEW none %s", m);
                } else {
                    // Once it has worked, a camera that stopped giving live view is asked only twice a second.
                    usleep(frames && fails >= 10 ? 500000 : 20000);
                }
            }
        }
        double before = now();
        drain_events(live ? 1 : 100);
        if (!live && now() - before < 0.05) usleep(80000);  // a camera without events must not make this spin
        read_commands();
        double t = now();
        if (queued && incoming && t >= retry_at) download_next();
        else if (batch && (!queued || diskfull) && t - last_file > 0.3 && (batch >= expect_files || t > expect_until)) say_batch();
        if (now() >= next_refresh) refresh(-1, -1);
        if (now() - last_ok > 8) lost = 1;
    }

    if (lost) {
        say("Error: No camera found. The connection was lost.", "");
        code = 1;
    } else {
        // Take along what the camera still holds or is still making, and pictures waiting for another try
        // (at most 20 s, 30 s with SIGTERM), then leave.
        double end = now() + (patient ? 1.5 : 0.3), limit = now() + (patient ? 30 : 20);
        if (expect_files > batch && expect_until > end) end = expect_until;
        while (now() < limit && now() - last_ok < 8) {
            double before = now();
            if (queued && incoming && !diskfull && before >= retry_at) download_next();
            else if (before >= end && (!queued || diskfull)) break;
            else drain_events(50);
            if (now() - before < 0.02) usleep(20000);  // a camera that answers at once must not make this spin
        }
        if (batch) say_batch();
        if (has_viewfinder && frames) {
            char err[600];
            write_setting("viewfinder", "0", err, sizeof err);
        }
    }
    give_up();
    gp_file_free(frame);
    gp_camera_exit(cam, ctx);
    gp_camera_free(cam);
    gp_context_unref(ctx);
    return code;
}
#endif
