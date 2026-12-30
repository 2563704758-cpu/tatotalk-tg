#import "TatoTalkRCBridge.h"
#import <Foundation/Foundation.h>
#import <sys/types.h>
#import "krw.h"
#import "demo_target.h"
#import "rc_compat.h"
#import "remotecall/duo_milestone.h"
#import "remotecall/duo_worker_io.h"

NSString *tato_rc_duo_getpid_json(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *logs = [NSMutableArray array];
    @try {
        if (!krw_is_ready()) {
            d[@"ok"] = @NO;
            d[@"error"] = @"kernel not ready";
        } else {
            NSMutableArray<NSString *> *attempts = [NSMutableArray array];
            BOOL resolved = (RCDemoCurrentTarget() == RCDemoTargetDuo);
            for (int i = 0; i < 5 && !resolved; i++) {
                NSString *err = nil;
                resolved = RCDemoResolveTarget(&err);
                if (resolved) {
                    [attempts addObject:@"ok"];
                } else {
                    [attempts addObject:err.length ? err : @"failed"];
                    usleep(800000);
                }
            }
            d[@"resolve_attempts"] = attempts;
            if (RCDemoCurrentTarget() != RCDemoTargetDuo) {
                d[@"ok"] = @NO;
                d[@"error"] = @"target is not Duo";
            } else {
                static dispatch_once_t onceToken;
                dispatch_once(&onceToken, ^{
                    RCDuoWorkerIOPrepareLocalToken();
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        RCDuoWorkerIOServer();
                    });
                });
                RCDuoWorkerIO io;
                memset(&io, 0, sizeof(io));
                io.fd = -1;
                NSError *error = nil;
                BOOL connected = RCDuoWorkerIOConnect(&io, NULL, &error);
                BOOL attached = connected && krw_duo_attach_worker_io(&io, &error);
                pid_t pid = -1;
                BOOL ok = NO;
                if (attached) {
                    ok = krw_duo_getpid(&pid, ^(NSString *line) {
                        if (line.length) [logs addObject:line];
                    }, &error);
                }
                if (attached) krw_duo_detach_worker_io();
                if (connected && io.fd >= 0 && !krw_duo_worker_io_quarantined()) {
                    RCDuoWorkerIOQuiesce(&io, NULL);
                    RCDuoWorkerIOClose(&io);
                }
                d[@"connected"] = @(connected);
                d[@"attached"] = @(attached);
                d[@"remote_pid"] = @((long)pid);
                d[@"ok"] = @(ok && pid > 0);
                d[@"quarantined"] = @(krw_duo_worker_io_quarantined());
                if (error) d[@"error"] = error.localizedDescription ?: @"error";
                d[@"logs"] = logs;
            }
        }
    } @catch (NSException *e) {
        d[@"ok"] = @NO;
        d[@"error"] = e.reason ?: e.name;
    }
    if (logs.count) d[@"logs"] = logs;
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{\"ok\":false,\"error\":\"json\"}";
}

NSString *tato_rc_selftest_json(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    @try {
        BOOL ready = krw_is_ready();
        d[@"krw_ready"] = @(ready);
        if (!ready) {
            d[@"ok"] = @NO;
            d[@"error"] = @"kernel not ready";
        } else {
            NSString *err = nil;
            BOOL resolved = RCDemoResolveTarget(&err);
            d[@"resolve_ok"] = @(resolved);
            if (err.length) d[@"error"] = err;
            RCDemoTarget t = RCDemoCurrentTarget();
            d[@"target"] = @((NSUInteger)t);
            d[@"target_name"] = t == RCDemoTargetLegacy ? @"legacy"
                : (t == RCDemoTargetDuo ? @"duo" : @"unsupported");
            pid_t pid = RCDemoPIDForName("SpringBoard");
            d[@"springboard_pid"] = @((long)pid);
            const RCDemoLayout *layout = RCDemoCurrentLayout();
            if (layout) {
                d[@"kernel_va_bits"] = @(layout->kernel_va_bits);
                d[@"exception_action_size"] = @(layout->exception_action_size);
            }
            BOOL compat = NO;
            if (resolved) compat = rc_compat_init();
            d[@"compat_init"] = @(compat);
            d[@"ok"] = @(resolved && compat && pid > 0);
        }
    } @catch (NSException *e) {
        d[@"ok"] = @NO;
        d[@"error"] = e.reason ?: e.name;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{\"ok\":false,\"error\":\"json\"}";
}
