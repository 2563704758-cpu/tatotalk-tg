#import <Foundation/Foundation.h>
#import <objc/message.h>

__attribute__((constructor))
static void TatoTalkInstallHook(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Class bootstrap = NSClassFromString(@"TatoTalkBootstrap");
        SEL start = NSSelectorFromString(@"start");
        if (bootstrap != Nil && [bootstrap respondsToSelector:start]) {
            ((void (*)(id, SEL))objc_msgSend)(bootstrap, start);
        }
    });
}
