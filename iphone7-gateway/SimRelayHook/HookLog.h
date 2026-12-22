// Shared constructor/socket logging for both hooks. App/helper read
// /var/jb/tmp/simrelay_hook.log to prove whether ElleKit injected at all,
// into which process, and whether socket bind was sandbox-denied.
#pragma once
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#include <sys/stat.h>
#include <libgen.h>

static inline const char *sr_proc_name(void) {
    // .xm files are ObjC++; NSProcessInfo avoids getprogname decl clashes.
    NSString *n = [[NSProcessInfo processInfo] processName];
    return n.length ? n.UTF8String : "?";
}
static inline int sr_proc_is(const char *name) {
    if (strcmp(sr_proc_name(), name) == 0) return 1;
    NSArray *args = [[NSProcessInfo processInfo] arguments];
    NSString *exe = args.count ? args[0] : @"";
    return strcmp(exe.lastPathComponent.UTF8String ?: "", name) == 0;
}
static inline void sr_hook_log(const char *tag, const char *fmt, ...) {
    char msg[1024];
    va_list ap; va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    char line[1400];
    snprintf(line, sizeof(line), "%lld [%s pid=%d uid=%d] %s: %s\n",
             (long long)time(NULL), sr_proc_name(), (int)getpid(), (int)getuid(), tag, msg);
    const char *paths[] = {"/var/jb/tmp/simrelay_hook.log", "/tmp/simrelay_hook.log"};
    for (int i = 0; i < 2; i++) {
        FILE *f = fopen(paths[i], "a");
        if (f) { fputs(line, f); fclose(f); chmod(paths[i], 0666); return; }
    }
}
