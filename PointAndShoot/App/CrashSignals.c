#include "CrashSignals.h"

#include <execinfo.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static char logPath[1024];
static int stateFD = -1;
static char header[768];
static struct sigaction previous[NSIG];
static const int signalsCaught[] = { SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP, SIGSYS };
static const int stateWidth = 12;

static void put(int fd, const char *s) {
    if (fd >= 0 && s) { ssize_t r = write(fd, s, strlen(s)); (void)r; }
}

/// Hex without printf (not async-signal-safe).
static void putHex(int fd, unsigned long v) {
    char buf[2 + 16 + 1];
    int i = sizeof(buf) - 1;
    buf[i] = 0;
    do { buf[--i] = "0123456789abcdef"[v & 0xf]; v >>= 4; } while (v && i > 2);
    buf[--i] = 'x'; buf[--i] = '0';
    put(fd, buf + i);
}

static void writeState(const char *state) {
    if (stateFD < 0) return;
    char word[stateWidth];
    memset(word, ' ', sizeof(word));
    size_t n = strlen(state);
    memcpy(word, state, n < sizeof(word) ? n : sizeof(word));
    ssize_t r = pwrite(stateFD, word, sizeof(word), 0); (void)r;
}

static void onCrash(int sig, siginfo_t *info, void *context) {
    (void)context;
    writeState("crashed");
    // Opened here, not kept open: the log gets rewritten when it's trimmed, which would leave
    // a long-held descriptor pointing at the old, deleted file. open() is async-signal-safe.
    int fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT, 0644);
    char name[16] = "SIG";
    const char *raw = (sig > 0 && sig < NSIG) ? sys_signame[sig] : "?";
    for (int i = 0; raw[i] && i < 11; i++) name[3 + i] = (raw[i] >= 'a' && raw[i] <= 'z') ? raw[i] - 32 : raw[i];
    put(fd, "\n[crash] \xE2\x9A\xA0\xEF\xB8\x8E crashed: ");
    put(fd, name);
    if (info && (sig == SIGSEGV || sig == SIGBUS)) { put(fd, " reading "); putHex(fd, (unsigned long)info->si_addr); }
    put(fd, header);
    put(fd, "\n");
    void *frames[64];
    int count = backtrace(frames, 64);
    if (fd >= 0) backtrace_symbols_fd(frames, count, fd);
    put(fd, "[crash] (end of stack; iOS's own report, with Swift's message: scripts/iphone-logs.sh)\n");
    if (fd >= 0) close(fd);
    // Put back what was there (the system's default) and return: the faulting instruction runs
    // again and the crash carries on as if we'd never been here; abort() re-raises by itself.
    sigaction(sig, &previous[sig], NULL);
    // Sent rather than faulted (kill, raise): nothing would run again, so send it once more.
    if (info && info->si_code == SI_USER && sig != SIGABRT) raise(sig);
}

void PSInstallCrashHandlers(const char *log, const char *statePath, const char *note) {
    if (stateFD >= 0) return;
    strlcpy(logPath, log, sizeof(logPath));
    stateFD = open(statePath, O_RDWR | O_CREAT, 0644);
    // The main binary's load address, so a stack can be symbolicated with atos and the dSYM.
    unsigned long base = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h && h->filetype == MH_EXECUTE) { base = (unsigned long)h; break; }
    }
    snprintf(header, sizeof(header), " · %s · binary loaded at 0x%lx", note ? note : "", base);

    // An alternate stack, so a stack overflow on the main thread can still run the handler.
    static char altStack[64 * 1024];
    stack_t ss = { .ss_sp = altStack, .ss_size = sizeof(altStack), .ss_flags = 0 };
    sigaltstack(&ss, NULL);

    for (size_t i = 0; i < sizeof(signalsCaught) / sizeof(signalsCaught[0]); i++) {
        int sig = signalsCaught[i];
        struct sigaction action;
        memset(&action, 0, sizeof(action));
        action.sa_sigaction = onCrash;
        action.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigemptyset(&action.sa_mask);
        sigaction(sig, &action, &previous[sig]);
    }
}

void PSSetRunState(const char *state) {
    writeState(state);
}
