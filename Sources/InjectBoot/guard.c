// The required guard of a hidden copy: a thread from process start that ends the process at once when an own window has
// alpha > 0 or the process is frontmost. It asks the window server each time, never the app's faked answers.
#include <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <sys/ucontext.h>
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

// The crash record is built without stdio and without allocating, because the crash handler writes it.
typedef struct {
    char text[600];
    size_t length;
} CrashLine;

static void add_text(CrashLine *line, const char *text) {
    while (*text && line->length < sizeof line->text - 1) line->text[line->length++] = *text++;
}

static void add_hex(CrashLine *line, uint64_t value) {
    char digits[17] = {0};
    int first = 16;
    do {
        digits[--first] = "0123456789abcdef"[value & 15];
        value >>= 4;
    } while (value);
    add_text(line, "0x");
    add_text(line, digits + first);
}

static void write_line(CrashLine *line) {
    line->text[line->length++] = '\n';
    write(2, line->text, line->length);
}

static void write_value(const char *name, uint64_t value) {
    CrashLine line = {0};
    add_text(&line, "GUARD CRASH ");
    add_text(&line, name);
    add_text(&line, " ");
    add_hex(&line, value);
    write_line(&line);
}

/// The return addresses of the crashed thread, innermost first, from its chain of frame pointers. A pointer that
/// leaves the thread's stack ends the walk.
static int read_backtrace(const ucontext_t *context, uint64_t *frames, int capacity) {
    // Takes off the signature of a signed address, and the bits that mark the frame of a Swift async function.
    const uint64_t address_bits = 0x00007fffffffffffULL;
    int count = 0;
    frames[count++] = arm_thread_state64_get_pc(context->uc_mcontext->__ss) & address_bits;
    frames[count++] = arm_thread_state64_get_lr(context->uc_mcontext->__ss) & address_bits;
    uint64_t top = (uint64_t)pthread_get_stackaddr_np(pthread_self());
    uint64_t bottom = top - pthread_get_stacksize_np(pthread_self());
    uint64_t frame = arm_thread_state64_get_fp(context->uc_mcontext->__ss) & address_bits;
    while (count < capacity && !(frame & 7) && frame >= bottom && frame + 16 <= top) {
        const uint64_t *record = (const uint64_t *)frame;
        frames[count++] = record[1] & address_bits;
        uint64_t caller = record[0] & address_bits;
        if (caller <= frame) break;
        frame = caller;
    }
    return count;
}

/// The image and symbol of an address, as offsets, so that it can be looked up after the copy is gone.
static void write_symbol(uint64_t address) {
    Dl_info image;
    if (!dladdr((void *)address, &image) || !image.dli_fname) return;
    CrashLine line = {0};
    add_text(&line, "GUARD CRASH at ");
    add_hex(&line, address);
    add_text(&line, " ");
    const char *name = strrchr(image.dli_fname, '/');
    add_text(&line, name ? name + 1 : image.dli_fname);
    add_text(&line, "+");
    add_hex(&line, address - (uint64_t)image.dli_fbase);
    if (image.dli_sname) {
        add_text(&line, " ");
        add_text(&line, image.dli_sname);
        add_text(&line, "+");
        add_hex(&line, address - (uint64_t)image.dli_saddr);
    }
    write_line(&line);
}

static void end_stuck_crash_record(int signal_number) { _exit(91); }

/// Ends the copy with the crash's exit status when its record takes too long to write, whatever the app did with the
/// alarm. Every call here is async-signal-safe.
static void limit_crash_record(void) {
    signal(SIGALRM, end_stuck_crash_record);
    sigset_t alarm_signal;
    sigemptyset(&alarm_signal);
    sigaddset(&alarm_signal, SIGALRM);
    pthread_sigmask(SIG_UNBLOCK, &alarm_signal, 0);
    alarm(2);
}

// A crash of a hidden copy may put a "quit unexpectedly" dialog on the shared desktop, so it ends as an exit instead,
// after it has logged where it crashed.
static void end_without_crash_report(int signal_number, siginfo_t *info, void *context) {
    // A fault inside this handler ends the copy at once. Another thread that crashes waits for the first to end it.
    static _Atomic(pthread_t) crashed_thread;
    pthread_t first = 0;
    if (!atomic_compare_exchange_strong(&crashed_thread, &first, pthread_self())) {
        if (pthread_equal(first, pthread_self())) _exit(91);
        for (;;) pause();
    }
    // Only async-signal-safe calls: the number goes into the line by hand.
    char fired[] = "GUARD FIRED crash signal=00\n";
    fired[sizeof fired - 4] = '0' + signal_number / 10;
    fired[sizeof fired - 3] = '0' + signal_number % 10;
    write(2, fired, sizeof fired - 1);
    limit_crash_record();

    write_value("code", info->si_code);
    write_value("address", (uint64_t)info->si_addr);
    write_value("mainThread", pthread_main_np());
    uint64_t frames[64];
    int count = read_backtrace(context, frames, sizeof frames / sizeof frames[0]);
    for (int i = 0; i < count; i++) write_value("frame", frames[i]);
    // `dladdr` is not safe in a signal handler: the addresses are out already, and the alarm ends a copy stuck here.
    for (int i = 0; i < count; i++) write_symbol(frames[i]);
    _exit(91);
}

/// The stack of the handlers is its own, so the main thread's stack overflow is caught too. Called on that thread.
static void handle_crash_signals(void) {
    static char handler_stack[SIGSTKSZ];
    stack_t stack = {.ss_sp = handler_stack, .ss_size = sizeof handler_stack};
    struct sigaction action = {.sa_sigaction = end_without_crash_report,
                               .sa_flags = SA_ONSTACK | SA_SIGINFO | SA_NODEFER};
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
