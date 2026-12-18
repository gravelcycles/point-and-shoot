#ifndef CrashSignals_h
#define CrashSignals_h

/// Catches the crashes Swift can't: a failed force-unwrap, an index out of range, a
/// `fatalError` (all SIGTRAP), a bad memory access (SIGSEGV/SIGBUS), an abort (SIGABRT).
/// On a crash it appends the signal, the faulting address, `note` and a backtrace to the
/// diagnostics log at `logPath`, marks the run state file "crashed", then lets the crash
/// carry on so iOS still writes its own report (and MetricKit still sees it).
///
/// Everything the handler needs is opened and formatted here, ahead of time: inside a
/// crashing process only async-signal-safe calls (write, pwrite, backtrace) are used.
void PSInstallCrashHandlers(const char *log, const char *statePath, const char *note);

/// Records how the app is running in the state file (a fixed 12-byte word: "foreground",
/// "background", "crashed"), so the next launch can tell an iOS kill (memory, a hang) from
/// a normal exit. No-op before `PSInstallCrashHandlers`.
void PSSetRunState(const char *state);

#endif
