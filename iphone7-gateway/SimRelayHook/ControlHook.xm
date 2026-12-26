// ControlHook.xm — runs inside callservicesd (rootless, iPhone 7 / iOS 15).
//
// Opens /var/jb/tmp/simrelay_ctrl.sock (newline-delimited JSON).
//   Commands IN : {"cmd":"dial","number":"+92..."}
//                 {"cmd":"answer"} {"cmd":"reject"} {"cmd":"hangup"}
//                 {"cmd":"dtmf","digit":"5"} {"cmd":"status"}
//   Events OUT  : {"event":"pong","detail":"..."} for {"cmd":"ping"}
//                 {"event":"dial_ack","ok":true/false,"detail":"..."}
//                 {"event":"call_status","uuid":"...","status":N,
//                  "number":"...","name":"..."}
//   status codes: 1 active, 2 holding, 3 dialing, 4 incoming ringing,
//                 6 ended, 7 missed. (5 is unused; the bridge maps 2/5
//                 to "holding".)
//
// Private API is used through the Objective-C runtime so a missing
// class or selector fails softly and is logged instead of crashing
// the daemon.

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <dispatch/dispatch.h>
#include <time.h>
#include <poll.h>
#import "HookLog.h"

#define CTRL_SOCK "/var/jb/tmp/simrelay_ctrl.sock"
#define CTRL_SOCK_ALT "/tmp/simrelay_ctrl.sock"
#define AUDIO_SOCK "/var/jb/tmp/simrelay_audio.sock"

static int gListenFd = -1;
// Multi-client: bridge + app probes/dial-test + status checks all connect.
// Old single-client code closed the previous fd on every new connect, so a
// status probe or Dial Test killed the bridge control connection (and vice
// versa) -> dial refused/no ack. Broadcast events to every client instead.
#define SR_MAX_CLIENTS 16
static int gClientFds[SR_MAX_CLIENTS];
static pthread_mutex_t gClientLock = PTHREAD_MUTEX_INITIALIZER;
static void sr_clients_init_once(void){ static int done=0; if(!done){done=1; for(int i=0;i<SR_MAX_CLIENTS;i++)gClientFds[i]=-1;} }
static void sr_client_add(int fd){ pthread_mutex_lock(&gClientLock); sr_clients_init_once();
  for(int i=0;i<SR_MAX_CLIENTS;i++) if(gClientFds[i]<0){gClientFds[i]=fd;break;}
  pthread_mutex_unlock(&gClientLock); }
static void sr_client_remove(int fd){ pthread_mutex_lock(&gClientLock); sr_clients_init_once();
  for(int i=0;i<SR_MAX_CLIENTS;i++) if(gClientFds[i]==fd)gClientFds[i]=-1;
  pthread_mutex_unlock(&gClientLock); }
static int gLastStatus = -1;
static NSString *gLastUuid = nil;
static NSString *gLastNumber = nil;
static long gLastDialMs = -1;
static long gLastDialAt = 0;
static NSString *gLastDialPath = @"none";
static NSString *gLastDialDetail = @"";
static int gLastDialOk = -1;
static long gLastSbTelMs = -1;
static NSString *gLastSbTelResult = @"never";
static int gBind18765Ok = 0;
static int gBind18767Ok = 0;
static pthread_mutex_t gDiagLock = PTHREAD_MUTEX_INITIALIZER;

static long sr_ctrl_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static NSString *sr_tel_url_string(NSString *number) {
    // Keep digits, +, *, ,, ; and encode # (%23) so it isn't parsed as a URL fragment.
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet characterSetWithCharactersInString:@"0123456789+*,;"];
    NSString *enc = [number stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: number;
    return [NSString stringWithFormat:@"tel:%@", enc];
}

static int sr_client_count(void) {
    // Prune dead probe/bridge sockets before counting: a closed app
    // probe otherwise lingered as a phantom internal client.
    int fds[SR_MAX_CLIENTS]; int n = 0;
    pthread_mutex_lock(&gClientLock);
    sr_clients_init_once();
    for (int i = 0; i < SR_MAX_CLIENTS; i++) if (gClientFds[i] >= 0) fds[n++] = gClientFds[i];
    pthread_mutex_unlock(&gClientLock);
    for (int i = 0; i < n; i++) {
        struct pollfd pfd = { .fd = fds[i], .events = POLLIN };
        int r = poll(&pfd, 1, 0);
        if (r > 0 && (pfd.revents & (POLLHUP | POLLERR | POLLNVAL))) {
            sr_client_remove(fds[i]);
            shutdown(fds[i], SHUT_RDWR); // reader thread closes it
        }
    }
    int count = 0;
    pthread_mutex_lock(&gClientLock);
    for (int i = 0; i < SR_MAX_CLIENTS; i++) if (gClientFds[i] >= 0) count++;
    pthread_mutex_unlock(&gClientLock);
    return count;
}

