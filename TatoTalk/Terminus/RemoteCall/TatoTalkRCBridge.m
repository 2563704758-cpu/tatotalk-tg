#import "TatoTalkRCBridge.h"
#import <Foundation/Foundation.h>
#import <sys/types.h>
#import "krw.h"
#import "demo_target.h"
#import "rc_compat.h"
#import "remotecall/duo_milestone.h"
#import "remotecall/duo_worker_io.h"
#import <objc/runtime.h>
#import <ptrauth.h>
#import <unistd.h>
#import <signal.h>
#import <setjmp.h>
#import <pthread.h>
#import <stdatomic.h>

/*
 * 自检：在本进程里用 objc 的 arm64e 函数指针约定（key=A, modifier=0）签名一个 IMP，
 * method_setImplementation 之后用 objc_msgSend 调一次。通过才允许去 SpringBoard 里
 * 安装同样的钩子；不通过只影响本 App（会被系统重新拉起），不会碰 SpringBoard。
 */
@interface TatoIMPAuthProbe : NSObject
- (uint32_t)tatoProbeValue;
+ (uint32_t)tatoProbeExpected;
@end

@implementation TatoIMPAuthProbe
- (uint32_t)tatoProbeValue { return 0u; }
+ (uint32_t)tatoProbeExpected {
    return (uint32_t)((uintptr_t)getpid() ^ 0x5a5a5a5aU) | 1u;
}
@end

static sigjmp_buf tatoProbeJumpBuffer;

static void tatoProbeSignalHandler(int signalNumber) {
    (void)signalNumber;
    siglongjmp(tatoProbeJumpBuffer, 1);
}

/*
 * 不再自己签 IMP：3776 实测 ptrauth_sign_unauthenticated(key_function_pointer, 0)
 * 的 IMP 被 method_setImplementation 塞进去后，[probe tatoProbeValue] 直接崩，
 * 说明 iOS 27 的 objc 方法 IMP 认证约定和这个写法不一致（把整个 App 崩掉了）。
 * 现在改成借用 -[NSObject init] 的 IMP（只返回 self，运行时自己签好的名），
 * 并且用 SIGSEGV/SIGBUS handler 兜住，万一还是崩也只是自检返回负值，不会杀掉 App。
 */
int tato_imp_auth_selftest(void) {
    Class cls = objc_getClass("TatoIMPAuthProbe");
    if (!cls) return -1;
    Method method = class_getInstanceMethod(cls, sel_registerName("tatoProbeValue"));
    if (!method) return -2;
    Class nsObjectClass = objc_getClass("NSObject");
    Method initMethod = nsObjectClass ?
        class_getInstanceMethod(nsObjectClass, sel_registerName("init")) : NULL;
    if (!initMethod) return -3;
    IMP replacement = method_getImplementation(initMethod);
    if (!replacement) return -4;
    TatoIMPAuthProbe *probe = [[TatoIMPAuthProbe alloc] init];
    struct sigaction guard = {0}, previousSegv = {0}, previousBus = {0};
    guard.sa_handler = tatoProbeSignalHandler;
    sigemptyset(&guard.sa_mask);
    sigaction(SIGSEGV, &guard, &previousSegv);
    sigaction(SIGBUS, &guard, &previousBus);
    IMP original = method_setImplementation(method, replacement);
    int result = 0;
    if (sigsetjmp(tatoProbeJumpBuffer, 1) == 0) {
        uint32_t got = [probe tatoProbeValue];
        result = (got == (uint32_t)(uintptr_t)probe) ? 1 : 0;
    } else {
        result = -5;   // 调用陷阱被信号捕获：说明 IMP 认证约定仍然不对
    }
    method_setImplementation(method, original);
    sigaction(SIGSEGV, &previousSegv, NULL);
    sigaction(SIGBUS, &previousBus, NULL);
    return result;
}

