#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>
#import "krw.h"
#import "TatoTalkRCBridge.h"

/// TatoTalk 通知服务扩展：App 被用户划掉后，可见推送（mutable-content:1）依然会拉起本扩展。
/// 扩展里只做一件事：Terminus 拿内核 → 通过 RemoteCall 让 SpringBoard 把主 App 拉起来 →
/// 立刻释放内核（krw_deinit）→ 交还通知内容。主 App 本身不碰内核。
@interface TatoTalkNSE : UNNotificationServiceExtension
@property (nonatomic, copy) void (^tatoContentHandler)(UNNotificationContent *content);
@property (nonatomic, strong) UNMutableNotificationContent *tatoBest;
@end

@implementation TatoTalkNSE

- (void)finishOnce {
    void (^h)(UNNotificationContent *) = self.tatoContentHandler;
    if (!h) { return; }
    self.tatoContentHandler = nil;
    h(self.tatoBest ?: [[UNMutableNotificationContent alloc] init]);
}

- (void)didReceiveNotificationRequest:(UNNotificationRequest *)request
                    withContentHandler:(void (^)(UNNotificationContent * _Nonnull))contentHandler {
    self.tatoContentHandler = contentHandler;
    if ([request.content isKindOfClass:[UNMutableNotificationContent class]]) {
        self.tatoBest = [(UNMutableNotificationContent *)request.content mutableCopy];
    }
    // 保底：24 秒（NSE 大约 30 秒窗口）内没跑完也要交还系统
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(24 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self finishOnce];
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            @try {
                if (!krw_is_ready()) { krw_init(nil); }
                if (krw_is_ready()) {
                    tato_rc_duo_set_action(1, "com.d59246t59a.tatotalk");
                    (void)tato_rc_duo_getpid_json();
                    tato_rc_duo_set_action(0, NULL);
                    (void)krw_deinit();
                }
            } @catch (NSException *e) {
                NSLog(@"[TatoTalkNSE] exception %@", e);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self finishOnce]; });
    });
}

- (void)serviceExtensionTimeWillExpire {
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishOnce]; });
}

@end