static id sr_call_center(void) {
    Class cls = NSClassFromString(@"TUCallCenter");
    if (!cls || ![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    return [cls performSelector:@selector(sharedInstance)];
}

static NSString *sr_best_number(id call) {
    // TUCall -> handle -> value, with fallbacks for iOS 15 variants.
    @try {
        id handle = [call valueForKey:@"handle"];
        if (handle) {
            id v = [handle valueForKey:@"value"];
            if ([v isKindOfClass:[NSString class]]) return v;
        }
        id v = [call valueForKey:@"displayName"];
        if ([v isKindOfClass:[NSString class]]) return v;
        v = [call valueForKey:@"callerName"];
        if ([v isKindOfClass:[NSString class]]) return v;
    } @catch (NSException *e) { }
    return @"";
}

static NSString *sr_best_name(id call) {
    @try {
        id v = [call valueForKey:@"displayName"];
        if ([v isKindOfClass:[NSString class]]) return v;
        id contact = [call valueForKey:@"contactIdentifier"];
        if ([contact isKindOfClass:[NSString class]] && [(NSString *)contact length]) return @"";
    } @catch (NSException *e) { }
    return @"";
}

static BOOL sr_call_bool(id call, NSString *key) {
    @try {
        id v = [call valueForKey:key];
        if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue];
    } @catch (NSException *e) { }
    return NO;
}

// Map TUCall state onto the bridge's numeric status codes.
static int sr_status_of(id call) {
    if (!call) return 0;
    if (sr_call_bool(call, @"isEnded") || sr_call_bool(call, @"hasEnded")) {
        BOOL wasConnected = sr_call_bool(call, @"hasConnected") ||
                            sr_call_bool(call, @"isConnected") ||
                            sr_call_bool(call, @"wasConnected");
        if (wasConnected) return 6; // ended
        if (gLastStatus == 3) return 6; // outgoing dial failed
        return 7; // incoming never answered -> missed
    }
    if (sr_call_bool(call, @"isOnHold") || sr_call_bool(call, @"isHeld")) return 2;
    if (sr_call_bool(call, @"isConnected")) return 1;
    if (sr_call_bool(call, @"isIncoming")) return 4;
    if (sr_call_bool(call, @"isOutgoing")) return 3;
    // Fall back to the raw TUCallStatus where the modern getters are absent.
    @try {
        int s = [[call valueForKey:@"status"] intValue];
        switch (s) {
            case 1: return 6; // disconnected
            case 2: return 3; // sending/dialing
            case 3: return 1; // connected/active
            case 4: return 4; // incoming
            default: break;
        }
    } @catch (NSException *e) { }
    return 0;
}

static void sr_send_line(NSString *line) {
    NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    pthread_mutex_lock(&gClientLock); sr_clients_init_once();
    int fds[SR_MAX_CLIENTS]; int count=0;
    for(int i=0;i<SR_MAX_CLIENTS;i++) if(gClientFds[i]>=0) fds[count++]=gClientFds[i];
    pthread_mutex_unlock(&gClientLock);
    for(int i=0;i<count;i++){ int fd=fds[i];
        const uint8_t *p = (const uint8_t *)data.bytes; size_t left = data.length;
        while (left > 0) { ssize_t n = write(fd, p, left);
            if (n <= 0) { sr_client_remove(fd); shutdown(fd, SHUT_RDWR); break; }
            p += n; left -= (size_t)n; } }
}

static void sr_emit_status(int status, NSString *uuid, NSString *number, NSString *name) {
    NSDictionary *o = @{ @"event": @"call_status",
                         @"uuid": uuid ?: @"",
                         @"status": @(status),
                         @"number": number ?: @"",
                         @"name": name ?: @"" };
    NSData *json = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
    if (!json) return;
    sr_send_line([[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]);
}

static void sr_emit_event(NSDictionary *o) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
    if (json) sr_send_line([[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]);
}

static void sr_send_status_now(NSString *why) {
    id call = nil;
    @try { call = [sr_call_center() valueForKey:@"currentCall"]; } @catch (NSException *e) { }
    int status = sr_status_of(call);
    NSString *uuid = @"";
    if (call) {
        id u = [call valueForKey:@"uniqueID"];
        if ([u isKindOfClass:[NSString class]]) uuid = u;
    }
    NSString *number = call ? sr_best_number(call) : (gLastNumber ?: @"");
    NSString *name = call ? sr_best_name(call) : @"";
    sr_emit_status(status, uuid, number, name);
    (void)why;
}

static void sr_poll(CFRunLoopTimerRef timer, void *info) {
    (void)timer; (void)info;
    id call = nil;
    @try { call = [sr_call_center() valueForKey:@"currentCall"]; } @catch (NSException *e) { }
    int status = sr_status_of(call);
    NSString *uuid = @"";
    if (call) {
        id u = [call valueForKey:@"uniqueID"];
        if ([u isKindOfClass:[NSString class]]) uuid = u;
    }
    BOOL changed = (status != gLastStatus) ||
                   (call && ![uuid isEqualToString:gLastUuid ?: @""]);
    if (!changed) return;
    sr_hook_log("call","status %d -> %d uuid=%s",gLastStatus,status,uuid.UTF8String);
    gLastStatus = status;
    gLastUuid = uuid;
    if (call) gLastNumber = sr_best_number(call);
    sr_emit_status(status, uuid, call ? sr_best_number(call) : (gLastNumber ?: @""),
                   call ? sr_best_name(call) : @"");
}

static NSArray *sr_all_calls(void) {
    id center = sr_call_center();
    if (!center) return @[];
    @try {
        id calls = [center valueForKey:@"calls"];
        if ([calls isKindOfClass:[NSArray class]]) return calls;
    } @catch (NSException *e) { }
    return @[];
}

// Properly-typed invocation helpers: performSelector:withObject: cannot
// pass an NSInteger, which is how the old TUHandle construction broke.
static id sr_invoke_id(id target, SEL sel, void *a1, void *a2, int nargs) {
    NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    if (!sig) return nil;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = target; inv.selector = sel;
    if (nargs >= 1) [inv setArgument:a1 atIndex:2];
    if (nargs >= 2) [inv setArgument:a2 atIndex:3];
    [inv invoke];
    const char *rt = sig.methodReturnType;
    if (rt[0] == '@' || rt[0] == '#') {
        __unsafe_unretained id ret = nil;
        [inv getReturnValue:&ret];
        return ret;
    }
    return nil;
}

static BOOL sr_dial(NSString *number, NSString **detailOut) {
    NSMutableString *detail = [NSMutableString string];
    if (number.length == 0) { *detailOut = @"empty number"; return NO; }
    id center = sr_call_center();
    Class reqCls = NSClassFromString(@"TUDialRequest");
    Class handleCls = NSClassFromString(@"TUHandle");
    if (!center) { *detailOut = @"TUCallCenter sharedInstance nil (class/selector missing in callservicesd)"; return NO; }
    if (!reqCls) { *detailOut = @"TUDialRequest class missing"; return NO; }
    if (!handleCls) { *detailOut = @"TUHandle class missing"; return NO; }
    @try {
        // TUHandleType: 1 normal, 2 phone number, 3 email (iOS 15).
        id handle = nil;
        SEL hSel = NSSelectorFromString(@"initWithType:value:");
        if ([handleCls instancesRespondToSelector:hSel]) {
            NSInteger type = 2;
            NSString *val = number;
            handle = sr_invoke_id([handleCls alloc], hSel, &type, &val, 2);
            [detail appendFormat:@"TUHandle initWithType:value: -> %@; ", handle ? @"ok" : @"nil"];
        } else {
            [detail appendString:@"TUHandle initWithType:value: missing; "];
        }
        if (!handle) { *detailOut = detail; return NO; }

        // iOS 14/15 headers: TUDialRequest has NO initWithHandle: and
        // alloc/init returns nil (device-proven). Real constructors:
        // initWithProvider:, initWithService:(int), initWithURL:(tel:).
        id provider = nil;
        @try {
            id pm = [center valueForKey:@"providerManager"];
            if (pm) provider = [pm valueForKey:@"telephonyProvider"];
            if (!provider) {
                Class pmCls = NSClassFromString(@"TUCallProviderManager");
                id pm2 = pmCls ? [[pmCls alloc] init] : nil;
                if (!pm2 && pmCls && [pmCls instancesRespondToSelector:NSSelectorFromString(@"initWithLocalProviders")])
                    pm2 = sr_invoke_id([pmCls alloc], NSSelectorFromString(@"initWithLocalProviders"), NULL, NULL, 0);
                if (pm2) provider = [pm2 valueForKey:@"telephonyProvider"];
                if (!provider && pm2) provider = [pm2 valueForKey:@"defaultProvider"];
            }
        } @catch (NSException *e) { [detail appendFormat:@"provider lookup threw %@; ", e.name]; }
        [detail appendFormat:@"telephonyProvider=%@; ", provider ? @"ok" : @"nil"];

        id req = nil;
        SEL rp = NSSelectorFromString(@"initWithProvider:");
        if (provider && [reqCls instancesRespondToSelector:rp]) {
            req = sr_invoke_id([reqCls alloc], rp, &provider, NULL, 1);
            [detail appendFormat:@"initWithProvider: -> %@; ", req ? @"ok" : @"nil"];
        }
        if (!req) {
            SEL ru = NSSelectorFromString(@"initWithURL:");
            NSURL *url = [NSURL URLWithString:sr_tel_url_string(number)];
            if ([reqCls instancesRespondToSelector:ru] && url) {
                req = sr_invoke_id([reqCls alloc], ru, &url, NULL, 1);
                [detail appendFormat:@"initWithURL:tel: -> %@; ", req ? @"ok" : @"nil"];
            }
        }
        if (!req) {
            SEL rs = NSSelectorFromString(@"initWithService:");
            if ([reqCls instancesRespondToSelector:rs]) {
                for (int svc = 1; svc <= 3 && !req; svc++) {
                    int v = svc;
                    req = sr_invoke_id([reqCls alloc], rs, &v, NULL, 1);
                    [detail appendFormat:@"initWithService:%d -> %@; ", svc, req ? @"ok" : @"nil"];
                }
            }
        }
        if (!req) {
            SEL r1 = NSSelectorFromString(@"initWithHandle:");
            if ([reqCls instancesRespondToSelector:r1]) {
                req = sr_invoke_id([reqCls alloc], r1, &handle, NULL, 1);
                [detail appendFormat:@"initWithHandle: -> %@; ", req ? @"ok" : @"nil"];
            }
        }
        if (!req) { req = [[reqCls alloc] init];
            [detail appendFormat:@"alloc/init -> %@; ", req ? @"ok" : @"nil"]; }
        if (!req) { *detailOut = detail; return NO; }
        // Populate every field the dial path may require.
        @try { [req setValue:handle forKey:@"handle"]; } @catch (NSException *e) {}
        if (provider) @try { [req setValue:provider forKey:@"provider"]; } @catch (NSException *e) {}
        @try { [req setValue:number forKey:@"destinationID"]; } @catch (NSException *e) {}
        @try { [req setValue:@(YES) forKey:@"hostOnCurrentDevice"]; } @catch (NSException *e) {}
        @try { [req setValue:@(YES) forKey:@"endpointOnCurrentDevice"]; } @catch (NSException *e) {}
        @try { [req setValue:@(NO) forKey:@"showUIPrompt"]; }
        @catch (NSException *e) { [detail appendFormat:@"showUIPrompt threw %@; ", e.name]; }

        // iOS 15.8.5: dialWithRequest:error: missing (device pong).
        // Probe known TUCallCenter dial variants in order.
        NSArray *variants = @[@"dialWithRequest:error:", @"_dialWithRequest:completion:",
            @"dialWithRequest:completion:", @"dialWithRequest:", @"_dialWithRequest:",
            @"initiateCallWithRequest:error:", @"placeCallWithRequest:error:"];
        for (NSString *name in variants) {
            SEL dialSel = NSSelectorFromString(name);
            if (![center respondsToSelector:dialSel]) {
                [detail appendFormat:@"%@ missing; ", name]; continue;
            }
            NSMethodSignature *sig = [center methodSignatureForSelector:dialSel];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = center; inv.selector = dialSel;
            NSError * __autoreleasing err = nil;
            NSError * __autoreleasing *errPtr = &err;
            void (^completion)(id) = ^(id r){};
            [inv setArgument:&req atIndex:2];
            if (sig.numberOfArguments > 3) {
                if ([name hasSuffix:@"error:"]) [inv setArgument:&errPtr atIndex:3];
                else [inv setArgument:&completion atIndex:3];
            }
            [inv invoke];
            const char *rt = sig.methodReturnType;
            BOOL ok = YES;
            if (rt[0] == 'B' || rt[0] == 'c') { BOOL r = NO; [inv getReturnValue:&r]; ok = r; }
            else if (rt[0] == '@') { __unsafe_unretained id r = nil; [inv getReturnValue:&r]; [detail appendFormat:@"returned %@; ", r ?: @"nil"]; }
            if (err) { ok = NO; [detail appendFormat:@"NSError %@ %ld %@; ", err.domain, (long)err.code, err.localizedDescription]; }
            [detail appendFormat:@"%@ ok=%@", name, ok ? @"YES" : @"NO"];
            *detailOut = detail; return ok;
        }
        [detail appendString:@"no TUCallCenter dial variant; tel: fallback"];
        *detailOut = detail;
        return NO;
    } @catch (NSException *e) {
        [detail appendFormat:@"exception %@: %@", e.name, e.reason];
        *detailOut = detail;
        return NO;
    }
}

static NSString *sr_dial_variants(id center) {
    if (!center) return @"missing(no center)";
    NSMutableArray *found = [NSMutableArray array];
    for (NSString *n in @[@"dialWithRequest:error:", @"_dialWithRequest:completion:",
        @"dialWithRequest:completion:", @"dialWithRequest:", @"_dialWithRequest:",
        @"initiateCallWithRequest:error:", @"placeCallWithRequest:error:"])
        if ([center respondsToSelector:NSSelectorFromString(n)]) [found addObject:n];
    return found.count ? [found componentsJoinedByString:@","] : @"missing(tel: fallback)";
}

static void sr_record_sb_tel(long queuedMs, NSString *result) {
    pthread_mutex_lock(&gDiagLock);
    gLastSbTelMs = sr_ctrl_now_ms() - queuedMs;
    gLastSbTelResult = result;
    pthread_mutex_unlock(&gDiagLock);
}
static void sr_open_tel_url(NSString *number) {
    // v0.5.16 async-tel-open: device-proven 2026-12-24 openSensitiveURL
    // blocks SpringBoard main queue 10017ms, returns nil, first downlink
    // +11.46s. Primary is UIApplication async openURL (completion, no
    // main-queue block). Sensitive open only on failure/no-completion
    // 2.5s, and then on a background queue so SpringBoard never freezes.
    NSURL *url = [NSURL URLWithString:sr_tel_url_string(number)];
    if (!url) { sr_record_sb_tel(sr_ctrl_now_ms(), @"bad URL"); return; }
    long queuedMs = sr_ctrl_now_ms();
    dispatch_async(dispatch_get_main_queue(), ^{
        long startMs = sr_ctrl_now_ms();
        __block BOOL settled = NO;
        void (^fallback)(NSString *) = ^(NSString *why) {
            if (settled) return; settled = YES;
            sr_hook_log("dial", "async-tel-open fallback (%s) -> sensitive background", why.UTF8String);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                long fbStart = sr_ctrl_now_ms();
                NSString *result = @"nil";
                @try {
                    id ws = [NSClassFromString(@"LSApplicationWorkspace") performSelector:@selector(defaultWorkspace)];
                    SEL sel = [ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]
                        ? @selector(openSensitiveURL:withOptions:) : @selector(openURL:withOptions:);
                    id r = [ws performSelector:sel withObject:url withObject:nil];
                    long elapsed = sr_ctrl_now_ms() - fbStart;
                    result = [NSString stringWithFormat:@"sensitive-bg %s (%ldms)", r ? "ok" : "nil", elapsed];
                    sr_hook_log("dial", "sensitive-bg tel open %s -> %s in %ldms", NSStringFromSelector(sel).UTF8String, r ? "ok" : "nil", elapsed);
                } @catch (NSException *e) {
                    result = [NSString stringWithFormat:@"sensitive-bg threw %@", e.name];
                    sr_hook_log("dial", "sensitive-bg tel open threw %s", e.name.UTF8String);
                }
                sr_record_sb_tel(queuedMs, result);
            });
        };
        @try {
            Class appCls = NSClassFromString(@"UIApplication");
            id app = appCls ? [appCls performSelector:@selector(sharedApplication)] : nil;
            SEL sel = NSSelectorFromString(@"openURL:options:completionHandler:");
            if (!app || ![app respondsToSelector:sel]) { fallback(@"UIApplication async open missing"); return; }
            void (^completion)(BOOL) = ^(BOOL ok) {
                long elapsed = sr_ctrl_now_ms() - startMs;
                sr_hook_log("dial", "async-tel-open UIApplication completion ok=%d in %ldms", ok, elapsed);
                if (ok) {
                    if (!settled) { settled = YES;
                        sr_record_sb_tel(queuedMs, [NSString stringWithFormat:@"async ok (%ldms)", elapsed]); }
                } else fallback(@"async completion NO");
            };
            NSMethodSignature *sig = [app methodSignatureForSelector:sel];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = app; inv.selector = sel;
            NSDictionary *opts = @{};
            __unsafe_unretained id urlArg = url;
            __unsafe_unretained id optsArg = opts;
            __unsafe_unretained id compArg = completion;
            [inv setArgument:&urlArg atIndex:2];
            [inv setArgument:&optsArg atIndex:3];
            [inv setArgument:&compArg atIndex:4];
            [inv retainArguments];
            [inv invoke];
            sr_hook_log("dial", "async-tel-open dispatched in %ldms", sr_ctrl_now_ms() - startMs);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ fallback(@"async no completion 2.5s"); });
        } @catch (NSException *e) {
            sr_hook_log("dial", "async-tel-open threw %s", e.name.UTF8String);
            fallback(e.name ?: @"exception");
        }
    });
}
static NSString *sr_device_status_json(void) {
    int battery = -1; BOOL charging = NO; int signal = -1; NSString *carrier = @"";
    @try {
        Class devCls = NSClassFromString(@"UIDevice");
        id dev = devCls ? [devCls performSelector:@selector(currentDevice)] : nil;
        [dev setValue:@YES forKey:@"batteryMonitoringEnabled"];
        float lvl = [[dev valueForKey:@"batteryLevel"] floatValue];
        if (lvl >= 0) battery = (int)lrintf(lvl * 100);
        int st = [[dev valueForKey:@"batteryState"] intValue];
        charging = (st == 2 || st == 3);
    } @catch (NSException *e) {}
    @try {
        Class tmCls = NSClassFromString(@"SBTelephonyManager");
        id tm = tmCls ? [tmCls performSelector:@selector(sharedTelephonyManager)] : nil;
        for (NSString *k in @[@"signalStrengthBars", @"signalBars", @"_signalStrengthBars",
                              @"signalStrength", @"_signalStrength", @"bars", @"_bars",
                              @"signalLevel", @"currentSignalStrength"]) {
            @try { id v = [tm valueForKey:k]; if (v) { int n=[v intValue]; if (n>0) { signal=n; break; } } } @catch (NSException *e) {}
        }
        // signalStrength may be dBm (negative) or 0-100 percent: map to 0-4.
        if (signal < 0 && signal >= -120) signal = signal >= -70 ? 4 : signal >= -85 ? 3 : signal >= -100 ? 2 : signal >= -110 ? 1 : 0;
        else if (signal > 4) signal = signal >= 75 ? 4 : signal >= 50 ? 3 : signal >= 25 ? 2 : 1;
        for (NSString *k in @[@"operatorName", @"carrierName", @"_operatorName", @"networkName"]) {
            @try { id c = [tm valueForKey:k]; if ([c isKindOfClass:[NSString class]] && [c length]) { carrier=c; break; } } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    if (![carrier length]) @try {
        // CoreTelephony carrier (public-ish, no entitlement in SpringBoard).
        dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_LAZY);
        Class niCls = NSClassFromString(@"CTTelephonyNetworkInfo");
        id ni = niCls ? [[niCls alloc] init] : nil;
        id prov = nil;
        @try { prov = [ni valueForKey:@"serviceSubscriberCellularProviders"]; } @catch (NSException *e) {}
        id car = nil;
        if ([prov isKindOfClass:[NSDictionary class]]) car = [[(NSDictionary *)prov allValues] firstObject];
        if (!car) @try { car = [ni valueForKey:@"subscriberCellularProvider"]; } @catch (NSException *e) {}
        @try { id c=[car valueForKey:@"carrierName"]; if ([c isKindOfClass:[NSString class]]) carrier=c; } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (signal > 4) signal = 4;
    NSDictionary *o = @{@"battery": @(battery), @"charging": @(charging),
                        @"signalLevel": @(signal), @"carrier": carrier};
    NSData *j = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
    return j ? [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding] : @"{}";
}
static NSString *sr_device_status_json_on_main(void) {
    // UIDevice and SBTelephonyManager must be read on SpringBoard's main queue.
    if ([NSThread isMainThread]) return sr_device_status_json();
    __block NSString *res = @"{}";
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        res = sr_device_status_json();
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    return res;
}
static BOOL sr_sb_probe(NSString *cmd, NSDictionary **outJson) {
    int fd = socket(AF_INET, SOCK_STREAM, 0); if (fd < 0) return NO;
    struct sockaddr_in a; memset(&a,0,sizeof(a)); a.sin_family=AF_INET;
    a.sin_port=htons(18767); a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    struct timeval tv={2,0}; setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&tv,sizeof(tv));
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&tv,sizeof(tv));
    if (connect(fd,(struct sockaddr*)&a,sizeof(a))!=0){ close(fd); return NO; }
    NSString *line=[NSString stringWithFormat:@"%@\n",cmd];
    const char *b=line.UTF8String; (void)write(fd,b,strlen(b));
    char resp[512]={0}; ssize_t r=read(fd,resp,sizeof(resp)-1); close(fd);
    if (r > 0 && outJson) {
        id parsed = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:resp length:(NSUInteger)r] options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) *outJson = parsed;
    }
    return r > 0;
}
static BOOL sr_forward_tel_to_springboard(NSString *number) {
    int fd = socket(AF_INET, SOCK_STREAM, 0); if (fd < 0) return NO;
    struct sockaddr_in a; memset(&a,0,sizeof(a)); a.sin_family=AF_INET;
    a.sin_port=htons(18767); a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    struct timeval tv={4,0}; setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&tv,sizeof(tv));
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&tv,sizeof(tv));
    if (connect(fd,(struct sockaddr*)&a,sizeof(a))!=0){sr_hook_log("dial","tel SpringBoard connect errno=%d %s",errno,strerror(errno));close(fd);return NO;}
    NSString *line=[NSString stringWithFormat:@"%@\n",number];
    const char *b=line.UTF8String; ssize_t n=write(fd,b,strlen(b));
    char ack[16]={0}; ssize_t r=(n==(ssize_t)strlen(b))?read(fd,ack,sizeof(ack)-1):-1; close(fd);
    sr_hook_log("dial","tel SpringBoard ack=%s",r>0?ack:"(none)");
    return r>0 && strncmp(ack,"ok",2)==0;
}
static void *sr_sb_tel_loop(void *arg) {
    int lfd=(int)(intptr_t)arg;
    for (;;) { int fd=accept(lfd,NULL,NULL); if(fd<0){usleep(200000);continue;}
#ifdef SO_NOSIGPIPE
        int one=1; setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof(one));
#endif
        struct timeval rtv={3,0}; setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&rtv,sizeof(rtv));
        char buf[128]={0}; ssize_t n=read(fd,buf,sizeof(buf)-1);
        if(n<=0){close(fd);continue;}
        NSString *num=[[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([num isEqualToString:@"ping"]) {
            long telMs = -1; NSString *telRes = @"never";
            pthread_mutex_lock(&gDiagLock);
            telMs = gLastSbTelMs; telRes = gLastSbTelResult ?: @"never";
            pthread_mutex_unlock(&gDiagLock);
            NSDictionary *o = @{@"ok": @YES, @"proc": @"SpringBoard", @"pid": @((int)getpid()),
                                @"lastTelMs": @(telMs), @"lastTelResult": telRes};
            NSData *j = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil];
            if (j) { NSMutableData *ln=[j mutableCopy]; [ln appendBytes:"\n" length:1]; (void)write(fd, ln.bytes, ln.length); }
            close(fd); continue;
        }
        if ([num isEqualToString:@"status"]) {
            NSString *j = [sr_device_status_json_on_main() stringByAppendingString:@"\n"];
            (void)write(fd, j.UTF8String, strlen(j.UTF8String)); close(fd); continue;
        }
        sr_hook_log("dial","SpringBoard tel request %s (single open, instant ack)",num.UTF8String);
        sr_open_tel_url(num);
        (void)write(fd,"ok\n",3); close(fd);
    } return NULL;
}
static int sr_bind_tcp(int port);
static void sr_handle_command(NSString *line) {
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *o = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![o isKindOfClass:[NSDictionary class]]) return;
    NSString *cmd = o[@"cmd"];
    if (![cmd isKindOfClass:[NSString class]]) return;

    if ([cmd isEqualToString:@"diag"]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSDictionary *sbInfo = nil;
            BOOL sbOk = sr_sb_probe(@"ping", &sbInfo);
            dispatch_async(dispatch_get_main_queue(), ^{
                id center = sr_call_center();
                id call = nil;
                @try { call = [center valueForKey:@"currentCall"]; } @catch (NSException *e) {}
                int st = sr_status_of(call);
                long dialMs = -1, dialAt = 0; int dialOk = -1;
                NSString *dialPath = @"none", *dialDetail = @"";
                pthread_mutex_lock(&gDiagLock);
                dialMs = gLastDialMs; dialAt = gLastDialAt; dialOk = gLastDialOk;
                dialPath = gLastDialPath ?: @"none"; dialDetail = gLastDialDetail ?: @"";
                pthread_mutex_unlock(&gDiagLock);
                sr_emit_event(@{
                    @"event": @"diag",
                    @"proc": @"callservicesd",
                    @"pid": @((int)getpid()),
                    @"bind18765": @(gBind18765Ok == 1),
                    @"ctrlClients": @(sr_client_count()),
                    @"tuCallCenter": @(center != nil),
                    @"tuDialRequest": @(NSClassFromString(@"TUDialRequest") != nil),
                    @"tuHandle": @(NSClassFromString(@"TUHandle") != nil),
                    @"dialSelectors": sr_dial_variants(center),
                    @"callStatus": @(st),
                    @"sb18767Ok": @(sbOk),
                    @"sbInfo": sbInfo ?: @{},
                    @"lastDialOk": @(dialOk),
                    @"lastDialMs": @(dialMs),
                    @"lastDialAgoSec": @(dialAt > 0 ? (long)time(NULL) - dialAt : -1),
                    @"lastDialPath": dialPath,
                    @"lastDialDetail": dialDetail,
                });
            });
        });
    } else if ([cmd isEqualToString:@"ping"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            id center = sr_call_center();
            sr_emit_event(@{ @"event": @"pong",
                @"detail": [NSString stringWithFormat:@"ctrl hook alive clients=%d; TUCallCenter=%@ TUDialRequest=%@ TUHandle=%@ dialSel=%@",
                    sr_client_count(),
                    center ? @"ok" : @"nil",
                    NSClassFromString(@"TUDialRequest") ? @"ok" : @"missing",
                    NSClassFromString(@"TUHandle") ? @"ok" : @"missing",
                    sr_dial_variants(center)] });
        });
    } else if ([cmd isEqualToString:@"dial"]) {
        NSString *number = [o[@"number"] description] ?: @"";
        long startMs = sr_ctrl_now_ms();
        sr_hook_log("dial", "dial attempt %s (tel-primary)", number.UTF8String);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            // TU dial returns ok but silently never calls (device-proven
            // 2026-12-22). tel: via SpringBoard is PRIMARY (app test call
            // proved it); TU only if SpringBoard tel fails.
            BOOL sent = sr_forward_tel_to_springboard(number);
            long elapsed = sr_ctrl_now_ms() - startMs;
            sr_hook_log("dial", "tel-primary via SpringBoard ok=%d elapsed=%ldms", sent, elapsed);
            pthread_mutex_lock(&gDiagLock);
            gLastDialMs = elapsed; gLastDialAt = (long)time(NULL); gLastDialOk = sent ? 1 : 0;
            gLastDialPath = sent ? @"SpringBoard tel:" : @"TU fallback";
            gLastDialDetail = sent ? [NSString stringWithFormat:@"SpringBoard ack in %ldms", elapsed] : @"SpringBoard 18767 unreachable";
            pthread_mutex_unlock(&gDiagLock);
            if (sent) {
                sr_emit_event(@{ @"event": @"dial_ack", @"ok": @YES,
                    @"number": number, @"elapsedMs": @(elapsed),
                    @"detail": [NSString stringWithFormat:@"tel: via SpringBoard (primary, %ldms)", elapsed] });
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSString *detail = @"";
                    BOOL dialOk = sr_dial(number, &detail);
                    long tuMs = sr_ctrl_now_ms() - startMs;
                    sr_hook_log("dial", "TU secondary ok=%d elapsed=%ldms detail=%s", dialOk, tuMs, detail.UTF8String);
                    pthread_mutex_lock(&gDiagLock);
                    gLastDialMs = tuMs; gLastDialOk = dialOk ? 1 : 0;
                    gLastDialDetail = detail ?: @"";
                    pthread_mutex_unlock(&gDiagLock);
                    sr_emit_event(@{ @"event": @"dial_ack", @"ok": @(dialOk),
                        @"number": number, @"elapsedMs": @(tuMs),
                        @"detail": [@"tel-primary failed (SpringBoard 18767 down — respring/userspace reboot); TU: " stringByAppendingString:detail ?: @""] });
                });
            }
            // Verify: report call state 4s and 12s after dial so bridge/XS
            // log it. tel: via SpringBoard can block ~10s before the call
            // shows up, so the 4s check alone often sees status 0.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,4*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                id call=nil; @try{call=[sr_call_center() valueForKey:@"currentCall"];}@catch(NSException *e){}
                int st=sr_status_of(call);
                sr_hook_log("dial","verify 4s after dial status=%d number=%s",st,number.UTF8String);
                sr_emit_event(@{@"event":@"dial_verify",@"status":@(st),@"number":number});
                sr_send_status_now(@"dial verify");
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                id call=nil; @try{call=[sr_call_center() valueForKey:@"currentCall"];}@catch(NSException *e){}
                int st=sr_status_of(call);
                sr_hook_log("dial","verify 12s after dial status=%d number=%s",st,number.UTF8String);
                sr_emit_event(@{@"event":@"dial_verify",@"status":@(st),@"number":number});
                sr_send_status_now(@"dial verify 12s");
            });
        });
    } else if ([cmd isEqualToString:@"answer"] || [cmd isEqualToString:@"reject"] || [cmd isEqualToString:@"hangup"]) {
        NSString *action = cmd;
        dispatch_async(dispatch_get_main_queue(), ^{
            // v0.5.8: TUCall disconnect alone did not cut the call
            // (device-proven). Try TUCallCenter-level selectors with
            // each call, then call-level, for EVERY non-ended call;
            // verify state and retry at 1.5s/4s until no live call.
            NSMutableString *detail = [NSMutableString string];
            BOOL (^tryInvoke)(id, NSString *, id) = ^BOOL(id target, NSString *name, id arg) {
                SEL sel = NSSelectorFromString(name);
                if (!target || ![target respondsToSelector:sel]) { [detail appendFormat:@"%@ missing; ", name]; return NO; }
                NSMethodSignature *sig = [target methodSignatureForSelector:sel];
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                inv.target = target; inv.selector = sel;
                if (sig.numberOfArguments > 2) {
                    if ([name hasSuffix:@"Reason:"]) { NSInteger r = [action isEqualToString:@"reject"] ? 2 : 1; [inv setArgument:&r atIndex:2]; }
                    else if (arg) [inv setArgument:&arg atIndex:2];
                    else { void (^cb)(void) = ^{}; [inv setArgument:&cb atIndex:2]; }
                }
                @try { [inv invoke]; [detail appendFormat:@"%@ invoked; ", name]; return YES; }
                @catch (NSException *e) { [detail appendFormat:@"%@ threw %@; ", name, e.name]; return NO; }
            };
            BOOL (^attempt)(void) = ^BOOL(void) {
                id center = sr_call_center();
                NSMutableArray *calls = [NSMutableArray array];
                for (id c in sr_all_calls()) if (!sr_call_bool(c, @"isEnded")) [calls addObject:c];
                if (!calls.count) { id cur=nil; @try{cur=[center valueForKey:@"currentCall"];}@catch(NSException *e){} if (cur) [calls addObject:cur]; }
                [detail appendFormat:@"calls=%lu; ", (unsigned long)calls.count];
                BOOL any = NO;
                NSArray *centerSels = [action isEqualToString:@"answer"]
                    ? @[@"answerCall:", @"acceptCall:", @"answerCurrentCall"]
                    : @[@"disconnectCall:", @"endCall:", @"hangUpCall:", @"declineCall:", @"rejectCall:", @"disconnectCurrentCall", @"disconnectAllCalls", @"endCurrentCall"];
                NSArray *callSels = [action isEqualToString:@"answer"]
                    ? @[@"answer", @"_answer", @"answerWithCompletion:", @"accept"]
                    : @[@"disconnect", @"decline", @"disconnectWithReason:", @"end", @"hangUp", @"disconnectWithCompletion:", @"endWithCompletion:"];
                for (id call in calls) {
                    for (NSString *n in centerSels) if (tryInvoke(center, n, call)) { any = YES; break; }
                    for (NSString *n in callSels) if (tryInvoke(call, n, nil)) { any = YES; break; }
                }
                if (!calls.count) for (NSString *n in centerSels) if (tryInvoke(center, n, nil)) { any = YES; break; }
                return any;
            };
            BOOL ok = attempt();
            sr_hook_log("call", "%s ok=%d %s", action.UTF8String, ok, detail.UTF8String);
            sr_emit_event(@{@"event": @"action_ack", @"action": action, @"ok": @(ok), @"detail": detail});
            for (NSNumber *delay in @[@1.5, @4.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay.doubleValue*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
                    id cur=nil; @try{cur=[sr_call_center() valueForKey:@"currentCall"];}@catch(NSException *e){}
                    int st = sr_status_of(cur);
                    sr_hook_log("call", "%s verify %.1fs status=%d", action.UTF8String, delay.doubleValue, st);
                    if (![action isEqualToString:@"answer"] && st != 0 && st != 6 && st != 7) {
                        [detail setString:@""];
                        BOOL ok2 = attempt();
                        sr_hook_log("call", "%s retry ok=%d %s", action.UTF8String, ok2, detail.UTF8String);
                        sr_emit_event(@{@"event": @"action_ack", @"action": action, @"ok": @(ok2), @"detail": [@"retry: " stringByAppendingString:detail]});
                    }
                    sr_send_status_now(@"action verify");
                });
            }
        });
    } else if ([cmd isEqualToString:@"dtmf"]) {
        NSString *digit = [o[@"digit"] description] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            id call = nil;
            @try { call = [sr_call_center() valueForKey:@"currentCall"]; } @catch (NSException *e) { }
            if (!call || digit.length == 0) return;
            SEL s1 = NSSelectorFromString(@"playDTMFDigits:");
            SEL s2 = NSSelectorFromString(@"playDTMFToneForDigit:");
            if ([call respondsToSelector:s1]) {
                [call performSelector:s1 withObject:digit];
            } else if ([call respondsToSelector:s2]) {
                [call performSelector:s2 withObject:digit];
            }
        });
    } else if ([cmd isEqualToString:@"status"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ sr_send_status_now(@"request"); });
    }
}