static NSString *tato_rc_duo_getpid_impl(void (^ _Nullable progress)(NSString *stage)) {
    void (^emit)(NSString *) = ^(NSString *stage) {
        if (progress) progress(stage);
    };
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *logs = [NSMutableArray array];
    @try {
        emit(@"start");
        if (krw_duo_listen_is_active()) {
            d[@"ok"] = @NO;
            d[@"error"] = @"listener active";
        } else
        if (!krw_is_ready()) {
            d[@"ok"] = @NO;
            d[@"error"] = @"kernel not ready";
        } else {
            emit(@"resolve_begin");
            BOOL resolved = (RCDemoCurrentTarget() == RCDemoTargetDuo);
            if (!resolved) {
                NSString *err = nil;
                for (int attempt = 0; attempt < 3 && !resolved; ++attempt) {
                    resolved = RCDemoResolveTarget(&err);
                    if (!resolved && attempt < 2) usleep(400000);
                }
                if (!resolved && err.length) d[@"resolve_error"] = err;
            }
            d[@"resolve_ok"] = @(resolved);
            emit(resolved ? @"resolve_ok" : @"resolve_failed");
            if (RCDemoCurrentTarget() != RCDemoTargetDuo) {
                d[@"ok"] = @NO;
                d[@"error"] = @"target is not Duo";
            } else {
                emit(@"worker_prepare");
                // 每次调用都要重新启动 worker server：RCDuoWorkerIOServer 只 accept
                // 一次连接就退出（listen(1)/accept 后 close listener）。之前用
                // dispatch_once，一个 App 会话里只有第一次 rc.duo 能连上，后面全是
                // "foreground worker did not connect"。
                RCDuoWorkerIOPrepareLocalToken();
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    RCDuoWorkerIOServer();
                });
                RCDuoWorkerIO io;
                memset(&io, 0, sizeof(io));
                io.fd = -1;
                NSError *error = nil;
                emit(@"connect_begin");
                BOOL connected = RCDuoWorkerIOConnect(&io, NULL, &error);
                d[@"connected"] = @(connected);
                emit(connected ? @"connect_ok" : @"connect_failed");
                BOOL attached = connected && krw_duo_attach_worker_io(&io, &error);
                d[@"attached"] = @(attached);
                emit(attached ? @"attach_ok" : @"attach_failed");
                pid_t pid = -1;
                BOOL ok = NO;
                if (attached) {
                    emit(@"getpid_begin");
                    ok = krw_duo_getpid(&pid, ^(NSString *line) {
                        if (line.length) [logs addObject:line];
                    }, &error);
                    emit(ok ? @"getpid_ok" : @"getpid_failed");
                }
                if (attached) krw_duo_detach_worker_io();
                if (connected && io.fd >= 0 && !krw_duo_worker_io_quarantined()) {
                    RCDuoWorkerIOQuiesce(&io, NULL);
                    RCDuoWorkerIOClose(&io);
                }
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
    emit(@"done");
    if (logs.count) d[@"logs"] = logs;
    NSData *data = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{\"ok\":false,\"error\":\"json\"}";
}

NSString *tato_rc_duo_getpid_json(void) {
    return tato_rc_duo_getpid_impl(nil);
}

NSString *tato_rc_duo_getpid_json_progress(void (^ _Nullable progress)(NSString *stage)) {
    return tato_rc_duo_getpid_impl(progress);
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

void tato_rc_duo_set_action(int action, const char *argument) {
    krw_duo_set_extra_action(action, argument);
}

/* ---- TatoTalk 常驻监听（SpringBoard 目标线程挂在异常端口上，控制线程阻塞等命令） ---- */

static _Atomic int gTatoListenRunning;

static void *tato_rc_duo_listen_thread(void *unused) {
    (void)unused;
    @autoreleasepool {
        krw_duo_listen_set_mode(1);
        NSString *result = tato_rc_duo_getpid_impl(nil);
        NSLog(@"[TatoTalk] listener finished: %@", result);
        krw_duo_listen_set_mode(0);
        atomic_store_explicit(&gTatoListenRunning, 0, memory_order_release);
    }
    return NULL;
}

int tato_rc_duo_listen_start(void) {
    if (atomic_exchange_explicit(&gTatoListenRunning, 1,
                                 memory_order_acq_rel)) return 0;
    pthread_t thread;
    int error = pthread_create(&thread, NULL, tato_rc_duo_listen_thread, NULL);
    if (error != 0) {
        atomic_store_explicit(&gTatoListenRunning, 0, memory_order_release);
        return -1;
    }
    pthread_detach(thread);
    return 1;
}

int tato_rc_duo_listen_post(const char *command, const char *argument) {
    return krw_duo_listen_post(command, argument);
}

void tato_rc_duo_listen_stop(void) {
    krw_duo_listen_request_stop();
}

int tato_rc_duo_listen_active(void) {
    return krw_duo_listen_is_active();
}
