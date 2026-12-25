// The required guard of a hidden copy: a thread from process start that ends the process at once when an own window has
// alpha > 0 or the process is frontmost. It asks the window server each time, never the app's faked answers.
#include <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

void harness_boot(void);

typedef OSStatus (*front_fn)(ProcessSerialNumber *);
typedef OSStatus (*pid_fn)(const ProcessSerialNumber *, pid_t *);
static front_fn front;
static pid_fn pid_of;
static volatile long samples, front_unknown;
static volatile double max_gap, max_front_gap;
static volatile int max_onscreen;
static volatile pid_t first_front = -1, last_front = -1;
static volatile int front_changes;
static double limit_seconds = 150;

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void say(const char *format, ...) {
    struct timeval tv;
    gettimeofday(&tv, 0);
    struct tm t;
    gmtime_r(&tv.tv_sec, &t);
    char line[600];
    int n = snprintf(line, sizeof line, "GUARD utc=%02d:%02d:%02d.%03d pid=%d ", t.tm_hour, t.tm_min, t.tm_sec,
                     (int)(tv.tv_usec / 1000), getpid());
    va_list args;
    va_start(args, format);
    n += vsnprintf(line + n, sizeof line - n - 1, format, args);
    va_end(args);
    if (n > (int)sizeof line - 2) n = sizeof line - 2;
    line[n++] = '\n';
    write(2, line, n);
}

static void stats(const char *what) {
    say("%s samples=%ld maxFrontGapMs=%.0f maxGapMs=%.0f maxOwnOnScreen=%d frontFirst=%d frontLast=%d frontChanges=%d frontUnknown=%ld",
        what, samples, max_front_gap * 1000, max_gap * 1000, max_onscreen, first_front, last_front, front_changes, front_unknown);
}

static double number(CFDictionaryRef d, CFStringRef key) {
    double value = 0;
    CFNumberRef n = CFDictionaryGetValue(d, key);
    if (n) CFNumberGetValue(n, kCFNumberDoubleType, &value);
    return value;
}

static void sample(void) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    // Without the window list the guard sees nothing, so a copy that cannot read it does not go on.
    static double unreadable_since;
    if (!list) {
        if (!unreadable_since) unreadable_since = now();
        if (now() - unreadable_since > 1) {
            say("FIRED window-list-unreadable");
            _exit(98);
        }
        return;
    }
    unreadable_since = 0;
    int mine = 0;
    pid_t me = getpid();
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
        CFDictionaryRef d = CFArrayGetValueAtIndex(list, i);
        if ((pid_t)number(d, kCGWindowOwnerPID) != me) continue;
        mine++;
        double alpha = number(d, kCGWindowAlpha);
        if (alpha > 0) {
            CGRect r = CGRectZero;
            CFDictionaryRef b = CFDictionaryGetValue(d, kCGWindowBounds);
            if (b) CGRectMakeWithDictionaryRepresentation(b, &r);
            samples++;
            say("FIRED visible-window alpha=%.3f layer=%.0f bounds=%.0f,%.0f,%.0fx%.0f", alpha, number(d, kCGWindowLayer),
                r.origin.x, r.origin.y, r.size.width, r.size.height);
            stats("at-fire");
            _exit(97);
        }
    }
    CFRelease(list);
    if (mine > max_onscreen) max_onscreen = mine;
    samples++;
}

static void sample_front(void) {
    pid_t me = getpid();
    ProcessSerialNumber psn = {0, 0};
    pid_t pid = -1;
    if (front && pid_of && front(&psn) == 0 && pid_of(&psn, &pid) == 0 && pid > 0) {
        if (pid == me) {
            samples++;
            say("FIRED frontmost");
            stats("at-fire");
            _exit(96);
        }
        if (first_front < 0) first_front = pid;
        else if (pid != last_front) front_changes++;
        last_front = pid;
    } else {
        front_unknown++;
    }
}

static void *watch_front(void *unused) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    double previous = now();
    for (int first = 1;; first = 0) {
        double t = now();
        if (!first && t - previous > max_front_gap) max_front_gap = t - previous;
        previous = t;
        sample_front();
        usleep(15000);
    }
    return unused;
}

static void *watch(void *unused) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    double start = now(), previous = start, beat = start;
    for (;;) {
        double t = now();
        if (samples && t - previous > max_gap) max_gap = t - previous;
        previous = t;
        sample();
        if (samples == 1 || t - beat >= 1) {
            stats("beat");
            beat = t;
        }
        if (t - start > limit_seconds) {
            say("FIRED time-limit %.0f s", limit_seconds);
            _exit(99);
        }
        usleep(15000);
    }
    return unused;
}

static void at_end(void) { stats("end"); }

// A crash of a hidden copy may put a "quit unexpectedly" dialog on the shared desktop, so it ends as an exit instead.
static void end_without_crash_report(int signal_number) {
    // Only async-signal-safe calls: the number goes into the line by hand.
    char line[] = "GUARD FIRED crash signal=00\n";
    line[sizeof line - 4] = '0' + signal_number / 10;
    line[sizeof line - 3] = '0' + signal_number % 10;
    write(2, line, sizeof line - 1);
    _exit(91);
}

/// The stack of the handlers is its own, so the main thread's stack overflow is caught too. Called on that thread.
static void handle_crash_signals(void) {
    static char handler_stack[SIGSTKSZ];
    stack_t stack = {.ss_sp = handler_stack, .ss_size = sizeof handler_stack};
    struct sigaction action = {.sa_handler = end_without_crash_report, .sa_flags = SA_ONSTACK};
    sigemptyset(&action.sa_mask);
    int failed = sigaltstack(&stack, 0);
    const int crash_signals[] = {SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGSYS};
    for (size_t i = 0; i < sizeof crash_signals / sizeof crash_signals[0]; i++) failed |= sigaction(crash_signals[i], &action, 0);
    if (failed) {
        say("FIRED no-crash-handler");
        _exit(95);
    }
}

__attribute__((constructor)) static void start(void) {
    if (!getenv("HARNESS")) return;
    handle_crash_signals();
    front = (front_fn)dlsym(RTLD_DEFAULT, "GetFrontProcess");
    pid_of = (pid_fn)dlsym(RTLD_DEFAULT, "GetProcessPID");
    const char *limit = getenv("HARNESS_LIMIT");
    if (limit) limit_seconds = atof(limit);
    say("start frontApi=%d", front && pid_of);
    atexit(at_end);
    pthread_t thread;
    if (pthread_create(&thread, 0, watch, 0) != 0 || pthread_create(&thread, 0, watch_front, 0) != 0) {
        say("FIRED no-thread");
        _exit(95);
    }
    harness_boot();
}