static void *sr_client_reader(void *arg) {
    int fd = (int)(intptr_t)arg;
    char buf[4096];
    NSMutableData *pending = [NSMutableData data];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n <= 0) break;
        [pending appendBytes:buf length:(NSUInteger)n];
        for (;;) {
            const char *bytes = (const char *)pending.bytes;
            NSUInteger len = pending.length;
            const char *nl = (const char *)memchr(bytes, '\n', len);
            if (!nl) break;
            NSUInteger lineLen = (NSUInteger)(nl - bytes);
            NSData *lineData = [pending subdataWithRange:NSMakeRange(0, lineLen)];
            NSString *line = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
            [pending replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
            if (line.length) sr_handle_command(line);
        }
        if (pending.length > 65536) [pending setLength:0];
    }
    sr_client_remove(fd);
    close(fd);
    return NULL;
}

static void *sr_accept_loop(void *arg) {
    int listenFd = arg ? *(int*)arg : gListenFd;
    for (;;) {
        int fd = accept(listenFd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            usleep(200 * 1000);
            continue;
        }
#ifdef SO_NOSIGPIPE
        int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        sr_client_add(fd); // never displace bridge/probe clients
        pthread_t th;
        if (pthread_create(&th, NULL, sr_client_reader, (void *)(intptr_t)fd) == 0)
            pthread_detach(th);
        // Send the current state on the main queue so TUCallCenter stays thread-safe.
        dispatch_async(dispatch_get_main_queue(), ^{ sr_send_status_now(@"client connected"); });
    }
    return NULL;
}

