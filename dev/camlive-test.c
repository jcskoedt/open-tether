// Tests camlive's picture queue without a camera (no camera is opened: every libgphoto2 call fails at once):
// a picture that will not come is retried with back-off and then FAILED, it is never fetched twice,
// and a missing inbox is not reported as DISKFULL. Built and run by dev/selftest.sh: camlive-test <folder>.
// Prints SELFTEST PASS/FAIL lines; exit code = number of failures.
#define CAMLIVE_NO_MAIN
#include "../camlive.c"

static int failures;
static char logfile[2048];

static void check(int ok, const char *what) {
    printf("SELFTEST %s %s\n", ok ? "PASS" : "FAIL", what);
    fflush(stdout);
    if (!ok) failures++;
}

// How many lines camlive has said that start with `start`.
static int said(const char *start) {
    char line[1024];
    int n = 0;
    fflush(stderr);
    FILE *f = fopen(logfile, "r");
    if (!f) return -1;
    while (fgets(line, sizeof line, f)) if (!strncmp(line, start, strlen(start))) n++;
    fclose(f);
    return n;
}

int main(int argc, char **argv) {
    if (argc < 2) return 99;
    snprintf(logfile, sizeof logfile, "%s/camlive-test.err", argv[1]);
    if (!freopen(logfile, "w", stderr)) return 99;
    t_start = last_ok = now();
    ctx = gp_context_new();
    cam = NULL;
    incoming = argv[1];
    retry_window = 2.5;  // 30 s in real use

    CameraFilePath p;
    memset(&p, 0, sizeof p);
    snprintf(p.folder, sizeof p.folder, "/store_00020001/DCIM/100CANON");
    snprintf(p.name, sizeof p.name, "IMG_0001.CR2");
    enqueue(&p);
    enqueue(&p);
    check(queued == 1, "camlive: a picture announced twice is queued once");

    double t0 = now();
    int tries = 0;
    while (queued && now() - t0 < 10) {
        if (now() >= retry_at) download_next();
        if (queued) tries = queue[0].tries;
        usleep(20000);
    }
    double took = now() - t0;
    char m[200];
    snprintf(m, sizeof m, "camlive: a picture that will not come is tried %d more times over %.1f s, then FAILED", tries, took);
    check(!queued && tries >= 2 && took >= 2.5 && took < 6 && said("FAILED IMG_0001.CR2") == 1, m);

    enqueue(&p);
    check(queued == 0, "camlive: a picture already handled is never fetched again");

    incoming = "/nonexistent-a7tether-inbox";
    snprintf(p.name, sizeof p.name, "IMG_0002.CR2");
    enqueue(&p);
    download_next();
    check(!diskfull && said("DISKFULL") == 0, "camlive: a missing inbox is not reported as DISKFULL");
    give_up();
    check(!queued && said("FAILED IMG_0002.CR2") == 1, "camlive: a picture still waiting when quitting gets a FAILED line");

    gp_context_unref(ctx);
    return failures;
}
