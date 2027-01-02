#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>
#import "krw.h"
#import "TatoTalkRCBridge.h"

/// TatoTalk 通知服务扩展：App 被用户划掉后，可见推送（mutable-content:1）依然会拉起本扩展。
/// 只处理带 wake=1 的推送（普通消息推送不进来，避免每条推送都动内核）。
/// 流程：krw_init → RemoteCall 让 SpringBoard 拉起主 App → **先 krw_deinit 再交还通知** →
/// krw_deinit 是必须的：Terminus 的 socket carrier 用本进程内存做接收队列头，进程被系统
/// 结束前没 deinit 会把内核队列留坏（会 kernel panic / 系统 UI 异常）。
@interface TatoTalkNSE : UNNotificationServiceExtension
@property (nonatomic, copy) void (^tatoContentHandler)(UNNotificationContent *content);
@property (nonatomic, strong) UNMutableNotificationContent *tatoBest;
@property (atomic, assign) BOOL tatoWorking;
@end

@implementation TatoTalkNSE

- (void)finishOnce {
    @synchronized (self) {
        void (^h)(UNNotificationContent *) = self.tatoContentHandler;
        if (!h) { return; }
        self.tatoContentHandler = nil;
        h(self.tatoBest ?: [[UNMutableNotificationContent alloc] init]);
    }
}

- (void)didReceiveNotificationRequest:(UNNotificationRequest *)request
                    withContentHandler:(void (^)(UNNotificationContent * _Nonnull))contentHandler {
    self.tatoContentHandler = contentHandler;
    if ([request.content isKindOfClass:[UNMutableNotificationContent class]]) {
        self.tatoBest = [(UNMutableNotificationContent *)request.content mutableCopy];
    }
    // 只处理带 wake=1 的推送（普通消息推送不碰内核）
    id wake = request.content.userInfo[@"wake"];
    BOOL isWake = [wake respondsToSelector:@selector(boolValue)] ? [wake boolValue] : NO;
    if (!isWake) {
        [self finishOnce];
        return;
    }
    self.tatoWorking = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            @try {
                if (!krw_is_ready()) { krw_init(nil); }
                if (krw_is_ready()) {
                    tato_rc_duo_set_action(1, "com.d59246t59a.tatotalk");
                    (void)tato_rc_duo_getpid_json();
                    tato_rc_duo_set_action(0, NULL);
                }
            } @catch (NSException *e) {
                NSLog(@"[TatoTalkNSE] exception %@", e);
            }
            // 关键：先把内核释放干净，再交还通知内容
            if (krw_is_ready()) { (void)krw_deinit(); }
            self.tatoWorking = NO;
            dispatch_async(dispatch_get_main_queue(), ^{ [self finishOnce]; });
        }
    });
}

- (void)serviceExtensionTimeWillExpire {
    // 系统马上要收走扩展：如果内核会话还在，尽量先释放，再交还通知
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try { if (krw_is_ready()) { (void)krw_deinit(); } } @catch (NSException *e) {}
        dispatch_async(dispatch_get_main_queue(), ^{ [self finishOnce]; });
    });
}

@end