static int sr_bind_one(const char *path) {
    unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) { sr_hook_log("ctrl", "socket() failed errno=%d %s", errno, strerror(errno)); return -1; }
    struct sockaddr_un addr; memset(&addr,0,sizeof(addr)); addr.sun_family=AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path)-1);
    if (bind(fd,(struct sockaddr*)&addr,sizeof(addr))!=0) { sr_hook_log("ctrl","bind %s failed errno=%d %s (sandbox?)",path,errno,strerror(errno)); close(fd); return -1; }
    chmod(path,0666);
    if (listen(fd,2)!=0) { sr_hook_log("ctrl","listen %s failed errno=%d",path,errno); close(fd); return -1; }
    sr_hook_log("ctrl","listening on %s",path); return fd;
}
static int sr_bind_tcp(int port){
 int fd=socket(AF_INET,SOCK_STREAM,0); if(fd<0){sr_hook_log("ctrl","tcp socket failed errno=%d %s",errno,strerror(errno));return -1;}
 int one=1; setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&one,sizeof(one));
 struct sockaddr_in a; memset(&a,0,sizeof(a)); a.sin_family=AF_INET; a.sin_port=htons(port); a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
 if(bind(fd,(struct sockaddr*)&a,sizeof(a))!=0){sr_hook_log("ctrl","tcp bind 127.0.0.1:%d failed errno=%d %s",port,errno,strerror(errno));close(fd);return -1;}
 if(listen(fd,16)!=0){close(fd);return -1;} sr_hook_log("ctrl","listening tcp 127.0.0.1:%d",port); return fd;}
