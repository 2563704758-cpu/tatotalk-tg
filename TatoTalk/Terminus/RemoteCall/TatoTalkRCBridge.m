#import "TatoTalkRCBridge.h"
#import <Foundation/Foundation.h>
#import <sys/types.h>
#import "krw.h"
#import "demo_target.h"
#import "rc_compat.h"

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