static void *sr_ctrl_bind_retry(void *unused){ (void)unused;
    // After killall/repair the old callservicesd may still hold 18765 for a
    // few seconds; old code bound once, failed, and dial stayed refused
    // until next reboot. Retry for 60s.
    for(int i=0;i<60;i++){ int tfd=sr_bind_tcp(18765);
      if(tfd>=0){ gBind18765Ok=1; gListenFd=tfd; int *arg=(int*)malloc(sizeof(int));*arg=tfd;
        pthread_t th; if(pthread_create(&th,NULL,sr_accept_loop,arg)==0)pthread_detach(th);
        sr_hook_log("ctrl","tcp 18765 listening after %d retr%s",i,i==1?"y":"ies"); return NULL; }
      sleep(1); }
    sr_hook_log("ctrl","tcp 18765 bind FAILED after 60s - dial will be refused, userspace reboot needed");
    return NULL; }
static void *sr_sb_bind_retry(void *unused){ (void)unused;
    for(int i=0;i<30;i++){ int fd=sr_bind_tcp(18767);
      if(fd>=0){ gBind18767Ok=1;
        pthread_t th; if(pthread_create(&th,NULL,sr_sb_tel_loop,(void*)(intptr_t)fd)==0)pthread_detach(th);
        sr_hook_log("ctor","SpringBoard tel listening 18767 after %d retr%s",i,i==1?"y":"ies"); return NULL; }
      sleep(1); }
    sr_hook_log("ctor","SpringBoard tel 18767 bind FAILED after 30s");
    return NULL; }
static void sr_start_server(void) {
    // TCP primary: daemon sandbox denies unix socket files (proven device).
    pthread_t bth; if(pthread_create(&bth,NULL,sr_ctrl_bind_retry,NULL)==0)pthread_detach(bth);
    mkdir("/var/jb/tmp",0777);
    const char *paths[]={CTRL_SOCK,CTRL_SOCK_ALT};
    for(int i=0;i<2;i++){int fd=sr_bind_one(paths[i]); if(fd<0)continue;
      int *arg=(int*)malloc(sizeof(int)); *arg=fd;
      pthread_t th; if(pthread_create(&th,NULL,sr_accept_loop,arg)==0)pthread_detach(th);}
}
__attribute__((constructor))
static void sr_control_init(void) {
    sr_hook_log("ctor", "SimRelayHook loaded");
    if (sr_proc_is("SpringBoard")) {
        pthread_t th; if (pthread_create(&th,NULL,sr_sb_bind_retry,NULL)==0) pthread_detach(th);
        sr_hook_log("ctor", "SpringBoard tel bind retry started for 18767");
        return;
    }
    if (!sr_proc_is("callservicesd")) {
        sr_hook_log("ctor", "not callservicesd, control hook idle in this process");
        return;
    }
    sr_start_server();
    sr_hook_log("ctor", "callservicesd TUCallCenter=%s TUDialRequest=%s",
                NSClassFromString(@"TUCallCenter") ? "ok" : "nil",
                NSClassFromString(@"TUDialRequest") ? "ok" : "nil");
    // Poll call state 4 times a second and emit only on change.
    CFRunLoopTimerContext ctx = {0, NULL, NULL, NULL, NULL};
    CFRunLoopTimerRef t = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 0.25,
        0.25, 0, 0, sr_poll, &ctx);
    if (t) CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
}
